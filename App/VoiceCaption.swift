import Foundation
import Speech
import AVFAudio
import CoreMedia

/// The recognizer may revise a provisional range repeatedly. Only a final
/// advances this boundary. Store time, never a copy of the previous words.
struct CaptionBoundary {
    private var through:CMTime?

    mutating func portion(_ text:AttributedString,range:CMTimeRange,final:Bool) -> String? {
        let valid = range.start.isNumeric && range.duration.isNumeric && range.duration > .zero
        var start = text.startIndex
        if valid,let through {
            guard range.end > through else {
                if final { MicTrace.shared.event("caption_already_final") }
                return nil
            }
            if range.start < through {
                // Trim only leading runs that are demonstrably old. A word
                // straddling this boundary belongs to the new result. Never
                // guess a word boundary based on text length or similarity.
                var oldEnd:AttributedString.Index?
                for run in text.runs {
                    guard let time=run.audioTimeRange,time.start.isNumeric,
                          time.duration.isNumeric,time.duration > .zero else {continue}
                    if time.end > through {break}
                    oldEnd=run.range.upperBound
                }
                if let oldEnd {
                    start=oldEnd
                    if final { MicTrace.shared.event("caption_overlap_trimmed") }
                }
            }
        }
        if final && valid { through=range.end }
        let words=String(text[start...].characters.prefix(8192)).trimmingCharacters(in:.whitespacesAndNewlines)
        return words.contains(where:{$0.isLetter || $0.isNumber}) ? words : nil
    }
}


/// The encoder sees exactly the same mono 16 kHz samples as Dictation.
/// Carry both the fractional step and the last sample across packet edges.
struct VoiceResampler {
    private var pending=[Int16]()
    private var sourceRate=0
    private var offset=0.0
    mutating func convert(_ bytes:Data,rate:UInt32)->[Int16] {
        guard bytes.count>=2,rate>=8000,rate<=192000 else {return []}
        if sourceRate != Int(rate) {pending.removeAll();offset=0;sourceRate=Int(rate)}
        bytes.withUnsafeBytes { raw in
            for i in stride(from:0,to:raw.count-1,by:2) {
                pending.append(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:i,as:Int16.self)))
            }
        }
        let step=Double(rate)/16000
        var output=[Int16]()
        output.reserveCapacity(Int(ceil(Double(pending.count)/step)))
        while offset+step<=Double(pending.count) {
            let until=offset+step
            var v=0.0
            while offset<until {
                let i=Int(offset),edge=min(Double(i+1),until)
                v+=Double(pending[i])*(edge-offset)
                offset=edge
            }
            output.append(Int16(clamping:Int((v/step).rounded())))
        }
        let used=Int(offset)
        pending.removeFirst(used)
        offset-=Double(used)
        return output
    }
}

/// A bounded, in-memory window indexed by the recognizer's sample clock.
/// A final closes its own range, even if a later utterance is already here.
struct CaptionAudio {
    private let capacity=VoiceExcerpt.rate*14
    private var samples=[Int16](repeating:0,count:VoiceExcerpt.rate*14)
    private(set) var end=0
    private(set) var through=0
    mutating func append(_ input:[Int16]) {
        for value in input {
            samples[end % capacity]=value
            end+=1
        }
    }
    static func sampleRange(_ range:CMTimeRange) -> Range<Int>? {
        guard range.isValid,range.start.isNumeric,range.start >= .zero,range.end.isNumeric,range.duration > .zero else {return nil}
        let from=Int(CMTimeConvertScale(range.start,timescale:16000,method:.roundTowardZero).value)
        let to=Int(CMTimeConvertScale(range.end,timescale:16000,method:.roundAwayFromZero).value)
        guard to>from else {return nil}
        return from..<to
    }
    mutating func excerpt(_ range:CMTimeRange,final:Bool) -> VoiceExcerpt? {
        excerpt(samples:Self.sampleRange(range),final:final)
    }
    mutating func excerpt(samples span:Range<Int>?,final:Bool) -> VoiceExcerpt? {
        guard let span,span.upperBound<=end else {return nil}
        let b=span.upperBound
        guard b>through else {return nil}
        let a=max(through,span.lowerBound,b-VoiceExcerpt.maximum)
        defer {
            if final {
                for index in max(through,end-capacity)..<max(end-capacity,b) {samples[index % capacity]=0}
                through=b
            }
        }
        // Do not identify a turn using the next person's audio if the
        // recognizer fell behind, or if its time range was invalid.
        guard a>=end-capacity,b>a else {return nil}
        return VoiceExcerpt((a..<b).map{Float(samples[$0 % capacity])/32768})
    }
}

/// A provisional caption can never invoke a desktop action.
/// Use only speech assets that macOS already has on this machine.
@MainActor final class VoiceCaption {
    private let stream = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy:.bufferingNewest(100))
    private var worker:Task<Void,Never>?
    private var analyzer:SpeechAnalyzer?
    private var resampler=VoiceResampler()
    private var audio=CaptionAudio()
    private var nextSample:Int64 {Int64(audio.end)}
    private var boundary = CaptionBoundary()
    var ready:()->Void = {}
    var failed:()->Void = {}
    var update:(String,Bool,VoiceExcerpt?,Int?)->Void = {_,_,_,_ in}
    private static let format = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false)
    private enum State {case cold, preparing, ready, failed, stopped}
    private var state:State = .cold
    private var attached=false
    private func becameReady() {
        guard state == .preparing else {return}
        state = .ready
        MicTrace.shared.event("decoder_prepared")
        if attached {ready()}
    }
    private func unavailable() {
        guard state != .stopped else {return}
        state = .failed
        if attached {failed()}
    }
    func start() {
        guard !attached else {return}
        attached=true
        switch state {
        case .cold:prepare()
        case .ready:ready()
        case .failed:failed()
        case .preparing,.stopped:break
        }
    }
    /// Only after the user asks to listen. The recognizer can load while
    /// Core Audio configures the device. It has no audio source of its own.
    func prepare() {
        guard state == .cold else {return}
        state = .preparing
        let inputs = stream.stream
        worker = Task { [weak self] in
            guard let format = Self.format else {self?.unavailable();return}
            // A live session can last hours. Use the installed progressive
            // long dictation preset, with our sample-aligned pause endpoint
            // for short commands. Only one decoder consumes the mic.
            let dictation = await DictationTranscriber.installedLocales
            let selected = await DictationTranscriber.supportedLocale(equivalentTo:.current)
            let available = await SpeechTranscriber.installedLocales
            let preferred = await SpeechTranscriber.supportedLocale(equivalentTo:.current)
            guard !Task.isCancelled else {return}
            let language = dictation.first(where:{$0 == selected}) ??
                (available.contains(where:{$0 == preferred}) ? nil : dictation.first(where:{$0.language.languageCode?.identifier == "en"}))
            do {
                if let language {
                    var preset = DictationTranscriber.Preset.progressiveLongDictation
                    preset.attributeOptions.insert(.audioTimeRange)
                    let t = DictationTranscriber(locale:language,preset:preset)
                    let a = SpeechAnalyzer(modules:[t])
                    self?.analyzer = a
                    try await a.prepareToAnalyze(in:format)
                    try Task.checkCancellation()
                    try await a.start(inputSequence:inputs)
                    MicTrace.shared.event("long_dictation_ready")
                    self?.becameReady()
                    for try await result in t.results {
                        guard !Task.isCancelled else {break}
                        self?.emit(result.text,range:result.range,final:result.isFinal)
                    }
                } else if let fallback = available.first(where:{$0 == preferred}) ?? available.first(where:{$0.language.languageCode?.identifier == "en"}) {
                    var preset = SpeechTranscriber.Preset.progressiveTranscription
                    preset.attributeOptions.insert(.audioTimeRange)
                    let t = SpeechTranscriber(locale:fallback,preset:preset)
                    let a = SpeechAnalyzer(modules:[t])
                    self?.analyzer = a
                    try await a.prepareToAnalyze(in:format)
                    try Task.checkCancellation()
                    try await a.start(inputSequence:inputs)
                    MicTrace.shared.event("continuous_speech_ready")
                    self?.becameReady()
                    for try await result in t.results {
                        guard !Task.isCancelled else {break}
                        self?.emit(result.text,range:result.range,final:result.isFinal)
                    }
                }
            } catch {if !Task.isCancelled {MicTrace.shared.event("dictation_error",(error as NSError).code)}}
            if !Task.isCancelled {self?.unavailable()}
        }
    }
    private func emit(_ text:AttributedString,range:CMTimeRange,final:Bool) {
        // A short caption can have a valid end even without enough audio
        // for speaker identification. A future end must not advance either
        // the text boundary or the audio cursor past the next phrase.
        let span=CaptionAudio.sampleRange(range).flatMap { $0.upperBound <= audio.end ? $0 : nil }
        guard let words=boundary.portion(text,range:span == nil ? .invalid : range,final:final) else {return}
        let excerpt=audio.excerpt(samples:span,final:final)
        update(words,final,excerpt,span?.upperBound)
    }
    func feed(_ bytes:Data,rate:UInt32) -> Range<Int> {
        let first=audio.end
        let input=resampler.convert(bytes,rate:rate)
        guard !input.isEmpty,let format=Self.format,
              let block=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(input.count)),
              let dst=block.int16ChannelData?[0] else {return first..<first}
        input.withUnsafeBufferPointer {p in
            if let base=p.baseAddress {dst.update(from:base,count:input.count)}
        }
        block.frameLength=AVAudioFrameCount(input.count)
        let start=CMTime(value:nextSample,timescale:16000)
        audio.append(input)
        stream.continuation.yield(AnalyzerInput(buffer:block,bufferStartTime:start))
        return first..<audio.end
    }
    func finalizePause() {
        guard let analyzer,nextSample>0 else {return}
        // Pin the end to the last submitted sample of THIS pause, even
        // if recognition is behind or more speech arrives before the hop.
        let last=CMTime(value:nextSample-1,timescale:16000)
        Task {try? await analyzer.finalize(through:last)}
    }
    func stop() {
        state = .stopped
        ready = {};failed = {};update = {_,_,_,_ in}
        stream.continuation.finish()
        worker?.cancel()
        worker = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        resampler=VoiceResampler()
        audio=CaptionAudio()
    }
}
