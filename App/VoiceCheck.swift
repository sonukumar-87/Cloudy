import SwiftUI
import AVFoundation
import AssistantCore
import AssistantControl
import os

/// This level check uses the same input and echo path as the composer.
/// It never starts a transcriber or an agent session.
@MainActor enum VoiceDiagnostics {
    static func levels(direct:Bool,update:(String)->Void = {_ in}) async throws -> String {
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {throw VoiceFlowIssue.input}
        let uid = UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
        let recorder = try await VoiceRecorder.open(live:true,preferred:uid,allowDirect:direct)
        defer {_ = recorder.finish(keep:false)}
        guard let sample = recorder.liveSample else {throw VoiceFlowIssue.input}
        sample.useRollingBuffer()
        var peak = 0.0, received = false
        for tick in 0..<100 {
            try await Task.sleep(for:.milliseconds(50))
            while let block = sample.nextBlock() {
                received = true
                peak = max(peak,VoiceSession.rms(block.0))
            }
            if tick.isMultiple(of:2) {
                let level=Int((MicrophoneLevel.strength(sample.level)*100).rounded())
                update("Checking input · \(5-tick/20)s left · Level \(level)%")
            }
        }
        guard received else {throw VoiceFlowIssue.input}
        let echo = recorder.echoEnabled ? "Echo cancellation on" : "Direct input"
        return recorder.inputTitle+" · "+echo+" · peak \(Int(20*log10(max(0.000001,peak)))) dBFS"
    }
}

#if CLOUDY_MEASURE
extension VoiceDiagnostics {
    static let phrases = ["Draw a star", "Open the camera", "Move the pointer to the middle"]
    private nonisolated static func collect(_ stream:AsyncStream<(Data,UInt32)>.Continuation) -> AVSpeechSynthesizer.BufferCallback {
        { buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer,pcm.frameLength > 0 else { stream.finish(); return }
            let clip = VoiceSample(rate:UInt32(pcm.format.sampleRate))
            clip.append(pcm)
            while let packet = clip.nextBlock() { stream.yield(packet) }
        }
    }
    static func synthesize(_ phrase:String) async throws -> (Data,UInt32) {
        let voice = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string:phrase)
        utterance.voice = AVSpeechSynthesisVoice(language:"en-US")
        let (stream,channel) = AsyncStream<(Data,UInt32)>.makeStream()
        let timer = Task { try? await Task.sleep(for:.seconds(6)); channel.finish() }
        defer { timer.cancel(); voice.stopSpeaking(at:.immediate) }
        voice.write(utterance,toBufferCallback:collect(channel))
        var bytes = Data(), rate:UInt32 = 0
        for await (data,hz) in stream {
            try Task.checkCancellation()
            guard rate == 0 || rate == hz else { throw VoiceFlowIssue.input }
            rate = hz
            bytes.append(data)
            if bytes.count > Int(hz)*12 { throw VoiceFlowIssue.longTurn }
        }
        guard rate > 0,!bytes.isEmpty else { throw VoiceFlowIssue.input }
        return (bytes,rate)
    }
    static func test(_ phrase:String,profile:UUID) async throws -> String {
        let (pcm,rate) = try await synthesize(phrase)
        var gate = SpeechSlicer(pause:10)
        let padded = Data(count:Int(rate))+pcm+Data(count:Int(rate)*2)
        let events = try gate.feed(padded,rate:rate)
        guard events.contains(where:{if case .end = $0 { true } else { false }}) else { return "Speech detector missed the generated phrase." }
        let started = DispatchTime.now().uptimeNanoseconds
        let socket = LiveTranscription(profile:profile)
        do {
            var committed = false
            for event in events {
                if case let .pcm(data) = event {
                    try await socket.append(data,rate:rate)
                }
                if case .end = event { committed = true; break }
            }
            guard committed else { throw VoiceFlowIssue.input }
            let words = try await socket.finish()
            let ms = (DispatchTime.now().uptimeNanoseconds-started)/1_000_000
            return "“\(words.prefix(100))” · \(ms) ms"
        } catch {
            await socket.cancel()
            throw error
        }
    }
    static func checkPeer(profile:UUID) async throws -> String {
        let peer = RealtimePeer(profile:profile)
        var recordings:[(Data,UInt32)] = []
        for phrase in phrases { recordings.append(try await synthesize(phrase)) }
        var started = 0, ended = 0, deltas = 0, results:[String] = []
        var ready = false, problem:String?
        let start = DispatchTime.now().uptimeNanoseconds
        peer.event = { event in
            switch event {
            case .ready: ready = true
            case .start: started += 1
            case .end: ended += 1
            case .partial: deltas += 1
            case let .final(_,words): results.append(words)
            case let .denied(reason),let .disconnected(reason): problem = reason
            case .rejected: problem = "A turn was rejected"
            }
        }
        peer.start()
        defer { peer.close() }
        while !ready && problem == nil { try await Task.sleep(for:.milliseconds(40)) }
        if let problem { return problem }
        let ms = (DispatchTime.now().uptimeNanoseconds-start)/1_000_000
        for (bytes,hz) in recordings {
            guard problem == nil else { break }
            try await peer.append(bytes,rate:hz)
            try await peer.append(Data(count:Int(hz)*2),rate:hz)
        }
        for _ in 0..<380 {
            if problem != nil || results.count == recordings.count { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        if let problem { return problem }
        func clean(_ s:String) -> String { String(s.lowercased().filter(\.isLetter)) }
        let matched = zip(results,phrases).filter { clean($0) == clean($1) }.count
        return "WebRTC \(ms) ms · VAD \(started)/\(ended) · \(deltas) deltas · \(matched)/3 matches · "+results.map{String($0.prefix(48))}.joined(separator:" / ")
    }
}

/// A clocked, memory-only input. No mic, playback loopback or microphone
/// permission. This exercises the same sample buffers as the real recorder.
@MainActor final class GeneratedVoice {
    let rate:UInt32
    let sample:VoiceSample
    private let block:AVAudioPCMBuffer
    private var audio = Data()
    private var cursor = 0
    private var pump:Task<Void,Never>?
    init(rate:UInt32) throws {
        self.rate = rate
        sample = VoiceSample(rate:rate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate:Double(rate),channels:1),
              let packet = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:rate/50) else { throw VoiceFlowIssue.input }
        block = packet
        block.frameLength = block.frameCapacity
    }
    func start() {
        pump = Task { [weak self] in
            var tick = ContinuousClock.now
            while !Task.isCancelled {
                guard let self else { return }
                fill()
                tick = tick.advanced(by:.milliseconds(20))
                do { try await Task.sleep(until:tick,clock:.continuous) } catch { return }
            }
        }
    }
    private func fill() {
        guard let samples = block.floatChannelData?[0] else { return }
        for i in 0..<Int(block.frameLength) {
            if cursor+1 < audio.count {
                let raw = UInt16(audio[cursor]) | UInt16(audio[cursor+1]) << 8
                samples[i] = Float(Int16(bitPattern:raw))/32768
                cursor += 2
            } else { samples[i] = 0 }
        }
        sample.append(block)
    }
    func speak(_ data:Data) async throws {
        guard cursor >= audio.count else { throw VoiceFlowIssue.input }
        cursor = 0
        audio = data
        while cursor < audio.count { try await Task.sleep(for:.milliseconds(10)) }
    }
    func stop() { pump?.cancel();pump = nil;sample.finishInput();audio = Data() }
}

extension VoiceDiagnostics {
    static func continuous(profile:UUID) async throws -> String {
        let script = ["Open the camera", "Draw a star", "Stop listening"]
        var clips:[Data] = [], rate:UInt32 = 0
        for phrase in script {
            let (audio,hz) = try await synthesize(phrase)
            guard rate == 0 || rate == hz else { throw VoiceFlowIssue.input }
            rate = hz; clips.append(audio)
        }
        let input = try GeneratedVoice(rate:rate)
        let live = VoiceSession()
        var ready = 0, starts = 0, updated = false, earlyText = false
        var turns:[VoiceIntent.Directive] = [], problem:String?
        var clock = [Int]()
        let begin = DispatchTime.now().uptimeNanoseconds
        func ms()->Int { Int((DispatchTime.now().uptimeNanoseconds-begin)/1_000_000) }
        var firstPreview:Int?
        live.onPreview = { if firstPreview == nil { firstPreview = ms() } }
        live.onReady = { ready += 1; clock.append(ms()) }
        live.onDisplay = { status,text,hearing in
            if !text.isEmpty && (hearing || status == "Transcribing") {
                updated = true
                if hearing { earlyText = true }
            }
        }
        live.onWords = { _,words in turns.append(VoiceIntent.check(words)); clock.append(ms()) }
        live.onBarge = { starts += 1 }
        live.onError = { problem = $0 }
        defer { live.stop(); input.stop() }
        live.start(sample:input.sample,permitted:{ true })
        input.start()
        let buffered = ms()
        try await input.speak(clips[0])
        try await Task.sleep(for:.milliseconds(800))
        try await input.speak(clips[1])
        for _ in 0..<360 where problem == nil && turns.count < 2 { try await Task.sleep(for:.milliseconds(50)) }
        if problem == nil && turns.count == 2 {
            try await Task.sleep(for:.milliseconds(200))
            try await input.speak(clips[2])
            for _ in 0..<330 where problem == nil && turns.count < 3 { try await Task.sleep(for:.milliseconds(50)) }
        }
        if let problem { return problem }
        let correct = zip(turns,script).filter { turn,phrase in
            if case .task(let text) = turn { return text.lowercased().filter(\.isLetter) == phrase.lowercased().filter(\.isLetter) }
            return turn == .end && phrase == script.last
        }.count
        return "Live \(correct)/3 · \(starts) starts · \(ready) decoder starts · text \(updated) · during speech \(earlyText) · buffer \(buffered) ms · first caption \(firstPreview ?? -1) ms · ready/finals \(clock) ms"
    }
}

extension VoiceDiagnostics {
    static func webcam(profile:UUID) async throws -> String {
        let (bytes,rate) = try await synthesize("Open webcam")
        let source = try GeneratedVoice(rate:rate), live = VoiceSession()
        var ready = false, problem:String?
        var command:InstantCommand?
        var finalized:UInt64 = 0
        live.onReady = { ready = true }
        live.onError = {problem = $0}
        live.onWords = { _,text in
            finalized = DispatchTime.now().uptimeNanoseconds
            guard case let .task(words) = VoiceIntent.check(text),
                  let value = InstantCommand.parse(words), value == .open("Photo Booth") else {
                problem = "Unexpected recognition. No action taken.";return
            }
            command = value
        }
        defer {live.stop();source.stop()}
        live.start(sample:source.sample,permitted:{true})
        source.start()
        for _ in 0..<900 where !ready && problem == nil {try await Task.sleep(for:.milliseconds(20))}
        guard ready else {return problem ?? "Voice timed out"}
        try await source.speak(bytes)
        let end = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<1600 where command == nil && problem == nil {try await Task.sleep(for:.milliseconds(5))}
        guard let command else {return problem ?? "No recognized request"}
        try Task.checkCancellation()
        let action = DispatchTime.now().uptimeNanoseconds
        _ = try await command.run()
        for _ in 0..<100 where NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.PhotoBooth" {try await Task.sleep(for:.milliseconds(15))}
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.PhotoBooth"
        let now = DispatchTime.now().uptimeNanoseconds
        return "Photo Booth frontmost \(front) · final to dispatch \((action-finalized)/1_000_000) ms · final to front \((now-finalized)/1_000_000) ms · audio end to front \(Int64(now/1_000_000)-Int64(end/1_000_000)) ms · 0 desktop calls"
    }
}

#endif

/// No desktop executor, history, reply synthesizer, or remote service is
/// attached. Keep only counters and fixed labels, even when a turn is refused.
@MainActor final class LocalVoiceTrial {
    private let filter=ComposerSession()
    enum Outcome:String,CaseIterable {
        case passed="Passed voice checks", unfinished="Unfinished", tooLong="Too long"
        case name="Skipped for missing wake name", indirect="No direct request", conversation="Side conversation"
        case background="Background speech", reported="Reported speech", filler="Filler"
        case invalid="Invalid request", empty="No words recognized"
    }
    private(set) var outcomes:[Outcome:Int]=[:]
    private(set) var started=0, level=0, signal=false
    private(set) var readyAt:ContinuousClock.Instant?
    private(set) var last="Waiting for speech"
    private(set) var failed=false, ended=false
    var drainSucceeded:Bool?
    var ready:Bool {readyAt != nil}
    var accepted:Int {outcomes[.passed,default:0]}
    var partial:Int {outcomes[.unfinished,default:0]}
    var empty:Int {outcomes[.empty,default:0]}
    var count:Int {outcomes.values.reduce(0,+)}
    var intent:Int {
        let reasons:[Outcome]=[.name,.indirect,.conversation,.background,.reported,.filler,.invalid]
        return reasons.reduce(0){$0+outcomes[$1,default:0]}
    }

    func secondsLeft(at now:ContinuousClock.Instant)->Int? {
        guard let readyAt else {return nil}
        return max(0,60-max(0,Int(readyAt.duration(to:now).components.seconds)))
    }
    var summary:String {
        guard started>0 || count>0 else {
            guard ready,!failed else {return "No results yet."}
            return signal ? "Input received. No speech detected." : "No microphone signal."
        }
        let totals="Speech starts \(started) · Final captions \(count-empty) · Passed voice checks \(accepted)"
        let reasons=Outcome.allCases.compactMap { outcome -> String? in
            guard outcome != .passed,let n=outcomes[outcome] else {return nil}
            return "\(outcome.rawValue) \(n)"
        }
        return ([totals]+reasons).joined(separator:" · ")
    }
    func listeningMessage(seconds:Int, requireName:Bool)->String {
        let policy=requireName ? "Wake name required" : "Wake name optional"
        // The previous refusal still belongs in the totals. It must never be
        // displayed as the instruction for the next turn after the toggle changes.
        let latest = last == Outcome.name.rawValue
            ? (requireName ? "Start with “Cloudy”." : "Ready for the next request.")
            : last
        let detail=started>0 || count>0 ? "\n"+summary : ""
        return "Listening · \(seconds)s left · Level \(level)%\n\(policy)\n\(latest)\(detail)"
    }
    private func record(_ outcome:Outcome) {
        guard !ended,!failed else {return}
        outcomes[outcome,default:0]+=1
        last=outcome.rawValue
    }
    func bind(_ live:VoiceSession,store:SettingsStore) {
        filter.connectVoicePolicy(live,store:store)
        live.onReady = { [weak self] in
            guard let self,readyAt==nil else {return}
            readyAt = .now
        }
        live.onLocalSpeech = { [weak self] in
            guard let self,!ended,!failed else {return}
            started+=1
            last="Speech detected"
        }
        live.onError = { [weak self] _ in self?.failed=true }
        live.meter = { [weak self] value in
            guard let self else {return}
            level=Int((MicrophoneLevel.strength(value)*100).rounded())
            if value.isFinite,value>0.0005 {signal=true}
        }
        live.onMiss={}
        live.onNameRequired={}
        live.onFocusMiss={_ in}
        live.onDeclined = { [weak self] result,reason in
            guard let self else {return}
            switch result {
            case .conversation:record(.conversation)
            case .pass:
                switch reason {
                case .name:record(.name)
                case .incomplete:record(.unfinished)
                case .indirect:record(.indirect)
                case .background:record(.background)
                case .reported:record(.reported)
                case .filler:record(.filler)
                case .invalid,nil:record(.invalid)
                }
            }
        }
        live.onCalibratedRoom = { [weak self] in self?.last="Adjusted to room noise. Ready for speech." }
        live.onEmptyResult = { [weak self] in self?.record(.empty) }
        live.onWords = { [weak self] _,words in
            guard let self,!ended,!failed else {return}
            let plan=SpokenInstruction(words).plan
            if plan == .end {ended=true;last="Stopped by voice";return}
            switch SpeechPhrase.completion(words,plan:plan) {
            case .needsMore:record(.unfinished)
            case .tooLong:record(.tooLong)
            case .ready:record(.passed)
            }
        }
    }
}

extension VoiceDiagnostics {
    /// The panel and the session controller cancel the same task. Keep the
    /// input reserved until the recorder and decoder have finished cleanup.
    static func startCheck(session:ComposerSession,
                           operation:@escaping @MainActor () async -> Void) -> Task<Void,Never>? {
        guard session.mayChangeVoiceInput else {return nil}
        session.checkingMicrophone=true
        let check=Task { @MainActor in
            defer {
                session.cancelMicrophoneCheck=nil
                session.checkingMicrophone=false
            }
            await operation()
        }
        session.cancelMicrophoneCheck={check.cancel()}
        return check
    }

    static func acoustic(store:SettingsStore,update:(String)->Void) async throws -> String {
        let acoustic=AcousticCheck()
        defer {withExtendedLifetime(acoustic) {}}
        return try await acoustic.run(store:store,update:update)
    }
    static func directInput(_ store:SettingsStore)->Bool {
        ComposerSession.permitsDirectStart(clip:false,hosted:false,spokenReplies:store.enabled("spokenStatus"))
    }
    // Intent checks are terminal here. In particular, no recognized text
    // reaches ComposerSession.acceptLocalFinal or an action queue.
    static func checkTurns(store:SettingsStore,update:(String)->Void) async throws -> String {
        guard LocalSpeechEngine.installed else {return "Install Parakeet in Voice to test recognition locally."}
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {throw VoiceFlowIssue.input}
        let profile=store.profile
        let uid=UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
        let voice=VoiceSession(), trial=LocalVoiceTrial()
        let caption=VoiceCaption(locale:LiveSpeechLocale.preferred(),engine:.parakeet)
        MicTrace.shared.beginLocalCheck(requireName:store.enabled("addressVoice"))
        defer {voice.stop();caption.stop();MicTrace.shared.end(check:true)}
        caption.prepare()
        try Task.checkCancellation()
        guard profile==store.profile else {throw CancellationError()}
        trial.bind(voice,store:store)
        let recorder=try await VoiceRecorder.open(live:true,preferred:uid,allowDirect:directInput(store))
        defer {_=recorder.finish(keep:false)}
        try Task.checkCancellation()
        guard let sample=recorder.liveSample else {throw VoiceFlowIssue.input}
        _=sample.beginListening()
        voice.checkingInput=true
        voice.start(sample:sample,prepared:caption) {
            store.profile==profile && AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        }
        let startupLimit=ContinuousClock.now.advanced(by:.seconds(60))
        do {
            while !trial.ended && !trial.failed {
                try Task.checkCancellation()
                if let seconds=trial.secondsLeft(at:.now) {
                    if seconds==0 {break}
                    update(trial.listeningMessage(seconds:seconds,requireName:store.enabled("addressVoice")))
                } else {
                    guard ContinuousClock.now<startupLimit else {return "Parakeet didn’t become ready. Check Voice settings."}
                    update("Starting Parakeet… · Level \(trial.level)%\nWait for Listening before speaking.")
                }
                try await Task.sleep(for:.milliseconds(100))
            }
            if trial.failed {return "Check interrupted. Check the input and local speech model.\n\(trial.summary)"}
            if trial.ended {return "Stopped by voice.\n\(trial.summary)"}

            // Seal the input at timeout. Only finish already captured speech.
            // Explicit cancellation always stops immediately, without a drain.
            update("Finishing the last caption…\n\(trial.summary)")
            let drain=Task { @MainActor in
                do {
                    try Task.checkCancellation()
                    try await voice.drainHeldSpeech { _=recorder.finish(keep:false) }
                    trial.drainSucceeded=true
                } catch {trial.drainSucceeded=false}
            }
            defer {drain.cancel()}
            let deadline=ContinuousClock.now.advanced(by:.seconds(3))
            while trial.drainSucceeded==nil && ContinuousClock.now<deadline {
                try await Task.sleep(for:.milliseconds(50))
            }
            try Task.checkCancellation()
            guard trial.drainSucceeded==true,!trial.failed else {return "Some results may be missing.\n\(trial.summary)"}
            return (trial.ended ? "Stopped by voice." : "Finished.")+"\n"+trial.summary
        } catch is CancellationError {
            return trial.count>0 ? "Stopped.\n\(trial.summary)" : "Stopped."
        }
    }
}

/// Optional speaker-to-microphone test. Only the current fixed, fully
/// recognized app launch is eligible. No planner, keystrokes or screen data.
@MainActor private final class AcousticCheck {
    private let synth = AVSpeechSynthesizer()
    private let input = VoiceSession()
    private let policy = ComposerSession()
    private var ready=false, failed=false
    private var armed:String?
    private var heard:InstantCommand?
    private var finals=0, verified=0

    func run(store:SettingsStore,update:(String)->Void) async throws -> String {
        guard LocalSpeechEngine.installed else {return "Install Parakeet in Voice before running this check."}
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {throw VoiceFlowIssue.input}
        let profile=store.profile
        let uid=UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
        let nameRequired=store.enabled("addressVoice")
        let trace=MicTrace.shared
        trace.beginLocalCheck(requireName:nameRequired)
        trace.event("acoustic_start")
        let panel=AcousticMeter()
        defer {panel.close()}
        input.meter={ [weak panel] value in panel?.read(value) }
        let decoder=VoiceCaption(locale:LiveSpeechLocale.preferred(),engine:.parakeet)
        defer {
            armed=nil
            synth.stopSpeaking(at:.immediate)
            input.stop()
            decoder.stop()
            trace.event("acoustic_verified_total",verified)
            trace.end(check:true)
        }
        decoder.prepare()
        policy.connectVoicePolicy(input,store:store)
        input.onReady={ [weak self] in self?.ready=true }
        input.onError={ [weak self] _ in self?.failed=true }
        input.onWords={ [weak self] _,text in
            guard let self else {return}
            if SpokenInstruction(text).plan == .end {failed=true;return}
            guard let armed,heard==nil else {return}
            finals+=1
            let words=ComposerSession.spokenLaunch(text) ?? text
            guard let parsed=InstantCommand.parse(words),parsed == .open(armed) else {
                trace.event("acoustic_other")
                return
            }
            if SpokenInstruction(text).body != ["open",armed.lowercased()] {
                trace.event("acoustic_resolved_variant")
            }
            heard=parsed
        }
        let recorder=try await VoiceRecorder.open(live:true,preferred:uid,allowDirect:VoiceDiagnostics.directInput(store))
        defer {_=recorder.finish(keep:false)}
        guard let sample=recorder.liveSample else {throw VoiceFlowIssue.input}
        _=sample.beginListening()
        panel.device(recorder.inputTitle)
        input.checkingInput=true
        input.start(sample:sample,prepared:decoder) {
            store.profile==profile && AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
        }
        let limit=ContinuousClock.now.advanced(by:.seconds(30))
        func tick() async throws {
            try await Task.sleep(for:.milliseconds(40))
            if panel.stopped {throw CancellationError()}
            guard store.profile==profile,!failed else {throw VoiceFlowIssue.input}
        }
        while !ready {
            guard ContinuousClock.now<limit else {return "Microphone did not become ready."}
            try await tick()
        }
        let india=AVSpeechSynthesisVoice(language:"en-IN")
        let us=AVSpeechSynthesisVoice(language:"en-US")
        for round in 0..<6 {
            // Give the previous cut time to retire. A live room can be
            // active even before the first prompt. Never speak over it.
            let silenceLimit=ContinuousClock.now.advanced(by:.seconds(12))
            var settled=0
            repeat {
                try await tick()
                settled = input.activity.idle ? settled+1 : 0
                guard ContinuousClock.now<silenceLimit else {
                    trace.event("acoustic_busy",round+1)
                    return "Still hearing sound between prompts. Verified \(verified) launches."
                }
            } while settled<8
            await input.waitForCaptions()
            let target=round.isMultiple(of:2) ? "Calculator":"Chess"
            let id=round.isMultiple(of:2) ? "com.apple.calculator":"com.apple.Chess"
            guard let url=InstalledApp.resolve(target),
                  Bundle(url:url)?.bundleIdentifier?.lowercased()==id.lowercased(),
                  url.standardizedFileURL.path.hasPrefix("/System/Applications/") else {
                return "This check needs the built-in Calculator and Chess apps."
            }
            try Task.checkCancellation()
            panel.show("Request \(round+1) of 6   ·   Open "+target)
            update("Playing request \(round+1) of 6 · \(verified) verified")
            let spoken=AVSpeechUtterance(string:(nameRequired ? "Cloudy, ":"")+"Open "+target)
            spoken.voice=round<3 ? (india ?? us) : (us ?? india)
            spoken.rate=round%3 == 2 ? 0.56 : 0.48
            heard=nil
            armed=target
            trace.event("acoustic_play",round+1)
            synth.speak(spoken)
            let end=ContinuousClock.now.advanced(by:.seconds(5))
            repeat {try await tick()} while (heard==nil || synth.isSpeaking) && ContinuousClock.now<end
            armed=nil
            if synth.isSpeaking {synth.stopSpeaking(at:.immediate)}
            if let heard {
                try Task.checkCancellation()
                trace.event("acoustic_recognized",round+1)
                let result=try await heard.run()
                let deadline=ContinuousClock.now.advanced(by:.seconds(1))
                func atFront()->Bool {
                    let front=NSWorkspace.shared.frontmostApplication
                    return front?.bundleIdentifier?.lowercased()==id.lowercased() &&
                        front?.bundleURL?.standardizedFileURL==url.standardizedFileURL
                }
                while !atFront(),ContinuousClock.now<deadline {try await tick()}
                if !result.problem && atFront() {
                    verified+=1
                    trace.event("acoustic_verified",round+1)
                }
            } else {trace.event("acoustic_timeout",round+1)}
            try await Task.sleep(for:.milliseconds(120))
        }
        return "\(verified) of 6 launches verified · \(finals) accepted captions. This checks the mic and local app commands. Headphones and echo cancellation can block playback."
    }
}

struct VoiceCheck:View {
    let profile:UUID
    let session:ComposerSession
    let preferences:SettingsStore
    @State private var job:Task<Void,Never>?
    @State private var result = "Ready"
    @State private var phrase = 0
    @State private var confirmRemoval = false
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            Label("Voice check",systemImage:"waveform").font(.title2.bold())
            Text("Try one complete request at a time for 60 seconds. Parakeet checks each caption locally for a direct request. Test voice commands runs no actions. Both tests keep audio and captions on this Mac and discard them.")
                .fixedSize(horizontal:false,vertical:true)
            MicChooser().disabled(job != nil)
            HStack {
                Button("Test voice commands") {
                    run("Starting a 60-second local check…") {
                        try await VoiceDiagnostics.checkTurns(store:preferences) {result=$0}
                    }
                }.buttonStyle(.borderedProminent)
                Button("Check level for 5s") {
                    run("Checking the input level…") {
                        try await VoiceDiagnostics.levels(direct:VoiceDiagnostics.directInput(preferences)) {result=$0}
                    }
                }
            }.disabled(job != nil || !session.mayChangeVoiceInput)
            if job == nil {
                Button("Play 6 requests and open Calculator and Chess") {
                    run("Preparing speaker and microphone check…") {
                        try await VoiceDiagnostics.acoustic(store:preferences) {result=$0}
                    }
                }.disabled(!session.mayChangeVoiceInput)
                .help("Plays speech through your speakers. Only these two app launches are allowed.")
            }
            if job != nil {Button("Stop check") {job?.cancel()}}
            else {
                Button("Remove an old saved voice…") {confirmRemoval=true}
                    .buttonStyle(.link)
                    .confirmationDialog("Delete this profile’s old voice data from Keychain?",isPresented:$confirmRemoval) {
                        Button("Remove saved voice",role:.destructive) {
                            guard preferences.profile == profile else {return}
                            Task {
                                do {
                                    try await VoiceReferenceStore.shared.forget(profile)
                                    result="No saved voice remains for this profile."
                                } catch {result="Couldn’t remove the old voice. Check Keychain access."}
                            }
                        }
                    } message: {Text("Cloudy no longer reads or compares saved voices.")}
            }
            #if CLOUDY_MEASURE
            Text("Test live transcription with one generated phrase. Only this phrase goes to OpenAI. API charges apply.")
            Button("Test generated speech") {
                let example = VoiceDiagnostics.phrases[phrase]
                phrase = (phrase+1)%VoiceDiagnostics.phrases.count
                run("Testing \(example)…") { try await VoiceDiagnostics.test(example,profile:profile) }
            }
            Button("Test three phrases over WebRTC") {
                run("Opening WebRTC with generated audio…") { try await VoiceDiagnostics.checkPeer(profile:profile) }
            }
            Button("Test local continuous voice") {
                run("Testing local dictation…") { try await VoiceDiagnostics.continuous(profile:profile) }
            }
            Button("Test generated “Open webcam” and launch Photo Booth") {
                run("Testing voice launch…") { try await VoiceDiagnostics.webcam(profile:profile) }
            }
            VoiceBenchPanel(session:session,preferences:preferences).disabled(job != nil)
            #endif
            ScrollView {
                Text(result).font(.callout.weight(.medium)).monospacedDigit().accessibilityIdentifier("voice.result")
                    .frame(maxWidth:.infinity,alignment:.leading)
            }
        }.padding(24).onDisappear { job?.cancel() }
    }
    private func run(_ label:String,_ block:@escaping @MainActor () async throws -> String) {
        guard job == nil else {return}
        job=VoiceDiagnostics.startCheck(session:session) {
            defer {job=nil}
            result=label
            do { try Task.checkCancellation(); result = try await block() }
            catch is CancellationError {result="Stopped."}
            catch { result = (error as? LocalizedError)?.errorDescription ?? "Check failed. Try again." }
        }
    }
}
