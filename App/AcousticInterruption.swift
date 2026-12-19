import AppKit
import AVFoundation
import AssistantCore

/// A non-activating meter stays in sight when a test opens another app.
/// Only the fixed test cue is displayed. The room transcript is discarded.
@MainActor final class AcousticMeter: NSObject {
    private let panel=NSPanel(contentRect:NSRect(x:0,y:0,width:330,height:138),
                              styleMask:[.titled,.utilityWindow,.nonactivatingPanel],backing:.buffered,defer:false)
    private let cue=NSTextField(labelWithString:"Preparing the microphone…")
    private let title=NSTextField(labelWithString:"Starting local speech")
    private let bar=NSLevelIndicator()
    private(set) var stopped=false
    override init() {
        super.init()
        panel.title="Cloudy  ·  Live microphone check"
        panel.level = .floating
        panel.hidesOnDeactivate=false
        panel.isReleasedWhenClosed=false
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary]
        title.font = .systemFont(ofSize:12)
        title.textColor = .secondaryLabelColor
        cue.font = .systemFont(ofSize:15,weight:.semibold)
        bar.levelIndicatorStyle = .continuousCapacity
        bar.minValue=0
        bar.maxValue=100
        bar.fillColor = .systemTeal
        bar.setAccessibilityLabel("Live microphone level")
        let stop=NSButton(title:"Stop check",target:self,action:#selector(cancel))
        for (view,y,h) in [(title as NSView,100,21),(bar,78,14),(cue,43,25),(stop,7,30)] {
            view.frame=NSRect(x:16,y:y,width:298,height:h)
            panel.contentView?.addSubview(view)
        }
        if let area=NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x:area.maxX-348,y:area.maxY-18))
        }
        panel.orderFrontRegardless()
    }
    @objc private func cancel() {stopped=true;show("Stopping…")}
    func device(_ name:String) {title.stringValue="Listening  ·  "+name}
    func read(_ rms:Double) {bar.doubleValue=100*MicrophoneLevel.strength(rms)}
    func show(_ prompt:String) {cue.stringValue=prompt}
    func close() {panel.orderOut(nil)}
}

#if DEBUG || CLOUDY_ACOUSTIC_CHECK
/// In a signed development build only, play a fixed script into the room.
/// Verify effects from the live task and frontmost app, never from a caption.
@MainActor final class InterruptionCheck {
    private enum Cue:Int,CaseIterable {
        case play,speed,interrupt,pause,resume,listen,cancel,sketch
        var phrase:String {
            switch self {
            case .play:"Play chess and win"
            case .speed:"Go faster"
            case .interrupt:"Open Calculator"
            case .pause:"Pause the task"
            case .resume:"Resume the task"
            case .listen:"Can you hear me?"
            case .cancel:"Cancel Chess"
            case .sketch:"Draw a cube"
            }
        }
        @MainActor func admits(_ words:String)->Bool {
            let turn=SpokenInstruction(words)
            switch self {
            case .listen:return turn.microphoneCheck
            case .sketch:return InkIntent.standalone(words) == .cube
            case .cancel:return turn.plan == .cancel && turn.cancellationApp=="chess"
            case .play:return LocalChess.supports(words)
            case .interrupt:return InstantCommand.parse(ComposerSession.spokenLaunch(words) ?? words) == .open("Calculator")
            default:return turn.plan == SpokenInstruction(phrase).plan && turn.plan != .ordinary
            }
        }
    }
    private let speaker=AVSpeechSynthesizer()
    private var current:Cue?
    private var heard=false,ready=false,ended=false
    private var game:WindowAgent?
    private var verified=0
    private let trace=MicTrace.shared

    private func accept(_ words:String)->Bool {
        if SpokenInstruction(words).plan == .end {ended=true;return false}
        guard let current,!heard,current.admits(words) else {
            trace.event("acoustic_unexpected")
            return false
        }
        heard=true
        trace.event("acoustic_heard",current.rawValue+1)
        return true
    }
    private func verifiedEffect(_ cue:Cue,hub:AgentHub,before:Int,session:ComposerSession)->Bool {
        if cue == .sketch {return session.liveCheckInkVisible && session.answer=="Wireframe cube"}
        if cue == .listen {
            return session.liveCheckInkVisible && session.pages.joined()=="Yes, I can hear you." && (game == nil || game?.active == true)
        }
        if cue == .play,game == nil {game=hub.controlledTask}
        guard let game,game.target.appleChess,game.calls==0 else {return false}
        if cue == .cancel {return !game.active && hub.running==0}
        guard game.active,hub.controlledTask === game else {return false}
        switch cue {
        case .play:return game.verifiedMoves>0
        case .speed:return game.pace == .faster
        case .interrupt:return Self.calculatorFront && !game.paused
        case .pause:return game.paused
        case .resume:return !game.paused && game.verifiedMoves>before
        case .cancel,.sketch,.listen:return false
        }
    }
    private static var calculatorFront:Bool {
        let app=NSWorkspace.shared.frontmostApplication
        return app?.bundleIdentifier?.lowercased()=="com.apple.calculator" &&
            app?.bundleURL?.standardizedFileURL.path=="/System/Applications/Calculator.app"
    }

    func run(_ settings:SettingsStore,inkOnly:Bool=false) async throws -> String {
        let cues:[Cue]=inkOnly ? [.listen,.sketch]:Cue.allCases
        guard inkOnly || LocalChess.installed,LocalSpeechEngine.installed else {return "Missing local engine."}
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {throw VoiceFlowIssue.input}
        let key="cloudy.check."+UUID().uuidString
        guard let defaults=UserDefaults(suiteName:key) else {throw VoiceFlowIssue.input}
        defer {defaults.removePersistentDomain(forName:key)}
        let store=SettingsStore(defaults:defaults)
        let wake=settings.enabled("addressVoice")
        _=store.set("effectSound","0")
        _=store.set("spokenStatus","0")
        _=store.set("addressVoice",wake ? "1":"0")
        let profiles=AgentProfiles(owner:store.profile,defaults:defaults,credentials:AgentVault(),includesLocalModel:true)
        guard profiles.choose(.onDevice,localOnly:true) else {return "Local profile unavailable."}
        let hub=AgentHub(store:store,profiles:profiles)
        let composer=ComposerSession(respond:{_,_,_ in throw AgentFailure.invalid})
        composer.hub=hub
        composer.display=NSScreen.main
        composer.canRecord={true}
        composer.capture={_ in throw AgentFailure.invalid}
        let panel=AcousticMeter()
        trace.beginLocalCheck(requireName:wake)
        trace.event("acoustic_game")
        defer {
            current=nil
            speaker.stopSpeaking(at:.immediate)
            trace.event("acoustic_verified_total",verified)
            composer.stop()
            hub.shutdown()
            trace.end(check:true)
            panel.close()
        }
        let decoder=VoiceCaption(locale:LiveSpeechLocale.preferred(),engine:.parakeet)
        decoder.prepare()
        defer {decoder.stop()}
        let uid=UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
        let recorder=try await VoiceRecorder.open(live:true,preferred:uid,allowDirect:VoiceDiagnostics.directInput(settings))
        defer {_=recorder.finish(keep:false)}
        guard let sample=recorder.liveSample else {throw VoiceFlowIssue.input}
        _=sample.beginListening()
        panel.device(recorder.inputTitle)
        panel.show("Waiting for local speech…")
        let live=composer.checkLiveTasks(sample,store:store,decoder:decoder) { [weak self] in self?.accept($0) == true }
        defer {live.stop()}
        live.checkingInput=true
        live.onReady={ [weak self] in self?.ready=true }
        let normalMeter=live.meter
        live.meter={ [weak panel] rms in normalMeter(rms);panel?.read(rms) }
        func tick() async throws {
            try await Task.sleep(for:.milliseconds(40))
            if panel.stopped || ended {throw CancellationError()}
            if !composer.autoAsk {throw VoiceFlowIssue.input}
        }
        let start=ContinuousClock.now.advanced(by:.seconds(20))
        while !ready {
            guard ContinuousClock.now<start else {return "Speech recognizer failed to start."}
            try await tick()
        }
        for (number,cue) in cues.enumerated() {
            if !inkOnly && cue != .play && cue != .sketch && game?.active != true {break}
            if cue == .sketch && game?.active == true {break}
            let index=cue.rawValue+1
            var quiet=0
            let deadline=ContinuousClock.now.advanced(by:.seconds(12))
            repeat {
                try await tick()
                quiet=live.activity.idle ? quiet+1 : 0
                if ContinuousClock.now>deadline {return "Room still active after \(verified) verified commands."}
            } while quiet<9
            await live.waitForCaptions()
            try await tick()
            if cue == .interrupt && Self.calculatorFront {return "Calculator was already in front."}
            let moves=game?.verifiedMoves ?? 0
            // A moving board proves nothing about resume if pause was missed.
            let canVerify = cue != .resume || game?.paused == true
            let prompt=AVSpeechUtterance(string:(wake ? "Cloudy, ":"")+cue.phrase)
            prompt.voice=AVSpeechSynthesisVoice(language:index.isMultiple(of:2) ? "en-IN":"en-US")
            prompt.rate=0.48
            panel.show("\(number+1) / \(cues.count)    "+cue.phrase)
            trace.event("acoustic_play",index)
            heard=false
            current=cue
            speaker.speak(prompt)
            let speechLimit=ContinuousClock.now.advanced(by:.seconds(6))
            while (!heard || speaker.isSpeaking) && ContinuousClock.now<speechLimit {try await tick()}
            current=nil
            guard !speaker.isSpeaking else {return "Playback timed out."}
            if !heard {trace.event("acoustic_missed",index);continue}
            guard canVerify else {trace.event("acoustic_unverified",index);continue}
            let until=ContinuousClock.now.advanced(by:.seconds(cue == .play || cue == .resume ? 16:3))
            var ok=false
            repeat {
                try await tick()
                ok=verifiedEffect(cue,hub:hub,before:moves,session:composer)
                if ok {break}
            } while ContinuousClock.now<until && (game?.active != false)
            if ok {verified+=1}
            trace.event(ok ? "acoustic_verified":"acoustic_failed",index)
            trace.event("acoustic_moves",game?.verifiedMoves ?? 0)
            if cue == .interrupt {
                trace.event("acoustic_calc_front",Self.calculatorFront ? 1:0)
                trace.event("acoustic_job_unpaused",game?.paused == false ? 1:0)
            }
            if cue == .listen || cue == .sketch {
                for _ in 0..<38 {try await tick()}
            }
            if cue == .pause && ok {
                let checkpoint=game?.verifiedMoves
                for _ in 0..<20 {try await tick()}
                if game?.paused != true || game?.verifiedMoves != checkpoint {
                    verified-=1
                    trace.event("acoustic_pause_drift")
                }
            }
        }
        panel.show("\(verified) of \(cues.count) actions verified")
        try await Task.sleep(for:.seconds(1))
        return "\(verified) of \(cues.count) actions verified · \(game?.verifiedMoves ?? 0) chess moves · \(game?.calls ?? 0) planner calls."
    }
}
#endif
