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
    static func unfinished(_ text:String)->Bool {
        let tokens = terms(text)
        guard let end = tokens.last else {return false}
        // Hold dangling grammar, never route to an app or guess a target.
        if ["and","then","or","but","because","with","using","into","from","for","to","of","my","the","a","an","some","um","uh"].contains(end) {return true}
        if ["could you","can you","would you","i want","i need","i mean","i was","and please","i want you","i need you","you know what","change of plans","on second thought","actually"].contains(tokens.suffix(3).joined(separator:" ")) {return true}
        let body = tokens.drop(while:{["hey","cloudy","please","can","you","could","would","now"].contains($0)})
        // A target can arrive in the next final. Keep dictated content
        // such as "type click on" distinct from a command prefix.
        if end == "click" || tokens.suffix(2).elementsEqual(["click","on"]) {
            let command=SpokenInstruction(text).body
            if command == ["click"] || command == ["click","on"] {return true}
        }
        let waitingForObject = ["use","open","launch","click","select","find","type","write","draw","make","search","switch","show","tell"].contains(end)
        let afterJoin = tokens.count>=2 && ["and","then","also","just","please","you","now"].contains(tokens[tokens.count-2])
        return body.isEmpty || ((body.count==1 || afterJoin) && waitingForObject)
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
    private static let pauseSamples=VoiceExcerpt.rate*295/1000
    private static let minimumSignal=VoiceExcerpt.rate*120/1000
    private var active=0,quiet=0
    private var nextID=0
    private var speaking:Int?
    private(set) var latestStart:Int?
    private var submitted=0
    var idle:Bool {active==0}
    // Use the decoder's 16 kHz clock. Keep the first signal sample even
    // while waiting for the 60 ms onset threshold.
    mutating func hear(_ signal:Bool,samples:Range<Int>)->Edge? {
        guard !samples.isEmpty else {return nil}
        submitted=samples.upperBound
        if signal {
            if idle {latestStart=samples.lowerBound}
            active += samples.count
            quiet=0
            if speaking==nil && active>=Self.onsetSamples {
                nextID+=1
                speaking=nextID
                return .began(nextID)
            }
        } else if !idle {
            quiet += samples.count
            if quiet>=Self.pauseSamples {
                defer {close()}
                if let speaking {return .quiet(speaking,finalize:active>=Self.minimumSignal)}
            }
        }
        return nil
    }
    private mutating func close() {
        active=0
        quiet=0
        speaking=nil
    }
    func ownsLatest(endingAt end:Int?) -> Bool {
        guard let latestStart,let end else {return false}
        return end>latestStart && end<=submitted
    }
    mutating func final(endingAt end:Int?) -> Int? {
        guard let speaking,ownsLatest(endingAt:end) else {return nil}
        close()
        return speaking
    }
}

/// The live microphone has one consumer. Only Apple on-device final
/// segments become requests. No server, socket, second VAD or correction.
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
    private let continuity = SpeechContinuity()
    private var activity=LiveSpeechGate()
    private var lastPause:(start:Int,end:Int,background:Bool)?
    var reception:((String,Bool)->Reception)?
    var holdChanged:(Bool)->Void = {_ in}
    private var holding = false
    private func hold(_ value:Bool) {
        guard value != holding else {return}
        holding = value
        holdChanged(value)
    }
    private var caption:VoiceCaption?
    private weak var liveSample:VoiceSample?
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
            // Discard pending blocks from the previous speaker. The live
            // sample is a bounded rolling buffer, consumed only on this actor.
            while sample.nextBlock() != nil {}
            replaceInput(sample)
        }
        return true
    }
    private func detachDecoder() {
        invalidateResults()
        continuity.reset()
        activity=LiveSpeechGate()
        lastPause=nil
        hold(false)
        pump?.cancel()
        pump = nil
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
        sample.useRollingBuffer()
        liveSample=sample
        let decoder = prepared ?? VoiceCaption()
        caption = decoder
        decoder.ready = { [weak self,weak decoder] in
            guard let self,!done,caption === decoder else {return}
            VoiceTimeline.mark(.ready)
            onReady()
        }
        decoder.failed = { [weak self,weak decoder] in
            guard let self,!done,caption === decoder else {return}
            MicTrace.shared.event("dictation_unavailable")
            abort("Mac dictation stopped. Check the language under System Settings › Keyboard › Dictation.")
        }
        decoder.update = { [weak self,weak decoder] words,final,audio,end in
            guard let self,!done,caption === decoder else {return}
            enqueueCaption(words,final:final,audio:audio,endingAt:end)
        }
        decoder.start()
        guard !done,caption === decoder else {return}
        onDisplay("Listening","",false)
        pump = Task { [weak self] in
            var lastPacket = ContinuousClock.now, lastSignal = lastPacket
            var nextLevel = lastPacket, peak = 0.0, packetCount = 0
            var floor = 0.0013, lastThreshold = 0
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(20))} catch {return}
                guard let self,!done,!Task.isCancelled,caption === decoder else {return}
                guard permitted() else {abort("Microphone or screen access changed.");return}
                if sample.lostAudio || lastPacket.duration(to:.now) > .seconds(3) {
                    MicTrace.shared.event("capture_stall",sample.lostAudio ? 1 : 0)
                    abort("Microphone stopped sending audio. Check Sound input.")
                    return
                }
                while let block = sample.nextBlock() {
                    lastPacket = .now
                    packetCount += 1
                    let samples=decoder.feed(block.0,rate:block.1)
                    let rms = Self.rms(block.0)
                    peak = max(peak,rms)
                    let cutoff = min(0.018,max(0.0010,floor * (activity.idle ? 2.65 : 1.95)))
                    let signal = rms >= cutoff
                    continuity.feed(block.0,rate:Int(block.1),signal:signal)
                    if !signal {floor += (rms-floor)*(rms < floor ? 0.18 : 0.045)}
                    let threshold = Int(20*log10(cutoff))
                    if abs(lastThreshold-threshold) >= 4 {
                        lastThreshold = threshold
                        MicTrace.shared.event("local_gate_dbfs",threshold)
                    }
                    switch activity.hear(signal,samples:samples) {
                    case .began(let turn):
                        MicTrace.shared.event("local_speech")
                        VoiceTimeline.mark(.speechStart,turn)
                        onLocalSpeech()
                    case .quiet(let turn,let finalize):
                        if let start=activity.latestStart {
                            lastPause=(start,samples.upperBound,continuity.likelyBackground)
                        }
                        VoiceTimeline.mark(.speechEnd,turn)
                        if finalize {
                            MicTrace.shared.event("local_pause")
                            decoder.finalizePause()
                        }
                    case nil:break
                    }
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
                abandonStalePreview(quiet:activity.idle)
                let state = lastSignal.duration(to:.now) > .seconds(4) ? "No mic signal" :
                    hearing ? "Hearing you" : "Listening"
                onDisplay(state,preview,hearing)
            }
        }
    }
    /// An address, correction or stop may be revised many times before
    /// the local final. Losing the preview alone must never release an
    /// action into the middle of that utterance.
    func abandonStalePreview(quiet:Bool,at now:ContinuousClock.Instant = .now) {
        guard quiet,hearing || holding || !preview.isEmpty,
              lastWords.duration(to:now) > .seconds(2) else {return}
        preview = ""
        hearing = false
        if holding {MicTrace.shared.event("speech_hold_abandoned")}
        hold(false)
    }
    /// Coalesce provisional revisions and serialize final turns. Neither an
    /// old partial nor a late model result can reach a replacement device.
    func enqueueCaption(_ words:String,final:Bool,audio:VoiceExcerpt?,endingAt end:Int? = nil) {
        guard !done else {return}
        revision+=1
        let stamp=revision,source=inputGeneration
        previewJob?.cancel()
        previewJob=nil
        let prior=finalJob
        // Capture the evidence before asynchronous speaker checks. A late
        // result from the last pause must not borrow the new speaker's frames.
        let background:Bool
        if let end,let pause=lastPause,end>pause.start,end<=pause.end {
            background=pause.background
        } else {
            background=activity.ownsLatest(endingAt:end) && continuity.likelyBackground
        }
        if final {beginFinal(words,endingAt:end)}
        let turn=sequence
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
                    endingAt:end,backgroundHint:background)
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
        sequence+=1
        if let id=activity.final(endingAt:end) {VoiceTimeline.mark(.captionBoundary,id)}
        MicTrace.shared.event("local_final_chars",words.count)
        onLocalEnd()
        VoiceTimeline.mark(.finalText,sequence)
    }
    func receiveCaption(_ words:String,final:Bool,features:VoiceFeatures? = nil,personal:Bool = false,contextual:Bool=false) {
        guard !done else {return}
        if final {beginFinal(words)}
        let result=focus.assess(words,features:features,personal:personal)
        deliver(words,final:final,turn:sequence,result:result,features:features,contextual:contextual)
    }
    private func deliver(_ words:String,final:Bool,turn:Int,result:VoiceFocus.Result,features:VoiceFeatures?,contextual:Bool=false,
                         endingAt end:Int? = nil,backgroundHint:Bool? = nil) {
        guard !done else {return}
        requestInContext=final && result == .pass && contextual
        defer {requestInContext=false;acceptedDirective=nil}
        lastWords = .now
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
        preview = ""
        hearing = false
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
            if policy.rejection == .indirect,focus.reference != nil,features != nil {onMiss()}
            if background {MicTrace.shared.event("background_voice",turn)}
            VoiceTimeline.mark(.rejected,turn)
        }
        hold(false)
        if !done {onDisplay("Listening","",false)}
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
