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
        let words=String(text[start...].characters).trimmingCharacters(in:.whitespacesAndNewlines)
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

/// Keep the detector's intervals separate from the recognizer's ranges.
/// Apple can return a clipped word well after another speaker has started.
struct CaptionSpeech {
    private(set) var onset:Int?
    private var pauses=[(voice:Range<Int>,cut:Int)]()
    private var measured:(signal:Int,end:Int)?
    mutating func begin(_ start:Int) {
        onset=start
        measured=nil
    }
    mutating func observe(signalEnd:Int,through end:Int) {
        guard let onset,signalEnd>onset,signalEnd<=end else {return}
        measured=(signalEnd,end)
    }
    // Key release flushes the entire decoder buffer. Only use a detector
    // reading that covers that same buffer, never one from before the drain.
    mutating func release(through end:Int) {
        if let measured,measured.end==end {close(signalEnd:measured.signal,through:end)}
    }
    mutating func close(signalEnd:Int,through cut:Int) {
        guard let start=onset else {return}
        onset=nil
        pauses.append((start..<max(start,min(cut,signalEnd)),cut))
        if pauses.count>32 {pauses.removeFirst()}
    }
    func needsLeadingSamples(from start:Int,since oldest:Int)->Bool {
        onset==start || pauses.contains{!$0.voice.isEmpty && $0.voice.lowerBound==start && $0.voice.upperBound>oldest}
    }
    func ranges(for span:Range<Int>,final:Bool,through:Int,end:Int) -> [Range<Int>] {
        var first=max(through,span.lowerBound)
        var last=span.upperBound
        guard first<last,last<=end else {return []}
        // Never reuse a previous pause, even if its transcript was rejected.
        if let prior=pauses.last(where:{$0.cut<last}) {
            guard prior.voice.isEmpty || first>=prior.voice.upperBound else {return []}
            first=max(first,prior.cut)
        }
        if let pause=pauses.first(where:{$0.cut>=last}) {
            let voice=pause.voice
            guard !voice.isEmpty,voice.overlaps(first..<last) else {return []}
            // Trim decoder padding. Restore clipped word edges only on a
            // final in this pause, never a distant lead-in or a noisy tail.
            let margin=final ? VoiceExcerpt.rate*2/5 : 0
            if first<=voice.lowerBound+margin {first=max(through,voice.lowerBound)}
            if last>=voice.upperBound-margin {last=voice.upperBound}
        } else if let onset {
            first=max(first,onset)
            if let measured,measured.end==end {last=min(last,measured.signal)}
        }
        guard first<last else {return []}
        // The speaker model compares the beginning and end independently.
        // Give it both ends of a long turn within the same ten-second budget.
        if last-first>VoiceExcerpt.maximum {
            let side=VoiceExcerpt.maximum/2
            return [first..<first+side,last-side..<last]
        }
        return [first..<last]
    }
}

/// A bounded, in-memory window indexed by the recognizer's sample clock.
/// A final closes its own range, even if a later utterance is already here.
struct CaptionAudio {
    private let capacity=VoiceExcerpt.rate*14
    private var samples=[Int16](repeating:0,count:VoiceExcerpt.rate*14)
    var speech=CaptionSpeech()
    private var leading:(start:Int,values:[Int16])?
    private(set) var end=0
    private(set) var through=0
    mutating func append(_ input:[Int16]) {
        for value in input {
            samples[end % capacity]=value
            end+=1
        }
        // Only a long, confirmed turn needs a copy before the ring wraps.
        // Never use this for decoding, or for a different turn.
        if let leading,!speech.needsLeadingSamples(from:leading.start,since:end-capacity) {self.leading=nil}
        if let start=speech.onset,start>=max(through,end-capacity),
           end-start>VoiceExcerpt.maximum,leading?.start != start {
            leading=(start,(start..<start+VoiceExcerpt.maximum/2).map{samples[$0 % capacity]})
        }
    }
    func pcm(_ span:Range<Int>) -> Data? {
        guard !span.isEmpty,span.lowerBound>=max(0,through,end-capacity),span.upperBound<=end else {return nil}
        let a=span.lowerBound%capacity
        let first=min(span.count,capacity-a)
        var result=Data(capacity:span.count*2)
        samples.withUnsafeBytes { bytes in
            result.append(contentsOf:bytes[a*2..<(a+first)*2])
            if first<span.count {result.append(contentsOf:bytes.prefix((span.count-first)*2))}
        }
        return result
    }
    func quietest(in span:Range<Int>)->Int {
        let block=320
        guard span.count>block,span.lowerBound>=max(end-capacity,through),span.upperBound<=end else {return span.upperBound}
        var least=Int.max,cut=span.upperBound
        for i in stride(from:span.lowerBound,through:span.upperBound-block,by:block) {
            var energy=0
            for j in i..<(i+block) {energy+=abs(Int(samples[j%capacity]))}
            if energy<=least {least=energy;cut=i+block/2}
        }
        return cut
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
        let ranges=speech.ranges(for:span,final:final,through:through,end:end)
        defer {
            if final {
                let retired=max(b,ranges.last?.upperBound ?? b)
                for index in max(through,end-capacity)..<max(end-capacity,retired) {samples[index % capacity]=0}
                through=retired
                if let leading,leading.start<through {self.leading=nil}
            }
        }
        guard !ranges.isEmpty else {return nil}
        var input=[Float]()
        input.reserveCapacity(ranges.reduce(0){$0+$1.count})
        for range in ranges {
            if range.lowerBound>=end-capacity {
                for index in range {input.append(Float(samples[index % capacity])/32768)}
            } else {
                guard ranges.count==2,range==ranges.first,let leading,
                      leading.start==range.lowerBound,leading.values.count==range.count else {return nil}
                for value in leading.values {input.append(Float(value)/32768)}
            }
        }
        return VoiceExcerpt(input)
    }
}

/// Apple can finalize part of a sentence without a pause. Keep those
/// committed ranges separate from the replaceable, provisional suffix.
struct DictationTurn {
    struct Segment {
        let words:String
        let samples:Range<Int>
    }
    private var pending:Segment?
    // Some native ranges end just before the last voiced detector window.
    private static let tolerance=VoiceExcerpt.rate/10
    private var cuts:[(voice:Int,end:Int)] = []
    private var preview:Segment?
    private var through=0
    private var waitingSince:ContinuousClock.Instant?

    // Apple revises case, spacing and sentence punctuation as it trims
    // trailing silence. Keep internal punctuation, symbols and repeats.
    private static func wording(_ text:String)->String {
        var words=text.split(whereSeparator:\.isWhitespace).joined(separator:" ").lowercased()
        while let last=words.last,".?!…,。！？".contains(last) {words.removeLast()}
        return words
    }
    private func hasUnresolvedTail(_ segment:Segment,drainedThrough:Int?=nil)->Bool {
        let end=segment.samples.upperBound
        guard let preview,preview.samples.upperBound>end else {return false}
        // A larger timing change needs a confirmed boundary. A later
        // drain must never expand a previous pause into the next turn.
        let limit=cuts.first(where:{$0.end>=end})?.end ?? drainedThrough ?? (end+Self.tolerance)
        return preview.samples.lowerBound != segment.samples.lowerBound ||
            preview.samples.upperBound>limit || Self.wording(preview.words) != Self.wording(segment.words)
    }

    mutating func pause(signalEnd:Int,through end:Int) -> Segment? {
        cuts.append((signalEnd,end))
        if cuts.count>32 {cuts.removeFirst()}
        guard let pending,pending.samples.upperBound+Self.tolerance>=signalEnd else {return nil}
        return finished(through:end)
    }
    // A noisy tail may extend past the last recognized word. Once the
    // analyzer has drained this pause, do not strand an earlier final.
    mutating func finished(through end:Int) -> Segment? {
        guard let pending,pending.samples.upperBound<=end,
              !hasUnresolvedTail(pending,drainedThrough:end) else {return nil}
        return take()
    }
    // Continuous noise may conceal every acoustic endpoint. Require both
    // clocks to advance, so one burst of buffered audio can't fire a task.
    mutating func recoverFinal(through end:Int,at now:ContinuousClock.Instant = .now) -> Segment? {
        guard let waitingSince,waitingSince.duration(to:now) >= .seconds(2),
              end-through>=VoiceExcerpt.rate*2,let pending,!hasUnresolvedTail(pending) else {return nil}
        return take()
    }
    private mutating func take() -> Segment? {
        defer {pending=nil;preview=nil;waitingSince=nil}
        return pending
    }
    mutating func receive(_ words:String,samples:Range<Int>,final:Bool,
                          inSpeech:(String,Int)->Bool) -> (committed:[Segment],preview:Segment?) {
        let end=samples.upperBound
        guard end>through else {return ([],nil)}
        var ready=[Segment]()
        let start=max(through,samples.lowerBound)
        // A later turn can arrive before our finalize call returns.
        if let cut=cuts.last(where:{$0.end<=start}),let pending,
           pending.samples.upperBound<=cut.end {
            if let earlier=finished(through:cut.end) {
                ready.append(earlier)
            } else {
                // An unresolved preview superseded this prefix. Retire
                // its range so a late final cannot displace the new turn.
                _=take()
                through=cut.end
            }
        }
        cuts.removeAll{$0.end<=start}
        // An interruption can hold work on preview, but only its final
        // may displace the pending request or publish the control.
        if final || pending != nil {
            let tail=SpokenInstruction(words)
            let plan=tail.plan
            let control=plan == .cancel || plan == .clear || plan == .end || plan == .pause
            let literal=control && (pending.map {
                SpeechPhrase.literalControl(after:$0.words,tail:tail,gap:start-$0.samples.upperBound)
            } ?? false)
            if control && !literal {
                let interrupt=Segment(words:words,samples:start..<end)
                _=inSpeech(words,end)
                if !final {preview=interrupt;return (ready,interrupt)}
                through=end
                _=take()
                ready.append(interrupt)
                return (ready,nil)
            }
        }
        let prefix=pending.map{$0.words+" "} ?? ""
        // Timed runs were already trimmed in CaptionBoundary. Never remove
        // a repeated word from two distinct, non-overlapping audio ranges.
        // Keep one byte beyond the intent limit so an oversized turn is
        // rejected whole. Never execute a truncated command.
        let joined=prefix+words
        let bounded=joined.utf8.count>8192 ? String(decoding:joined.utf8.prefix(8193),as:UTF8.self) : joined
        let segment=Segment(words:bounded,samples:(pending?.samples.lowerBound ?? start)..<end)
        let active=inSpeech(segment.words,end)
        if !final {preview=segment;return (ready,segment)}
        if !hasUnresolvedTail(segment) {preview=nil}
        through=end
        pending=segment
        let cut=cuts.first(where:{$0.end>=end})
        // The pause can arrive first. It must not bypass the same unresolved
        // correction check used by finished(through:).
        let unresolved=preview.map{$0.samples.lowerBound<end && $0.samples.upperBound>end} ?? false
        let waiting=unresolved || (cut.map{end+Self.tolerance<$0.voice} ?? active)
        if waiting {
            waitingSince = .now
            return (ready,segment)
        } else if let complete=take() {ready.append(complete)}
        return (ready,nil)
    }
}

/// A provisional caption can never invoke a desktop action.
/// Each session uses one recognizer. All recognizers share the same 16 kHz timeline.
@MainActor final class VoiceCaption {
    private let stream = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy:.bufferingOldest(512))
    private var worker:Task<Void,Never>?
    private var analyzer:SpeechAnalyzer?
    private var deferredPause:Int?
    private var resampler=VoiceResampler()
    private var audio=CaptionAudio()
    private var nextSample:Int64 {Int64(audio.end)}
    private var boundary = CaptionBoundary()
    private var turn=DictationTurn()
    var inSpeech:(String,Int)->Bool = {_,_ in false}
    var emptyPreview:(Int)->Void = {_ in}
    let locale:Locale
    struct Hosted {
        let profile:UUID
        let allowed:@MainActor ()->Bool
    }
    private let local:LocalCaptionStream?
    private let cloud:CloudLiveCaption?
    let hosted:Hosted?
    let engine:LocalSpeechEngine
    private(set) var failureReason="Mac dictation stopped. Check the language under System Settings › Keyboard › Dictation."
    init(locale:Locale = .current,hosted:Hosted?=nil,engine:LocalSpeechEngine?=nil,
         injected:LocalCaptionStream?=nil) {
        self.locale=locale
        self.hosted=hosted
        self.engine=engine ?? LocalSpeechEngine.current(locale)
        cloud=hosted.map{CloudLiveCaption(profile:$0.profile,allowed:$0.allowed)}
        if hosted != nil {local=nil}
        else if let injected {local=injected}
        else if self.engine == .parakeet {local=LocalCaptionStream()}
        else {local=nil}
    }
    func beganSpeech(at sample:Int) {
        audio.speech.begin(sample)
        local?.begin(sample)
        cloud?.begin(sample)
    }
    func discardNoise(through end:Int) {
        audio.speech.close(signalEnd:0,through:end)
        local?.discard(through:end)
        cloud?.discard(through:end)
    }
    private func receiveRecognized(_ text:String,_ final:Bool,_ excerpt:VoiceExcerpt?,_ end:Int) {
        guard state == .ready,attached else {return}
        if !final && !inSpeech(text,end) {return}
        update(text,final,excerpt,end)
    }
    struct Recognition:Equatable,Sendable {
        enum Model:Sendable {case dictation,speech}
        let model:Model
        let locale:Locale
        var modelLabel:String {model == .dictation ? "Apple Dictation" : "Apple Speech"}
        var localeLabel:String {
            Locale.current.localizedString(forIdentifier:locale.identifier) ?? locale.identifier
        }
    }
    nonisolated static func selectRecognition(locale:Locale,dictation:[Locale],speech:[Locale],
                                dictationMatch:Locale?,speechMatch:Locale?) -> Recognition? {
        let choices=dictation.map{Recognition(model:.dictation,locale:$0)} +
                    speech.map{Recognition(model:.speech,locale:$0)}
        // Region overrides (en_US@rg=inzzzz) live on Locale, not Language.
        // Compare across both installed models before considering equivalents.
        func matches(_ a:Locale,_ b:Locale) -> Bool {
            a.language.languageCode == b.language.languageCode &&
                a.region == b.region && a.language.script == b.language.script
        }
        if let match=choices.first(where:{matches($0.locale,locale)}) {return match}
        if let dictationMatch,let installed=dictation.first(where:{matches($0,dictationMatch)}) {
            return Recognition(model:.dictation,locale:installed)
        }
        if let speechMatch,let installed=speech.first(where:{matches($0,speechMatch)}) {
            return Recognition(model:.speech,locale:installed)
        }
        if locale.region?.identifier=="IN",let india=choices.first(where:{matches($0.locale,Locale(identifier:"en_IN"))}) {return india}
        return choices.first{$0.locale.language.languageCode?.identifier=="en"}
    }
    nonisolated static func installedRecognition(locale:Locale = .current) async -> Recognition? {
        let dictation=await DictationTranscriber.installedLocales
        let speech=await SpeechTranscriber.installedLocales
        return await selectRecognition(locale:locale,dictation:dictation,speech:speech,
            dictationMatch:DictationTranscriber.supportedLocale(equivalentTo:locale),
            speechMatch:SpeechTranscriber.supportedLocale(equivalentTo:locale))
    }
    var ready:()->Void = {}
    var failed:()->Void = {}
    var empty:(Int)->Void = {_ in}
    var update:(String,Bool,VoiceExcerpt?,Int?)->Void = {_,_,_,_ in}
    private static let format = AVAudioFormat(commonFormat:.pcmFormatInt16,sampleRate:16000,channels:1,interleaved:false)
    private enum State {case cold, preparing, ready, failed, stopped}
    private var state:State = .cold
    private var finishingHeld=false
    private var attached=false
    private func becameReady() {
        guard state == .preparing else {return}
        state = .ready
        if let end=deferredPause {deferredPause=nil;finalize(through:end)}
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
        if let local {
            failureReason="Local recognition stopped. Check the model in Settings › Voice or choose Apple Speech."
            local.ready={ [weak self] in self?.becameReady() }
            local.failure={ [weak self] in self?.unavailable() }
            local.emptyPreview={ [weak self] end in
                guard let self,state == .ready,attached else {return}
                emptyPreview(end)
            }
            local.empty={ [weak self] end in
                guard let self,state == .ready,attached else {return}
                empty(end)
            }
            local.output={ [weak self] in self?.receiveRecognized($0,$1,$2,$3) }
            local.prepare()
            return
        }
        if let cloud {
            cloud.failure={ [weak self] reason in self?.failureReason=reason;self?.unavailable() }
            cloud.output={ [weak self] in self?.receiveRecognized($0,$1,$2,$3) }
            becameReady()
            return
        }
        let inputs = stream.stream
        let requested=locale
        worker = Task { [weak self] in
            guard let format = Self.format else {self?.unavailable();return}
            // A live session can last hours. Use the installed progressive
            // long dictation preset, with our sample-aligned pause endpoint
            // for short commands. Only one decoder consumes the mic.
            let selected=await Self.installedRecognition(locale:requested)
            guard !Task.isCancelled else {return}
            guard let selected else {self?.unavailable();return}
            do {
                if selected.model == .dictation {
                    var preset = DictationTranscriber.Preset.progressiveLongDictation
                    preset.attributeOptions.insert(.audioTimeRange)
                    let t = DictationTranscriber(locale:selected.locale,preset:preset)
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
                } else {
                    var preset = SpeechTranscriber.Preset.progressiveTranscription
                    preset.attributeOptions.insert(.audioTimeRange)
                    let t = SpeechTranscriber(locale:selected.locale,preset:preset)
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
            if !Task.isCancelled,self?.finishingHeld != true {self?.unavailable()}
        }
    }
    private func emit(_ text:AttributedString,range:CMTimeRange,final:Bool) {
        // A short caption can have a valid end even without enough audio
        // for speaker identification. A future end must not advance either
        // the text boundary or the audio cursor past the next phrase.
        let span=CaptionAudio.sampleRange(range).flatMap { $0.upperBound <= audio.end ? $0 : nil }
        guard let words=boundary.portion(text,range:span == nil ? .invalid : range,final:final) else {return}
        guard let span else {
            update(words,final,nil,nil)
            return
        }
        let result=turn.receive(words,samples:span,final:final,inSpeech:inSpeech)
        for segment in result.committed {publish(segment,final:true)}
        if let preview=result.preview {publish(preview,final:false)}
    }
    private func publish(_ segment:DictationTurn.Segment,final:Bool) {
        let excerpt=audio.excerpt(samples:segment.samples,final:final)
        update(segment.words,final,excerpt,segment.samples.upperBound)
    }
    func feed(_ bytes:Data,rate:UInt32) -> Range<Int> {
        let first=audio.end
        let input=resampler.convert(bytes,rate:rate)
        if cloud != nil || local != nil {
            audio.append(input)
            return first..<audio.end
        }
        guard !input.isEmpty,let format=Self.format,
              let block=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:AVAudioFrameCount(input.count)),
              let dst=block.int16ChannelData?[0] else {return first..<first}
        input.withUnsafeBufferPointer {p in
            if let base=p.baseAddress {dst.update(from:base,count:input.count)}
        }
        block.frameLength=AVAudioFrameCount(input.count)
        let start=CMTime(value:nextSample,timescale:16000)
        audio.append(input)
        guard case .enqueued=stream.continuation.yield(AnalyzerInput(buffer:block,bufferStartTime:start)) else {
            unavailable()
            return first..<first
        }
        return first..<audio.end
    }
    func recoverFinal(signalEnd:Int=0) {
        audio.speech.observe(signalEnd:signalEnd,through:audio.end)
        if let local {local.advance(&audio,signalEnd:signalEnd);return}
        if let cloud {cloud.advance(&audio,signalEnd:signalEnd);return}
        if let segment=turn.recoverFinal(through:audio.end) {publish(segment,final:true)}
    }
    // On key-up there will be no silence packets. Flush through the last
    // submitted sample and wait for the same result stream as hands-free.
    func releaseKey() async throws {
        while state == .preparing {try await Task.sleep(for:.milliseconds(15))}
        try Task.checkCancellation()
        guard state == .ready else {throw CancellationError()}
        audio.speech.release(through:audio.end)
        if local != nil || cloud != nil {
            finalizePause(signalEnd:audio.end)
            try await local?.drain()
            try await cloud?.drain()
            return
        }
        guard let analyzer else {throw CancellationError()}
        let end=audio.end
        guard end>0 else {return}
        finishingHeld=true
        stream.continuation.finish()
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        await worker?.value
        guard state == .ready,!Task.isCancelled else {throw CancellationError()}
        if let segment=turn.finished(through:end) {publish(segment,final:true)}
    }
    func finalizePause(signalEnd:Int) {
        audio.speech.close(signalEnd:signalEnd,through:audio.end)
        if let local {local.advance(&audio,signalEnd:signalEnd,final:true);return}
        if let cloud {cloud.advance(&audio,signalEnd:signalEnd,final:true);return}
        if let segment=turn.pause(signalEnd:signalEnd,through:audio.end) {publish(segment,final:true)}
        if state == .preparing {deferredPause=audio.end;return}
        finalize(through:audio.end)
    }
    private func finalize(through end:Int) {
        guard let analyzer,end>0 else {return}
        // Pin the end to the last submitted sample of THIS pause, even
        // if recognition is behind or more speech arrives before the hop.
        let last=CMTime(value:Int64(end)-1,timescale:16000)
        Task { [weak self] in
            do {
                try await analyzer.finalize(through:last)
                // Give the result stream a chance to deliver its queued tail.
                await Task.yield()
                guard let self,state == .ready,!finishingHeld,let segment=turn.finished(through:end) else {return}
                publish(segment,final:true)
            } catch {if !Task.isCancelled {MicTrace.shared.event("dictation_finalize_error")}}
        }
    }
    func stop() {
        state = .stopped
        local?.stop()
        cloud?.stop()
        turn=DictationTurn()
        inSpeech={_,_ in false}
        emptyPreview={_ in}
        ready = {};failed = {};empty = {_ in};update = {_,_,_,_ in}
        stream.continuation.finish()
        worker?.cancel()
        worker = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        analyzer = nil
        resampler=VoiceResampler()
        audio=CaptionAudio()
    }
}
