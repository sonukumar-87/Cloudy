import AssistantCore
import Foundation
import os

/// Keep recognition data in memory. Only fixed event names, a local sequence
/// number and a timestamp may enter the performance log.
enum VoiceTimeline {
    enum Event:String { case listening, ready, speechStart, speechEnd, captionBoundary, finalText, taskStart, stopped, rejected }
    private static let log = Logger(subsystem:"local.desktopassistant.app",category:"VoiceTiming")
    static func mark(_ event:Event,_ turn:Int = 0) {
        let ms = Int64(Date().timeIntervalSince1970*1000)
        MicTrace.shared.timeline(event,turn:turn)
        log.info("event=\(event.rawValue,privacy:.public) turn=\(turn,privacy:.public) utc_ms=\(ms,privacy:.public)")
    }
}

/// Deliberately independent of command routing. Require an address or an
/// imperative/question in unaddressed speech. Never execute partial text.
enum SpeechPhrase {
    /// Keep a short answer distinct from a new request after a pause.
    static func shortAnswer(_ words:String)->Bool {
        let tokens=terms(words)
        guard (1...7).contains(tokens.count) else {return false}
        let narration:Set<String>=["i","we","he","she","they","you","told","said","asked","was","were",
                                   "are","is","did","can","could","would","going","went","thanks","okay"]
        guard !tokens.contains(where:narration.contains) else {return false}
        return !SpokenInstruction(words).direct || ["on","the","in","to","with"].contains(tokens[0])
    }
    static func terms(_ text:String)->[String] {
        text.lowercased().split{!$0.isLetter && !$0.isNumber}.map(String.init)
    }
    private static let openPhrases = [
        ["could","you"],["can","you"],["would","you"],["i","want"],["i","need"],["i","mean"],
        ["i","was"],["and","please"],["i","want","you"],["i","need","you"],["you","know","what"],
        ["change","of","plans"],["on","second","thought"],["actually"]
    ]
    private static func dictation(_ body:[String])->Bool {
        ["type","write","dictate","transcribe","compose","draft"].contains(body.first ?? "")
    }
    // A decoder split right after "type" must not turn its object into
    // a control. A fresh address, correction or deliberate gap wins.
    static func literalControl(after prefix:String,tail:SpokenInstruction,gap:Int)->Bool {
        guard gap<LiveSpeechGate.pauseSamples,!tail.addressed,!tail.immediate,!tail.correction else {return false}
        let body=SpokenInstruction(prefix).body
        guard dictation(body) else {return false}
        let text=tail.raw.trimmingCharacters(in:.whitespacesAndNewlines)
        if text.hasPrefix("“") || text.hasPrefix("\"") || text.hasPrefix("‘") ||
            prefix.hasSuffix("“") || prefix.hasSuffix("‘") {return true}
        let content=body.dropFirst()
        if content.elementsEqual(["the","word"]) || content.elementsEqual(["the","words"]) ||
            content.last == "quote" {return true}
        return content.isEmpty && tail.body.last != "now" && tail.body.first != "no"
    }
    static func unfinished(_ text:String)->Bool {
        let tokens = terms(text)
        guard let end = tokens.last else {return false}
        // Hold dangling grammar, never route to an app or guess a target.
        if ["and","then","or","but","because","with","using","into","from","for","to","of","my","the","a","an","some","um","uh"].contains(end) {return true}
        if openPhrases.contains(where:{tokens.suffix($0.count).elementsEqual($0)}),
           !dictation(SpokenInstruction(text).body) {return true}
        let body = tokens.drop(while:{["hey","cloudy","please","can","you","could","would","now"].contains($0)})
        // A target can arrive in the next final. Keep dictated content
        // such as "type click on" distinct from a command prefix.
        if end == "click" || tokens.suffix(2).elementsEqual(["click","on"]) {
            let command=SpokenInstruction(text).body
            if command == ["click"] || command == ["click","on"] {return true}
        }
        let waitingForObject = ["use","open","launch","click","select","find","type","write","dictate","transcribe","compose","draft","draw","make","search","switch","show","tell"].contains(end)
        let afterJoin = tokens.count>=2 && ["and","then","also","just","please","you","now"].contains(tokens[tokens.count-2])
        return body.isEmpty || ((body.count==1 || afterJoin) && waitingForObject)
    }
    /// Decide how long to listen, never which task to perform. Punctuation
    /// in a provisional transcript is not reliable evidence of completion.
    static func needsBreath(_ text:String) -> Bool {
        let request=SpokenInstruction(text)
        switch request.plan {
        case .end,.cancel,.clear,.pause,.resume,.pace:return false
        default:break
        }
        if unfinished(text) || request.body.count>=7 {return true}
        if case .later(let words)=request.plan {return words.isEmpty || unfinished(words)}
        return dictation(request.body) ||
            (!request.direct && request.body.count>=3)
    }
    static func continuation(_ words:String)->Bool {
        let head = terms(words)
        guard let first = head.first else {return false}
        // Timing and grammar determine whether this qualifies the current
        // goal. Never infer the actual task, app, or screen target here.
        if head.starts(with:["and","then"]) || head.starts(with:["and","after"]) {return false}
        return ["and","using","with","without","instead","actually","except","but"].contains(first) ||
            head.starts(with:["i","mean"]) || head.starts(with:["make","sure"])
    }
    static func join(_ first:String,_ second:String)->String {
        let left = first.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !left.isEmpty else {return second}
        let incoming = second.split(whereSeparator:{$0.isWhitespace})
        let prior = left.split(whereSeparator:{$0.isWhitespace})
        func key(_ t:Substring)->String {t.lowercased().trimmingCharacters(in:.punctuationCharacters)}
        var overlap = min(prior.count,incoming.count)
        while overlap > 0 && prior.suffix(overlap).map(key) != incoming.prefix(overlap).map(key) {overlap -= 1}
        if overlap == incoming.count {return left}
        var head = left
        if head.last == "." || head.last == "," {head.removeLast()}
        return head+" "+incoming.dropFirst(overlap).joined(separator:" ")
    }
}

enum VoiceIntent {
    enum Directive:Equatable { case ignore, task(String), cancel, clear, end }
    enum Rejection:Equatable {
        case invalid, incomplete, filler, name, background, reported, indirect
        var event:StaticString {
            switch self {
            case .invalid:"intent_invalid"
            case .incomplete:"intent_incomplete"
            case .filler:"intent_filler"
            case .name:"intent_name_required"
            case .background:"intent_background"
            case .reported:"intent_reported"
            case .indirect:"intent_indirect"
            }
        }
    }
    static func check(_ text:String,requireName:Bool = false,conversational:Bool = false,fragment:Bool = false,
                      background:Bool = false,joining:Bool = false,
                      requestInContext:Bool = false,
                      rejected:(Rejection)->Void = {_ in}) -> Directive {
        func ignore(_ reason:Rejection)->Directive {rejected(reason);return .ignore}
        let words = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !words.isEmpty,words.utf8.count <= 8192,LogRedactor.clean(words) == words else {return ignore(.invalid)}
        let instruction = SpokenInstruction(words)
        let seq = instruction.body
        guard !seq.isEmpty else {
            // An address on its own arms a following phrase but never starts work.
            let prefix = ["can you","could you","would you","i want you to","i need you to","you know what","on second thought","change of plans","actually"].contains(SpeechPhrase.terms(words).joined(separator:" "))
            return conversational && (instruction.addressed || (prefix && !requireName && !background)) ? .task(words) : ignore(.incomplete)
        }
        switch instruction.plan {
        case .end:return .end
        case .cancel:return .cancel
        case .clear:return .clear
        default:break
        }
        if ["thank you","thank you for watching","thanks for watching","thanks","yes","yeah","bye","hello","hmm",
            "hm","mm","subscribe","all right","alright","you","right","oh","nothing"].contains(seq.joined(separator:" ")) {
            return ignore(.filler)
        }
        if !instruction.addressed {
            guard !requireName else {return ignore(.name)}
            guard !background else {return ignore(.background)}
            guard !instruction.reported else {return ignore(.reported)}
            // A single name can complete a pending question. Having a task
            // running is never sufficient reason to accept a conversation.
            if !instruction.direct && !requestInContext && !(conversational && (joining || (fragment && seq.count == 1))) {return ignore(.indirect)}
        }
        return .task(words)
    }
}

/// An acoustic pause and a decoder final can arrive in either order.
/// A final in a noisy room closes its turn without inventing a silence.
struct LiveSpeechGate {
    enum Edge:Equatable {case began(Int), quiet(Int,finalize:Bool)}
    private static let onsetSamples=VoiceExcerpt.rate*60/1000
    static let pauseSamples=VoiceExcerpt.rate*295/1000
    private static let breathSamples=VoiceExcerpt.rate*1250/1000
    private static let minimumSignal=VoiceExcerpt.rate*120/1000
    private var active=0,quiet=0
    private(set) var nextID=0
    private(set) var speaking:Int?
    private var longerPause=false
    private var captionEnd:Int?
    private(set) var signalEnd=0
    private(set) var latestStart:Int?
    private(set) var submitted=0
    var idle:Bool {active==0}
    var confirmed:Bool {speaking != nil}
    init(after id:Int=0) {nextID=id}
    // Never enqueue audio after a possible pause before requesting its
    // final. The last quiet window is 5 ms so 295 ms stays exact.
    private var pauseLimit:Int {longerPause ? Self.breathSamples : Self.pauseSamples}
    var untilPause:Int { pauseLimit-quiet }
    mutating func noteCaption(_ text:String,endingAt end:Int) {
        guard !idle,ownsLatest(endingAt:end) else {return}
        captionEnd=end
        // Extending a quiet interval is safe. Shortening one after audio
        // has already been submitted would move the cut behind the cursor.
        if SpeechPhrase.needsBreath(text) {longerPause=true}
        else if submitted-signalEnd<Self.pauseSamples {longerPause=false}
    }
    var windowSamples:Int { min(VoiceExcerpt.rate/100,untilPause) }
    mutating func recordSubmission(through end:Int) {submitted=max(submitted,end)}
    // Use the decoder's 16 kHz clock. Keep the first signal sample even
    // while waiting for the 60 ms onset threshold.
    mutating func hear(_ signal:Bool,samples:Range<Int>)->Edge? {
        guard !samples.isEmpty else {return nil}
        recordSubmission(through:samples.upperBound)
        if signal {
            if idle {latestStart=samples.lowerBound}
            active += samples.count
            quiet=0
            signalEnd=samples.upperBound
            // A stale "Open Notes" preview must not cut a much longer
            // utterance when the recognizer falls behind.
            if active>=VoiceExcerpt.rate*5/2,captionEnd.map({signalEnd-$0>=VoiceExcerpt.rate}) ?? true {
                longerPause=true
            }
            if speaking==nil && active>=Self.onsetSamples {
                nextID+=1
                speaking=nextID
                return .began(nextID)
            }
        } else if !idle {
            // Before onset only consecutive signal counts. Once confirmed,
            // preserve short breaths and the original minimum voiced time.
            guard let speaking else {close();return nil}
            quiet += samples.count
            if quiet>=pauseLimit {
                defer {close()}
                return .quiet(speaking,finalize:active>=Self.minimumSignal)
            }
        }
        return nil
    }
    private mutating func close() {
        active=0
        quiet=0
        speaking=nil
        captionEnd=nil
        longerPause=false
    }
    func ownsLatest(endingAt end:Int?) -> Bool {
        guard let latestStart,let end else {return false}
        return end>latestStart && end<=submitted
    }
    mutating func final(endingAt end:Int?) -> Int? {
        guard ownsLatest(endingAt:end) else {return nil}
        let turn=speaking
        close()
        return turn
    }
}

/// One sample clock and pause detector for every live recognizer.
/// Only final segments become requests.
@MainActor final class VoiceSession {
    struct Reception {
        var accept:Bool
        var hold:Bool
        var rejection:VoiceIntent.Rejection?
        var directive:VoiceIntent.Directive?
    }
    // These values are scoped to one synchronous delivery. A subsequent
    // caption cannot inherit the previous speaker's intent.
    private(set) var requestInContext=false
    private(set) var acceptedDirective:VoiceIntent.Directive?
    var onMiss:()->Void = {}
    var onFocusMiss:(VoiceFocus.Result)->Void = {_ in}
    private let continuity = SpeechContinuity()
    private(set) var activity=LiveSpeechGate()
    private var inputResampler=VoiceResampler()
    private var window=Data()
    private var floor=0.0013
    private var foreground=0.0
    private var lastThreshold=0
    private struct Pause {
        let id:Int, start:Int, end:Int, background:Bool
    }
    private var pauses=[Pause]()
    private var previewTurn:Int?
    func hasNewerPreview(than turn:Int)->Bool { (previewTurn ?? 0)>turn }
    var onEmptyResult:()->Void = {}
    private var signalBackground=false
    var reception:((String,Bool)->Reception)?
    var holdChanged:(Bool)->Void = {_ in}
    private var holding = false
    private func hold(_ value:Bool) {
        guard value != holding else {return}
        holding = value
        holdChanged(value)
    }
    private var caption:VoiceCaption?
    private var recognitionLocale=Locale.current
    private var hosted:VoiceCaption.Hosted?
    private var selectedEngine:LocalSpeechEngine?
    private weak var liveSample:VoiceSample?
    private var packets:VoicePacketBuffer?
    private var pump:Task<Void,Never>?
    private var focus=VoiceFocus()
    private var previewJob:Task<Void,Never>?
    private var finalJob:Task<Void,Never>?
    private var inputGeneration=UUID()
    private var revision=0
    var focusChanged:(String)->Void = {_ in}
    var recognizeVoice:@Sendable (VoiceExcerpt) async throws -> VoiceFeatures = {try await VoiceEncoder.shared.extract($0)}
    var personalSpeech:@Sendable (String) async -> Bool = {await SpeechAudience.shared.soundsPersonal($0)}
    func configureFocus(_ reference:VoiceReference?,guest:Bool = false) {
        focus=VoiceFocus(reference,guest:guest)
        focusChanged(focus.description)
        MicTrace.shared.event(focus.reference == nil ? "speaker_automatic" : "speaker_saved")
    }
    private func invalidateResults() {
        inputGeneration=UUID()
        previewJob?.cancel()
        previewJob=nil
        finalJob?.cancel()
        finalJob=nil
        revision+=1
    }
    private var done = false
    private var sequence = 0
    private var permitted:()->Bool = {false}
    var onWords:(Int,String)->Void = {_,_ in}
    var onDisplay:(String,String,Bool)->Void = {_,_,_ in}
    var onError:(String)->Void = {_ in}
    var onCaptureStall:()->Bool = {false}
    var onBarge:()->Void = {}
    var onLocalSpeech:()->Void = {}
    var onReady:()->Void = {}
    var onLocalEnd:()->Void = {}
    var onPreview:()->Void = {}
    var meter:(Double)->Void = {_ in}

    private var lastWords = ContinuousClock.now
    private var preview = ""
    private var hearing = false
    func start(sample:VoiceSample,prepared:VoiceCaption? = nil,permitted:@escaping ()->Bool) {
        self.permitted = permitted
        VoiceTimeline.mark(.listening)
        replaceInput(sample,prepared:prepared)
    }
    func suspendInput() {
        detachDecoder()
        focus.changeInput()
        focusChanged(focus.description)
        onDisplay("Switching input","",false)
    }
    /// Keep the requested microphone open, but start a new recognition
    /// timeline. A final queued by the old decoder cannot cross this boundary.
    @discardableResult func setGuest(_ enabled:Bool)->Bool {
        guard !done,focus.setGuest(enabled) else {return false}
        let sample=liveSample
        detachDecoder()
        focusChanged(focus.description)
        onDisplay("Listening","",false)
        if let sample {
            // The old reader is stopped. Discard any blocks that arrived
            // during the handoff before starting the next reader.
            while sample.nextBlock() != nil {}
            replaceInput(sample)
        }
        return true
    }
    func drainHeldSpeech(stopInput:()->Void) async throws {
        guard let decoder=caption,let sample=liveSample,let packets,!done else {throw CancellationError()}
        pump?.cancel()
        pump=nil
        sample.finishInput()
        let remaining=packets.take()
        packets.stop()
        guard let remaining else {stopInput();throw VoiceFlowIssue.input}
        for block in remaining {
            _=consumeSpeech(block.0,rate:block.1,submit:{
                decoder.feed($0,rate:UInt32(VoiceExcerpt.rate))
            },finalize:{})
        }
        stopInput()
        try await decoder.releaseKey()
        try Task.checkCancellation()
        await waitForCaptions()
    }
    private func detachDecoder() {
        invalidateResults()
        continuity.reset()
        activity=LiveSpeechGate(after:max(sequence,activity.nextID))
        inputResampler=VoiceResampler()
        window=Data()
        floor=0.0013
        foreground=0
        lastThreshold=0
        pauses.removeAll()
        previewTurn=nil
        signalBackground=false
        hold(false)
        pump?.cancel()
        pump = nil
        packets?.stop()
        packets=nil
        caption?.stop()
        caption = nil
        liveSample = nil
        preview = ""
        hearing = false
        meter(0)
    }
    func replaceInput(_ sample:VoiceSample,prepared:VoiceCaption? = nil) {
        guard !done else {return}
        if caption != nil {suspendInput()}
        let packets=VoicePacketBuffer(sample)
        self.packets=packets
        liveSample=sample
        if let prepared {recognitionLocale=prepared.locale;hosted=prepared.hosted;selectedEngine=prepared.engine}
        let decoder = prepared ?? VoiceCaption(locale:recognitionLocale,hosted:hosted,engine:selectedEngine)
        caption = decoder
        decoder.ready = { [weak self,weak decoder] in
            guard let self,let decoder,!done,caption === decoder else {return}
            VoiceTimeline.mark(.ready)
            onReady()
        }
        decoder.failed = { [weak self,weak decoder] in
            guard let self,let decoder,!done,caption === decoder else {return}
            MicTrace.shared.event("dictation_unavailable")
            abort(decoder.failureReason)
        }
        decoder.update = { [weak self,weak decoder] words,final,audio,end in
            guard let self,let decoder,!done,caption === decoder else {return}
            enqueueCaption(words,final:final,audio:audio,endingAt:end)
        }
        decoder.empty = { [weak self,weak decoder] end in
            guard let self,let decoder,!done,caption === decoder else {return}
            emptyCaption(endingAt:end)
        }
        decoder.inSpeech = { [weak self,weak decoder] text,end in
            guard let self,let decoder,!done,caption === decoder else {return false}
            activity.noteCaption(text,endingAt:end)
            return activity.confirmed && activity.ownsLatest(endingAt:end)
        }
        decoder.start()
        guard !done,caption === decoder else {return}
        onDisplay("Listening","",false)
        pump = Task { [weak self] in
            var lastPacket = ContinuousClock.now, lastSignal = lastPacket
            var nextLevel = lastPacket, peak = 0.0, packetCount = 0
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(20))} catch {return}
                guard let self,!done,!Task.isCancelled,caption === decoder else {return}
                guard permitted() else {abort("Microphone or screen access changed.");return}
                let batch=packets.take()
                guard let batch,!batch.isEmpty || lastPacket.duration(to:.now) <= .seconds(3) else {
                    MicTrace.shared.event("capture_stall",batch == nil ? 1 : 0)
                    // A synchronous reconnect may already have suspended
                    // or replaced this decoder. Never stop the new one.
                    let recovering=onCaptureStall()
                    guard !done,caption === decoder else {return}
                    if recovering {suspendInput()}
                    else {abort("Microphone stopped sending audio. Check Sound input.")}
                    return
                }
                for block in batch {
                    lastPacket = .now
                    packetCount += 1
                    let level=consumeSpeech(block.0,rate:block.1,submit:{
                        decoder.feed($0,rate:UInt32(VoiceExcerpt.rate))
                    },finalize:{decoder.finalizePause(signalEnd:self.activity.signalEnd)})
                    peak=max(peak,level)
                    // Bound the decoder backlog even when several seconds
                    // of captured packets are consumed on the same tick.
                    decoder.recoverFinal(signalEnd:activity.signalEnd)
                    guard !done,caption === decoder else {return}
                }
                let level = sample.level
                if level > 0.0005 {lastSignal = .now}
                if ContinuousClock.now >= nextLevel {
                    // The UI level is amplified and clipped. Log peak RMS
                    // from the actual input blocks, independent of that view.
                    MicTrace.shared.event("mic_peak_dbfs",Int(20*log10(max(0.00001,peak))))
                    MicTrace.shared.event("packets",packetCount)
                    packetCount = 0;peak = 0
                    nextLevel = .now.advanced(by:.milliseconds(500))
                }
                meter(level)
                if batch.isEmpty {decoder.recoverFinal(signalEnd:activity.signalEnd)}
                recoverPreview()
                let state = lastSignal.duration(to:.now) > .seconds(4) ? "No mic signal" :
                    hearing ? "Hearing you" : "Listening"
                onDisplay(state,preview,hearing)
            }
        }
    }
    /// Submit each normalized packet immediately, including its incomplete
    /// analysis window. Split only where finalizePause could otherwise flush
    /// the next phrase already present in the same packet.
    @discardableResult func consumeSpeech(_ bytes:Data,rate:UInt32,
                                         submit:(Data)->Range<Int>,finalize:()->Void) -> Double {
        guard !done else {return 0}
        let packet:Data
        if rate==VoiceExcerpt.rate {
            packet=bytes
        } else {
            let pcm=inputResampler.convert(bytes,rate:rate)
            packet=pcm.withUnsafeBytes {Data($0)}
        }
        var peak=0.0,offset=packet.startIndex
        while offset<packet.endIndex {
            // The buffered prefix already belongs to the decoder. Count it
            // against the remaining quiet interval, never submit it twice.
            let limit=min(packet.endIndex,offset+activity.untilPause*2-window.count)
            let span=submit(packet[offset..<limit])
            guard span.count*2==limit-offset else {return peak}
            var start=span.lowerBound-window.count/2
            activity.recordSubmission(through:span.upperBound)
            while offset<limit {
                let size=activity.windowSamples
                let next=min(limit,offset+size*2-window.count)
                window.append(packet[offset..<next])
                offset=next
                guard window.count==size*2 else {break}
                let samples=start..<(start+size)
                start+=size
                peak=max(peak,analyzeWindow(samples,finalize:finalize))
            }
        }
        return peak
    }
    private func analyzeWindow(_ samples:Range<Int>,finalize:()->Void) -> Double {
        let rms=Self.rms(window)
        // The ambient estimate only learns from quiet frames. After loud
        // speech, a fan above that estimate could otherwise count as speech
        // indefinitely. Track sustained foreground energy within this turn
        // and allow a ~22 dB drop to count towards the same pause timer.
        if activity.idle {foreground=0}
        let relative=activity.confirmed ? foreground*0.08 : 0
        let cutoff=min(0.018,max(0.0010,relative,floor * (activity.confirmed ? 1.95 : 2.65)))
        let signal=rms>=cutoff
        continuity.feed(window,rate:VoiceExcerpt.rate,signal:signal)
        // The acoustic hint expires after one second of silence. Keep the
        // last voiced evidence through the longer dictation pause.
        if signal {signalBackground=continuity.likelyBackground}
        window.removeAll(keepingCapacity:true)
        let ticks=Double(samples.count)/Double(VoiceExcerpt.rate/50)
        if signal {
            // A click should not set the level for a whole sentence. Do
            // not decay through a breath and reopen on the same room tone.
            let level=min(rms,0.25)
            foreground += (level-foreground)*(1-pow(level>foreground ? 0.72 : 0.99,ticks))
        } else {
            // Scale the original 20 ms floor adjustment to each window.
            let retain=rms < floor ? 0.82 : 0.955
            floor += (rms-floor)*(1-pow(retain,ticks))
        }
        let threshold=Int(20*log10(cutoff))
        if abs(lastThreshold-threshold)>=4 {
            lastThreshold=threshold
            MicTrace.shared.event("local_gate_dbfs",threshold)
        }
        switch activity.hear(signal,samples:samples) {
        case .began(let turn):
            caption?.beganSpeech(at:activity.latestStart ?? samples.lowerBound)
            MicTrace.shared.event("local_speech")
            VoiceTimeline.mark(.speechStart,turn)
            onLocalSpeech()
        case .quiet(let turn,let flush):
            if flush,let onset=activity.latestStart {
                // Local results end at the cut, hosted ones at the last
                // voiced sample. Keep only metadata for outstanding turns.
                pauses.append(Pause(id:turn,start:onset,end:samples.upperBound,background:signalBackground))
                if pauses.count>32 {pauses.removeFirst()}
            }
            VoiceTimeline.mark(.speechEnd,turn)
            if flush {
                MicTrace.shared.event("local_pause")
                finalize()
            } else {caption?.discardNoise(through:samples.upperBound)}
        case nil:break
        }
        return rms
    }
    func recoverPreview(at now:ContinuousClock.Instant = .now) {
        abandonStalePreview(quiet:activity.idle,at:now)
    }
    /// An address, correction or stop may be revised many times before
    /// the local final. Losing the preview alone must never release an
    /// action into the middle of that utterance.
    func abandonStalePreview(quiet:Bool,at now:ContinuousClock.Instant = .now) {
        guard quiet,hearing || holding || !preview.isEmpty,
              lastWords.duration(to:now) > .seconds(2) else {return}
        preview = ""
        hearing = false
        previewTurn=nil
        if holding {MicTrace.shared.event("speech_hold_abandoned")}
        hold(false)
    }
    private func emptyCaption(endingAt end:Int) {
        let active=activity.ownsLatest(endingAt:end) ? activity.speaking : nil
        guard let turn=pauses.last(where:{$0.end==end})?.id ?? active else {return}
        MicTrace.shared.event("local_empty_final",turn)
        guard !hasNewerPreview(than:turn) else {return}
        if hearing || holding || !preview.isEmpty {onEmptyResult()}
        revision+=1
        previewJob?.cancel()
        previewJob=nil
        if activity.ownsLatest(endingAt:end) {
            _=activity.final(endingAt:end)
            continuity.finish(accepted:false)
        }
        clearPreview(through:turn)
    }
    /// A decoder may return nothing for several consecutive cuts. Resolve
    /// each result by sample position, before awaiting the speaker checks.
    private func beginCaption(_ words:String,final:Bool,endingAt end:Int?) -> (turn:Int,background:Bool?) {
        let pause=end.flatMap { sample in pauses.last {sample>$0.start && sample<=$0.end} }
        let latest=activity.ownsLatest(endingAt:end)
        let acousticID=pause?.id ?? (latest ? activity.speaking : nil)
        let turn=max(sequence+1,acousticID ?? 0)
        let background=pause?.background ?? (latest ? continuity.likelyBackground : nil)
        // A final for an earlier cut cannot cancel a newer preview job.
        if !final || (previewTurn ?? 0)<=turn {
            revision+=1
            previewJob?.cancel()
            previewJob=nil
            if !final {previewTurn=turn}
        }
        if final {
            sequence=turn
            beginFinal(words,endingAt:end)
        }
        return (turn,background)
    }
    /// Coalesce provisional revisions and serialize final turns. Neither an
    /// old partial nor a late model result can reach a replacement device.
    func enqueueCaption(_ words:String,final:Bool,audio:VoiceExcerpt?,endingAt end:Int? = nil) {
        guard !done else {return}
        let (turn,background)=beginCaption(words,final:final,endingAt:end)
        let stamp=revision,source=inputGeneration
        let prior=finalJob
        let job=Task { [weak self] in
            if let prior {await prior.value}
            guard let self,!done,inputGeneration==source,!Task.isCancelled else {return}
            let started=DispatchTime.now().uptimeNanoseconds
            // Provisional text must not mute a reply or hold a task on
            // behalf of someone standing next to the person using Cloudy.
            let assessVoice=final || focus.reference != nil
            if !final,assessVoice,(audio?.voicedSeconds ?? 0)<0.38 {return}
            let check=personalSpeech
            async let likelyPersonal=check(words)
            async let contextual = Self.contextual(words,final:final)
            var features:VoiceFeatures?
            if assessVoice,let audio {
                do {features=try await recognizeVoice(audio)}
                catch is CancellationError {return}
                catch {
                    guard !done,source==inputGeneration,!Task.isCancelled else {return}
                    MicTrace.shared.event("speaker_model_error")
                    abort("Voice focus couldn’t start. Reopen Cloudy and check Voice settings.")
                    return
                }
            }
            let personal=await likelyPersonal
            let evidence=await contextual
            guard !done,source==inputGeneration,!Task.isCancelled,final || revision==stamp else {return}
            let result=focus.assess(words,features:features,personal:personal)
            if final {
                MicTrace.shared.event("speaker_ms",Int((DispatchTime.now().uptimeNanoseconds-started)/1_000_000))
                switch result {
                case .otherSpeaker:MicTrace.shared.event("other_speaker",turn)
                case .multipleSpeakers:MicTrace.shared.event("mixed_speakers",turn)
                case .unclearSpeaker:MicTrace.shared.event("speaker_unclear",turn)
                case .conversation:MicTrace.shared.event("side_conversation",turn)
                case .pass:if focus.reference != nil && features != nil {MicTrace.shared.event("speaker_match",turn)}
                }
            }
            deliver(words,final:final,turn:turn,result:result,features:features,contextual:evidence,
                    endingAt:end,backgroundHint:background ?? false)
            if final && sequence==turn {finalJob=nil}
        }
        if final {finalJob=job} else {previewJob=job}
    }
    func waitForCaptions() async {
        await finalJob?.value
        await previewJob?.value
    }
    private nonisolated static func contextual(_ text:String,final:Bool) async -> Bool {
        guard final,text.utf8.count<=8192 else {return false}
        return await SpeechAudience.shared.requestedHelp(text)
    }
    private func beginFinal(_ words:String,endingAt end:Int? = nil) {
        // Recognition sees the whole submission, including the tail that
        // has not formed a detector window yet. Retain only its newer samples.
        let tailStart=activity.submitted-window.count/2
        if let end,end>tailStart,end<=activity.submitted {
            window.removeFirst((end-tailStart)*2)
        }
        if let id=activity.final(endingAt:end) {VoiceTimeline.mark(.captionBoundary,id)}
        MicTrace.shared.event("local_final_chars",words.count)
        onLocalEnd()
        VoiceTimeline.mark(.finalText,sequence)
    }
    func receiveCaption(_ words:String,final:Bool,features:VoiceFeatures? = nil,personal:Bool = false,contextual:Bool=false,
                        endingAt end:Int? = nil) {
        guard !done else {return}
        let (turn,background)=beginCaption(words,final:final,endingAt:end)
        let result=focus.assess(words,features:features,personal:personal)
        deliver(words,final:final,turn:turn,result:result,features:features,contextual:contextual,
                endingAt:end,backgroundHint:background)
    }
    private func deliver(_ words:String,final:Bool,turn:Int,result:VoiceFocus.Result,features:VoiceFeatures?,contextual:Bool=false,
                         endingAt end:Int? = nil,backgroundHint:Bool? = nil) {
        guard !done else {return}
        requestInContext=final && result == .pass && contextual
        defer {requestInContext=false;acceptedDirective=nil}
        if (previewTurn ?? 0)<=turn {lastWords = .now}
        let background=focus.reference==nil && (backgroundHint ?? continuity.likelyBackground)
        let policy:Reception
        if result == .pass, !focus.awaitingGuest || final {
            policy=reception?(words,background) ?? Reception(accept:true,hold:true)
        }
        else {policy=Reception(accept:false,hold:false)}
        if !final {
            preview = policy.accept ? words : ""
            if policy.accept && !hearing {onBarge()}
            hearing = policy.accept
            if hearing {onPreview()}
            if hearing && policy.hold {hold(true)}
            onDisplay(hearing ? "Hearing you" : "Listening",preview,hearing)
            return
        }
        // Before a guest is bound, stop controls must not seed a baseline
        // that could bias the first actual request.
        if activity.latestStart == nil || activity.ownsLatest(endingAt:end) {
            continuity.finish(accepted:policy.accept && !background && !focus.awaitingGuest)
        }
        if policy.accept {
            if !background,focus.learn(words,features:features) {
                focusChanged(focus.description)
                MicTrace.shared.event("speaker_locked",turn)
            }
            MicTrace.shared.event("local_dispatch",turn)
            if requestInContext {MicTrace.shared.event("request_in_context",turn)}
            acceptedDirective=policy.directive
            onWords(turn,words)
        } else {
            if let reason=policy.rejection {MicTrace.shared.event(reason.event,turn)}
            // Conflicting audience and request evidence can prompt the
            // matched speaker to address us. It never authorizes a task.
            let ambiguous=result == .conversation && contextual && !SpokenInstruction(words).reported
            if policy.rejection == .indirect || ambiguous,focus.reference != nil,features != nil {onMiss()}
            if result != .pass && result != .conversation {onFocusMiss(result)}
            if background {MicTrace.shared.event("background_voice",turn)}
            VoiceTimeline.mark(.rejected,turn)
        }
        clearPreview(through:turn)
    }
    private func clearPreview(through turn:Int) {
        guard !done,(previewTurn ?? 0)<=turn else {return}
        previewTurn=nil
        preview=""
        hearing=false
        hold(false)
        onDisplay("Listening","",false)
    }
    static func hasSignal(_ pcm:Data) -> Bool {rms(pcm) > 32.0/32768}
    static func rms(_ pcm:Data) -> Double {
        pcm.withUnsafeBytes { raw in
            var power = 0.0
            for i in stride(from:0,to:max(0,raw.count-1),by:2) {
                let x = Double(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:i,as:Int16.self)))
                power += x*x
            }
            return sqrt(power / Double(max(1,raw.count/2)))/32768
        }
    }
    private func abort(_ reason:String) {stop();onError(reason)}
    func stop() {
        guard !done else {return}
        done = true
        detachDecoder()
        focus=VoiceFocus()
        VoiceTimeline.mark(.stopped)
    }
}
