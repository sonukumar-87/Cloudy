import AppKit
import AssistantCore
import AssistantControl
import AssistantCapture
import AssistantScreenText
import AssistantPermissions
import AVFoundation
import Observation

@MainActor @Observable final class ComposerSession {
    enum Mode { case draft, waiting, recording, transcribing, answering, preview, acting, capturing }
    var mode = Mode.draft {
        didSet {
            if mode == .acting,voiceTask {failedTypedDraft?.submitted=draft}
            if mode != oldValue, mode == .waiting || mode == .recording || (oldValue == .answering && mode == .draft) {
                dockReaction()
            }
        }
    }
    var dockReaction: () -> Void = {}
    let pointer = CursorStatus()
    @ObservationIgnored private let displayInk = DisplayInk()
    @ObservationIgnored var display:NSScreen?
    @ObservationIgnored private let agentInk = AgentInk()
    @ObservationIgnored private let agentCursor = AgentCursor()
    var annotationSummary:String { agentInk.renderSummary }
    @ObservationIgnored private var activeLoop:AgentLoop?
    @ObservationIgnored var injectedWorld:(any AgentWorld)?
    var yieldFocus:() -> Void = {}
    private(set) var agentActive = false
    private(set) var onScreen = false
    private(set) var pageIndex = 0
    private(set) var pages:[String] = []
    private(set) var drawing = false
    private var pausedDrawing:UUID?
    // Rendering is the only effect of a drawing. Hold the current result
    // until Resume instead of billing for a second generation.
    private func waitForDrawing(_ id:UUID) async throws {
        while generation==id,pausedDrawing==id {
            try await Task.sleep(for:.milliseconds(50))
        }
        try Task.checkCancellation()
        guard generation==id else {throw CancellationError()}
    }
    var showingOutput:Bool { onScreen || (display != nil && !actionSummary.isEmpty && !busy) }
    func removeInk() {
        displayInk.hide()
        onScreen = false
        pageIndex = 0
        pages = []
    }
    func turnPage(_ delta:Int) {
        guard let display,pages.indices.contains(pageIndex+delta) else { return }
        pageIndex += delta
        displayInk.pageNumber = pageIndex
        displayInk.pageCount = pages.count
        displayInk.write(pages[pageIndex],on:display)
    }
    func writeOnDisplay(_ value:String,complete:Bool = true) {
        guard let display,!value.isEmpty,canRecord() else { return }
        onScreen = true
        // Limit the stream to one screenful. On completion, retain every
        // character and split by measured lines for the page controls.
        let page = Self.paginate(value,size:display.frame.size,firstOnly:!complete)
        pages = page
        pageIndex = 0
        displayInk.pageNumber = 0
        displayInk.pageCount = page.count
        displayInk.turnPage = { [weak self] delta in self?.turnPage(delta) }
        displayInk.copyAnswer = { [weak self] in
            guard let self,!pages.isEmpty else {return}
            let text = pages.joined()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text,forType:.string)
        }
        displayInk.dismiss = { [weak self] in
            guard let self else {return}
            if busy {
                removeInk()
                relayout()
            } else {clearTray()}
        }
        displayInk.write(page.first ?? "",on:display)
    }
    static func paginate(_ value:String,size:CGSize,firstOnly:Bool=false)->[String] {
        guard !value.isEmpty else { return [] }
        let maxWidth = max(120,min(650,size.width*0.59))
        let maxHeight = max(70,min(size.height*0.55,size.height-180))
        let font = NSFont.systemFont(ofSize:22,weight:.semibold)
        let attributes:[NSAttributedString.Key:Any] = [.font:font]
        let limit = 1450
        let lineHeight = ceil(font.ascender-font.descender+font.leading)
        let lines = Int(min(CGFloat(limit+1),maxHeight/(lineHeight*1.24)))
        let newlines = CharacterSet.newlines as NSCharacterSet

        // Core Text returns UTF-16 offsets. Only advance by whole Characters, even
        // when a single cluster is wider than the available line.
        func page(from start:String.Index,to boundary:String.Index,full:Bool,wrapped:Bool) -> (String,String.Index) {
            let first = value.index(after:start)
            var end = first
            while end < boundary {
                let next = value.index(after:end)
                if next > boundary { break }
                end = next
            }
            // A trailing newline occupies one more line when displayed on its own.
            if full,end > first,value[value.index(before:end)].isNewline {
                end = value.index(before:end)
            }
            while true {
                if end < value.endIndex {
                    let middle = value.index(start,offsetBy:value.distance(from:start,to:end)/2)
                    if let space = value[middle..<end].lastIndex(where:\.isWhitespace) {
                        end = value.index(after:space)
                    }
                }
                let text = String(value[start..<end])
                // Check the actual slice when word wrapping or tab stops can reflow.
                guard end > first,wrapped || text.contains("\t") else { return (text,end) }
                let bounds = (text as NSString).boundingRect(with:.init(width:maxWidth,height:100000),
                    options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:attributes)
                guard bounds.height*1.24 > maxHeight else { return (text,end) }
                let count = text.count
                let shorter = Int(CGFloat(count)*maxHeight/(bounds.height*1.24))
                end = value.index(start,offsetBy:max(1,min(count-1,shorter)))
            }
        }

        var result:[String] = []
        var start = value.startIndex
        while start < value.endIndex {
            // Shape a bounded window once, with identical lookahead for preview and completion.
            let chunk = value[start...].prefix(limit)
            let text = NSAttributedString(string:String(chunk),attributes:attributes)
            let units = text.string as NSString
            let setter = CTTypesetterCreateWithAttributedString(text)
            var offset = 0
            while offset < units.length {
                var stop = offset, used = 0, wrapped = false
                while used < lines,stop < units.length {
                    let length = CTTypesetterSuggestLineBreak(setter,stop,maxWidth)
                    guard length > 0 else { break }
                    stop += length
                    used += 1
                    if !newlines.characterIsMember(units.character(at:stop-1)) { wrapped = true }
                }
                // Refill a short remainder instead of breaking a page at the window edge.
                if offset > 0,stop == units.length,chunk.endIndex < value.endIndex { break }
                let boundary = value.utf16.index(start,offsetBy:stop-offset)
                let (part,end) = page(from:start,to:boundary,full:used == lines,wrapped:wrapped)
                result.append(part)
                if firstOnly { return result }
                offset += part.utf16.count
                start = end
            }
        }
        return result
    }
    var cue: (CursorCue?) -> Void = { _ in }
    var draft = "" {
        didSet { if draft.isEmpty { textHeight = 18 } }
    }
    var notice = ""
    var answer = ""
    @ObservationIgnored var capture: @MainActor (NSScreen?) async throws -> Data = { try await ScreenAttachment.jpeg(on:$0) }
    @ObservationIgnored var screenID: @MainActor (NSScreen?) -> CGDirectDisplayID? = { screen in
        guard let screen, NSScreen.screens.contains(screen) else { return nil }
        return (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
    @ObservationIgnored var readScreen: @Sendable (Data) async throws -> VisibleText = { try await VisibleText.scan($0) }
    private(set) var autoAsk = false
    var checkingMicrophone = false
    @ObservationIgnored var cancelMicrophoneCheck:(()->Void)?
    private(set) var actionSummary = ""
    // A one-turn reference to the app we opened. No titles, account labels,
    // screenshots or history are retained as conversation context.
    @ObservationIgnored private var lastChrome:(pid:pid_t, expires:ContinuousClock.Instant)?
    var recentChrome:pid_t? {
        guard let lastChrome,lastChrome.expires > .now else { return nil }
        return lastChrome.pid
    }
    private var voiceStartTime: UInt64?
    private(set) var voiceTask = false
    var typedProgress:Bool { !voiceTask && (mode == .waiting || mode == .acting || mode == .answering) && !expanded }
    var canAsk: Bool { draft.isEmpty }
    var timing = ""
    var meter = 0.0
    private(set) var inputTitle = "Default microphone"
    var settings: () -> Void = {}
    var agents: () -> Void = {}
    var hub:AgentHub? {
        didSet {
            // A capture-only child borrows the hub without owning its cancellations.
            guard returnToTask == nil else {return}
            oldValue?.onWindowStop=nil
            oldValue?.onPinnedFinish=nil
            oldValue?.onPinLost=nil
            hub?.onPinLost={ [weak self] in
                guard let self else {return}
                upcoming.removeAll { $0.windowPin != nil }
                // Edit can only fill the draft. Ask and live input still belong to the pin.
                let request=mode == .transcribing && draftTranscription != generation
                if preparingVoice || autoAsk || followUpMic != nil || mode == .recording || request {
                    stop()
                } else {clearPhrase()}
            }
            hub?.onWindowStop={ [weak self] id in self?.cancelWindowWork(id) }
            hub?.onPinnedFinish={ [weak self,weak hub] job in
                // Wait until finish has released its surface and the caller has
                // handled any simultaneous stop, withdrawal or pin change.
                Task { @MainActor [weak self,weak hub] in
                    guard let self,let hub,self.hub===hub else {return}
                    guard hub.owner==hub.store.profile,hub.pinned==job.target,
                          hub.tasks.contains(where:{$0===job}) else {
                        self.cancelWindowWork(job.id)
                        return
                    }
                    self.onTaskEnd(job.complete,job.steps,job.calls)
                    self.showWindowResult(job,store:hub.store)
                    if !self.upcoming.isEmpty {self.drainSpokenQueue(hub.store)}
                }
            }
        }
    }
    // Hosted settings and explicit audio clips require a loaded, opted-in profile.
    var allowsHostedRequests:Bool {hub?.profiles.localOnly == false && hub?.profiles.selected != .codex}
    private var permitsOpenAI:Bool {
        allowsHostedRequests && hub?.profiles.selectedID == nil
    }
    var selectedAgent:String {hub?.selectedName ?? "OpenAI"}
    var targetHint:String {
        if let choice=hub?.pinned {return "In "+choice.name}
        return "Talk or type"
    }
    // A held follow-up can outlive the task that opened it.
    var mayChangeVoiceInput:Bool {
        !checkingMicrophone && !busy && !preparingVoice && followUpMic == nil && !autoAsk
    }
    var mayChangeDestination:Bool {
        mayChangeVoiceInput && !agentActive && pausedRequest==nil &&
        handoff==nil && upcoming.isEmpty && hub?.pinnedTask==nil
    }
    func resetDestination() {
        guideHistory.removeAll()
        guideOwner=nil
        if hub?.profiles.selected == .codex {CodexPlanner.prewarm()} else {CodexPlanner.discardIdle()}
        contextProfile=nil
        recentResults.removeAll()
        pendingQuestion=false
        unresolvedGoal=nil
        lastSpokenRequest=nil
        lastVoiceInput=nil
        agentCursor.hide()
        speedTarget = nil
        clearSpeakerContext()
        dropLink()
        savedProgress=nil
        clearTray()
        if let hub {contextProfile=hub.route.context}
    }
    var permissions: () -> Void = {}
    var showVoiceCheck: () -> Void = {}
    var fixPermission: (Capability) -> Void = {_ in}
    var microphoneAccess: () -> Void = {}
    let access = PermissionCoordinator()
    private(set) var preparingVoice = false
    var welcome: () -> Void = {}
    var hide: () -> Void = {}
    var canRecord: () -> Bool = { false }
    var relayout: () -> Void = {}
    var focusID = 0
    var currentMotion = "Balanced"
    var quickDrafts=QuickDrafts()
    private let personalActivity = RecentWork()
    var activity:RecentWork {hub?.activity ?? personalActivity}
    private var generation = UUID() {
        didSet {
            if oldValue != generation {
                windowLookup=nil
                activity.finish(oldValue,.stopped)
            }
        }
    }
    @ObservationIgnored private var work: Task<Void,Never>?
    typealias Delta = @MainActor @Sendable (String,Int) -> Void
    typealias Responder = @MainActor (UUID, TextTrial, @escaping Delta) async throws -> String?
    typealias Runner = @MainActor (LocalRequest) async throws -> MacActions.Result
    private let run:Runner?
    @ObservationIgnored var runInstant:((InstantCommand) async throws -> MacActions.Result)?
    // Controls follow the newest live job. A continuation belongs only
    // to the last request in this conversation, even after it completes.
    private struct WindowTurn {
        let id:UUID,context:UUID,mode:String
        var goal:String
    }
    private enum LastRequest {
        case window(WindowTurn)
        // A failed correction may leave a live task to amend. It grants
        // no permission to repeat that task or to fall back to the desktop.
        case unavailable(WindowTurn?)
        case foreground(ForegroundTurn)
    }
    private struct ForegroundTurn {
        enum Action {case instant(InstantCommand), desktop, drawing(InkScene)}
        let goal:String,action:Action,target:Recipient,context:UUID,finished:ContinuousClock.Instant
    }
    private var lastRequest:LastRequest?
    private var windowTurn:WindowTurn? {
        switch lastRequest {
        case .window(let turn):turn
        case .unavailable(let turn):turn
        default:nil
        }
    }
    private enum Recipient:Equatable {
        case window(FocusLease)
        case runner(pid_t?)
        var lease:FocusLease? {
            if case .window(let value)=self {return value}
            return nil
        }
        func sameWindow(as other:Self)->Bool {
            if case .window(let before)=self,case .window(let after)=other {return before.sameWindow(as:after)}
            return self==other
        }
    }
    // An injected runner owns its own surface. Never inspect the real
    // desktop for that runner. Live repeats need the same focused window.
    private func recipient()->Recipient? {
        if let surface=injectedWorld as? any FocusedAgentWorld {return .window(surface.focusedControl)}
        let pid=hub?.foregroundPID()
        if runInstant != nil || injectedWorld != nil {
            guard hub==nil || (pid ?? 0)>0 else {return nil}
            return .runner(pid)
        }
        guard let pid,pid>0,let lease=try? WindowReader.lease(pid:pid),
              lease.window != 0,lease.bounds != nil else {return nil}
        return .window(lease)
    }
    private func matches(_ turn:ForegroundTurn,store:SettingsStore)->Bool {
        store.value("workMode")=="Foreground" && hub?.pinned==nil &&
        (hub==nil || hub?.owner==store.profile) && turn.context==(hub?.route.context ?? store.profile) &&
        turn.finished.duration(to:conversationNow()) < Self.followUpPeriod && recipient()==turn.target
    }
    private func rememberForeground(_ goal:String,_ action:ForegroundTurn.Action,from target:Recipient?,store:SettingsStore) {
        // A new tab may move focus within its window. Save the resulting
        // focus and require an exact match before delivering a repeat.
        guard let target,let current=recipient(),target.sameWindow(as:current) else {return}
        lastRequest = .foreground(ForegroundTurn(goal:goal,action:action,target:current,
            context:hub?.route.context ?? store.profile,finished:conversationNow()))
    }
    private func owner(of turn:WindowTurn,in hub:AgentHub)->WindowAgent? {
        guard self.hub===hub,hub.pinned==nil,hub.store.profile==hub.owner,
              hub.store.value("workMode")==turn.mode,hub.route.context==turn.context,
              let job=hub.latestAutomatic,job.id==turn.id,job.profileID==hub.profiles.selectedID,
              hub.tasks.contains(where:{$0===job}),hub.permits(job.target),
              job.active || job.finishedAt.map({$0.duration(to:conversationNow()) < Self.followUpPeriod}) == true else {return nil}
        return job
    }
    private var recentResults:[String] = []
    // An explicit clarification is conversational state, even if the
    // rendered reply has no question mark or its overlay was dismissed.
    private var pendingQuestion=false
    private var unresolvedGoal:String?
    private func refreshContext(_ profile:UUID) {
        if let contextProfile,contextProfile != profile {
            recentResults.removeAll()
            pendingQuestion=false
            unresolvedGoal=nil
            lastSpokenRequest = nil
            lastVoiceInput = nil
            lastRequest=nil
        }
        contextProfile = profile
    }
    private func remember(_ request:String,_ result:String) {
        recentResults.append(AgentContext.excerpt(LogRedactor.clean(request),bytes:1500)+" → "+AgentContext.excerpt(LogRedactor.clean(result),bytes:480))
        recentResults = Array(recentResults.suffix(5))
    }
    private let respond:Responder
    @ObservationIgnored private var connection:AgentConnection?
    @ObservationIgnored private var connectedProfile:UUID?
    @ObservationIgnored var onCommand:(String)->Void = {_ in}
    @ObservationIgnored var onStep:(Int,Int,Int)->Void = {_,_,_ in}
    @ObservationIgnored var onTaskStart:()->Void = {}
    @ObservationIgnored var onTaskEnd:(Bool,Int,Int)->Void = {_,_,_ in}
    private func link(_ profile:UUID)->AgentConnection {
        if let connection,connectedProfile == profile {return connection}
        if let old = connection { Task {await old.close()} }
        let new = AgentConnection(profile:profile)
        connection = new
        connectedProfile = profile
        return new
    }
    private func dropLink() {
        if let old = connection {Task {await old.close()}}
        connection = nil;connectedProfile = nil
    }
    // Only an injected world uses this responder. Fixtures must never
    // silently acquire a real transport when their responder is omitted.
    init(run: Runner? = nil, respond: @escaping Responder = { _,_,_ in
        throw WindowPlanError.missing
    }) {
        self.run = run
        self.respond = respond
    }
    func waitForTask() async {
        while let current = handoff ?? work {
            await current.value
            if handoff == nil && work == current { break }
        }
    }
    private var recording:VoiceRecorder?
    private(set) var echoEnabled = false
    private(set) var switchingInput = false
    @ObservationIgnored private var inputChange:Task<Void,Never>?
    @ObservationIgnored private var liveInput:(session:VoiceSession,store:SettingsStore,profile:UUID)?
    private var handsFree:VoiceSession? {liveInput?.session}

    struct InputRecovery {
        private var lastAttempt:ContinuousClock.Instant?
        mutating func retry(at now:ContinuousClock.Instant = .now)->Bool {
            if let lastAttempt,lastAttempt.duration(to:now) < .seconds(15) {return false}
            lastAttempt=now
            return true
        }
    }
    func retryInput() {
        guard sessionStatus == "No mic signal",let uid=recording?.selectedDevice else {return}
        switchInput(uid,reconnect:true)
    }
    func switchInput(_ uid:String,reconnect:Bool=false) {
        guard let input = handsFree,autoAsk,!switchingInput else {return}
        // A held utterance and a partial address belong to one input only.
        guard heldKey==nil,heldRelease==nil else {stop();return}
        switchingInput = true
        clearVoiceMiss()
        if unfinished != nil {reportVoiceMiss("Didn’t catch that")}
        input.suspendInput()
        _ = recording?.finish(keep:false)
        recording = nil
        inputTitle = "Switching microphone…"
        sessionStatus = "Switching microphone"
        if reconnect {MicTrace.shared.event("input_retry")} else {MicTrace.shared.event("input_change")}
        inputChange = Task { [weak self,weak input] in
            guard let self,let input,!Task.isCancelled,handsFree === input else {return}
            defer {if handsFree === input {switchingInput = false}}
            do {
                let next = try await VoiceRecorder.open(live:true,preferred:uid,reconnecting:reconnect,
                    allowDirect:recordingAllowsDirectInput)
                guard !Task.isCancelled,handsFree === input,autoAsk else {
                    _ = next.finish(keep:false)
                    return
                }
                openingMic=next
                defer {if openingMic===next {openingMic=nil}}
                guard let sample=next.liveSample,await sample.waitForFrames() else {
                    _ = next.finish(keep:false)
                    throw VoiceFlowIssue.input
                }
                guard !Task.isCancelled,handsFree === input,autoAsk,canRecord(),
                      AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
                    _ = next.finish(keep:false)
                    throw VoiceFlowIssue.input
                }
                recording = next
                inputTitle = next.inputTitle
                echoEnabled = next.echoEnabled
                MicTrace.shared.event("input_setup_discard_ms",sample.beginListening())
                input.replaceInput(sample)
            } catch {
                guard !Task.isCancelled,handsFree === input else {return}
                MicTrace.shared.event("input_change_failed",(error as NSError).code)
                inputRecoveryFailed(input,permission:Self.missingInputPermission(access))
            }
        }
    }
    private static func missingInputPermission(_ access:PermissionCoordinator)->Capability? {
        Capability.allCases.first {access.inspect($0) != .authorized}
    }
    // A lost device or decoder owns unverified speech. The task owns
    // accepted turns, which still drain through their original completion.
    func inputRecoveryFailed(_ input:VoiceSession,permission:Capability?,
                             reason:String="Microphone unavailable. Choose an input in Settings.") {
        guard let liveInput,liveInput.session === input else {return}
        if heldRelease==generation,permission==nil,liveInput.store.profile==liveInput.profile,canRecord() {
            failHeldRelease(reason,store:liveInput.store)
            return
        }
        guard permission==nil,canRecord(),liveInput.store.profile==liveInput.profile,
              autoAsk,heldKey==nil,heldRelease==nil else {
            voiceFailure(permission.map { "Allow "+$0.title+" to start voice." } ?? reason,permission:permission)
            return
        }
        endListening(reason:reason,deviceFailed:true)
    }

    // A mic toggle controls capture, not the foreground job, its paused
    // checkpoint, or accepted follow-ups. Explicit Stop still owns all three.
    private func endListening(reason:String,deviceFailed:Bool) {
        inputChange=nil
        switchingInput=false
        clearPhrase()
        discardCapture(deviceFailed:deviceFailed)
        meter=0
        echoEnabled=false
        inputTitle="Default microphone"
        sessionStatus="Microphone off"
        if mode == .recording {mode = .draft;cue(nil)}
        if pausedRequest != nil {
            if pauseLabel=="Listening" {pauseLabel="Control paused"}
            notice="Microphone off. Use Resume or Cancel."
        } else if busy {
            signalControl("Microphone off",for:.seconds(3))
        } else {
            signalControl(nil)
            notice=reason
        }
        // Keep the editor clear for the original queue, including deferred
        // work. Use the same restoration point as a parked typed request.
        if let parkedDraft,!parkedDraft.isEmpty,failedTypedDraft==nil {
            failedTypedDraft=(parkedDraft,nil)
        }
        parkedDraft=nil
        restoreTypedDraft()
        relayout()
    }
    private func clearSpeakerContext() {
        brokenClause=nil
        clearPhrase()
        pendingQuestion=false
        unresolvedGoal=nil
        lastVoiceTime=nil
        lastVoiceInput=nil
        lastSpokenRequest=nil
        lastRequest=nil
        recentResults.removeAll()
        lastChrome=nil
        nextToClarify=nil
        redirectOrigin=nil
        currentVoiceTurn=nil
        speechHoldOwner=nil
        speaking=false
        signalControl(nil)
        stopVoiceReply()
    }
    @ObservationIgnored private var parkedDraft:String?
    @ObservationIgnored private var failedTypedDraft:(text:String,submitted:String?)?
    // Capturing or cancelling a turn must not start the speech service. Keep
    // the actual playback instance so a stop also revokes a queued utterance.
    @ObservationIgnored private var playbackSpeaker:AVSpeechSynthesizer?
    @ObservationIgnored var playSystemReply: ((String) -> Void)?
    private var speaker:AVSpeechSynthesizer {
        if let playbackSpeaker {return playbackSpeaker}
        let speaker=AVSpeechSynthesizer()
        playbackSpeaker=speaker
        return speaker
    }
    @ObservationIgnored private var replyPreparation = LocalReplyPreparation()
    private(set) var liveText = ""
    private struct SpokenTurn {
        var text:String
        let number:Int
        var interruption:String?
        var isDeferred = false
        var afterWindow:UUID?
        // An automatic task may have been pinned after it started.
        var windowPin:WindowWorkspace.Choice?
    }
    private var upcoming:[SpokenTurn] = []
    var queuedSpeech:[String] { upcoming.map(\.text) }
    private var currentVoiceTurn:Int?
    private var nextToClarify:Int?
    private var redirectOrigin:(turn:Int, words:Set<String>, time:ContinuousClock.Instant)?
    private var preparingCheckpoint:AgentLoop.Checkpoint?
    private struct WindowLookup {
        let id:UUID
        let game:String?
        var stops=Set<String>()
        var pace:TaskPace?
        var paused=false
    }
    @ObservationIgnored private var windowLookup:WindowLookup?
    private var findingWindow:UUID? {windowLookup?.id}
    @ObservationIgnored private var nativeAction:UUID?
    @ObservationIgnored private var openingApp:UUID?
    @ObservationIgnored private var escapeDelay:Task<Void,Never>?
    private var speechHoldOwner:UUID?
    @ObservationIgnored private weak var heldWindow:WindowAgent?
    private(set) var controlHint:String?
    private(set) var activityStage:ActivityStage?
    @ObservationIgnored private var hintTimer:Task<Void,Never>?
    var clearLater:(()->Void)? {
        guard !upcoming.isEmpty else {return nil}
        return { [weak self] in
            guard let self else {return}
            upcoming.removeAll { $0.interruption == nil }
            restoreTypedDraft()
            nextToClarify = nil
            signalControl("Cleared")
        }
    }
    /// One short hint can be shown over the existing activity pill. A
    /// rejected turn must not cancel an action or flood a busy desktop.
    @ObservationIgnored private var lastMissHint:ContinuousClock.Instant?
    private enum HintKind {case control, status, miss, retryHold}
    @ObservationIgnored private var hintKind=HintKind.control
    @ObservationIgnored private var deferredMiss:String?
    private func clearVoiceMiss() {
        lastMissHint=nil
        deferredMiss=nil
        if hintKind == .miss {signalControl(nil)}
    }
    private func showVoiceMiss(_ hint:String,for duration:Duration = .milliseconds(1950)) {
        lastMissHint=conversationNow()
        signalControl(hint,for:duration,kind:.miss)
    }
    private func reportVoiceMiss(_ hint:String, invalidatesPhrase:Bool = true) {
        if heldKey == generation {held.reject(hint)}
        // Joining around an inaudible section changes the user's words.
        // Invalidate just this open clause, not the active task, a prior
        // clarification or the rest of the conversation.
        if invalidatesPhrase,let unfinished {
            // A split can happen immediately after an address or a polite
            // request. Those have no action word, but still own what follows.
            let lead=SpokenInstruction(unfinished).body.first
            let intro=lead == nil ? Array(SpeechPhrase.terms(unfinished).prefix(8)) : []
            brokenClause=(lead,intro,conversationNow().advanced(by:.milliseconds(2200)))
            clearPhrase()
            showVoiceMiss("Missed part. Repeat the request.",for:.seconds(4))
            return
        }
        let now=conversationNow()
        if hasOngoingTask,let lastMissHint,lastMissHint.duration(to:now) < .seconds(6) {return}
        // A background start can be followed immediately by Done. Carry
        // one miss through both banners until a retry or a control wins.
        switch hintKind {
        case .status:deferredMiss=hint
        case .control where controlHint != nil:return
        default:showVoiceMiss(hint)
        }
    }
    private func signalControl(_ hint:String?,for duration:Duration = .milliseconds(1100),kind:HintKind = .control) {
        hintTimer?.cancel()
        if hintKind == .retryHold {showHint(nil)}
        if kind != .status {deferredMiss=nil}
        hintKind=kind
        controlHint = hint
        guard hint != nil else {return}
        // The child input's activity caption is reserved for its transcript
        // or "Finishing…". Use the panel's existing transient hint in that case.
        if kind == .retryHold,followUpMic != nil || speaking || preparingVoice {
            showHint(hint)
        }
        hintTimer = Task { [weak self] in
            do {try await Task.sleep(for:duration)} catch {return}
            guard !Task.isCancelled else {return}
            self?.expireControlHint()
        }
    }
    // Only dismiss the address reminder. A status banner or an unrelated
    // voice miss can still be useful after the requirement is switched off.
    func clearNamePrompt() {
        let prompt="Say “Cloudy” before your request"
        if deferredMiss == prompt {deferredMiss=nil}
        if hintKind == .miss,controlHint == prompt {clearVoiceMiss()}
    }
    func expireControlHint() {
        // A settings change can precede the panel's next update.
        if deferredMiss != nil,liveInput?.store.enabled("addressVoice") == false {clearNamePrompt()}
        if let deferredMiss {showVoiceMiss(deferredMiss)}
        else {signalControl(nil)}
    }
    private func redirectWindow(_ request:String,to job:WindowAgent) {
        guard let hub else {return}
        do {
            try hub.redirect(request,to:job)
            signalControl("Updated")
        } catch {
            notice=WindowAgent.reason(error)
            signalControl("Check Agents")
        }
    }
    private var contextProfile:UUID?
    private var lastVoiceInput:String?
    private var handoff:Task<Void,Never>?
    private var unfinished:String?
    private var continuingFailedDraft=false
    private var lastVoiceTime:ContinuousClock.Instant?
    private var lastFragment:ContinuousClock.Instant?
    @ObservationIgnored var conversationNow:()->ContinuousClock.Instant = {.now}
    private static let followUpPeriod:Duration = .seconds(180)
    // A decoder can split the suffix of one turn into another final. After a
    // missing segment, allow the full retry, a new address or explicit stop
    // immediately. Never run an isolated suffix inside that short boundary.
    @ObservationIgnored private var brokenClause:(lead:String?,intro:[String],until:ContinuousClock.Instant)?
    private static let continueHint="Go on…"
    private func expirePhrase(at clock:ContinuousClock.Instant) {
        if let lastFragment,lastFragment.duration(to:clock) > Self.followUpPeriod {clearPhrase()}
    }
    private func clearPhrase() {
        unfinished = nil
        continuingFailedDraft=false
        lastFragment = nil
        liveText = ""
        if controlHint == Self.continueHint {signalControl(nil)}
    }
    private func awaitingVoiceAnswer(at clock:ContinuousClock.Instant)->Bool {
        !agentActive && pausedRequest == nil && (pendingQuestion || answer.last == "?") &&
            (lastVoiceTime.map{$0.duration(to:clock) < Self.followUpPeriod} ?? false)
    }
    /// A decoder restart can repeat a bare verb. Never discard an object,
    /// a dictation prefix or part of a compound request.
    static func repeatsOpening(_ prefix:String, with text:String) -> Bool {
        guard let head=NativeShortcut.words(prefix),head.count==1,let verb=head.first,
              ["open","launch","make"].contains(verb) else {return false}
        if verb=="open", text.lowercased().hasPrefix("open "), BrowserDestination.parse(text) != nil {return true}
        guard let words=NativeShortcut.words(text),words.count>1,words.first==verb else {return false}
        if let request=NativeShortcut.request(text) {
            return request.action == .newTab && (request.app?.browser ?? true)
        }
        let name=words.dropFirst().joined(separator:" ")
        guard verb != "make",name.allSatisfy({$0.isLetter || $0.isNumber || " -+".contains($0)}),
              let app=InstalledApp.resolve(name),
              let id=Bundle(url:app)?.bundleIdentifier else {return false}
        return InstantCommand.allowed(id)
    }

    /// Within the ordinary joining interval a repeated verb is still part of
    /// the addressed turn. Only repair the wording after final acceptance.
    private func startsNewPhrase(_ incoming:SpokenInstruction, at clock:ContinuousClock.Instant,
                                 checkingIntent:Bool=false) -> Bool {
        guard let unfinished, !incoming.body.isEmpty else { return false }
        if incoming.addressed { return true }
        guard let lastFragment else {return false}
        if lastFragment.duration(to:clock) <= .seconds(12) {
            return !checkingIntent && incoming.plan == .ordinary && incoming.direct && !incoming.reported &&
                Self.repeatsOpening(unfinished,with:incoming.raw)
        }
        switch incoming.plan {
        case .ordinary: return incoming.direct && !SpeechPhrase.shortAnswer(incoming.raw)
        case .replace, .later, .pause, .resume, .pace: return true
        case .cancel, .end, .clear, .clarify: return false
        }
    }

    private func directive(_ text:String,store:SettingsStore,background:Bool = false,
                           requestInContext:Bool = false,
                           rejected:(VoiceIntent.Rejection)->Void = {_ in})->VoiceIntent.Directive {
        let clock=conversationNow()
        if let clause=brokenClause,clock < clause.until {
            let next=SpokenInstruction(text)
            let repeats=clause.lead.map{next.body.first == $0} ??
                (!clause.intro.isEmpty && SpeechPhrase.terms(text).starts(with:clause.intro))
            if !next.addressed && !repeats {
                switch next.plan {
                case .cancel,.end,.clear,.pause:break
                default:rejected(.incomplete);return .ignore
                }
            }
        }
        expirePhrase(at:clock)
        let continuing = unfinished != nil && !startsNewPhrase(SpokenInstruction(text), at:clock,checkingIntent:true)
        let fresh=lastFragment.map{$0.duration(to:clock) <= .seconds(12)} ?? false
        let awaitingAnswer=awaitingVoiceAnswer(at:clock)
        let fragment=(continuing && SpeechPhrase.shortAnswer(text)) ||
            (awaitingAnswer && SpeechPhrase.identifiesChoice(text))
        return VoiceIntent.check(text,requireName:store.enabled("addressVoice") && !continuing,
                                 conversational:true,fragment:continuing || awaitingAnswer,
                                 background:background,joining:continuing && fresh || fragment,
                                 requestInContext:requestInContext,answering:awaitingAnswer,
                                 recentPrefix:fresh ? unfinished:nil,rejected:rejected)
    }
    func acceptLocalFinal(_ text:String,turn:Int,store:SettingsStore,accepted:VoiceIntent.Directive? = nil) {
        defer {
            if handsFree?.hasNewerPreview(than:turn) != true {
                activeLoop?.speechEnded()
                heldWindow?.setSpeechHold(false)
                heldWindow=nil
            }
        }
        MicTrace.shared.event("intent_received",turn)
        // Use the decision already made for this exact final. A second
        // context-free pass would lose a recovered request here.
        var intent = accepted ?? directive(text,store:store)
        // A held turn is deliberately addressed, but separate holds still
        // mark real command boundaries. Never append a standalone stop to
        // text left open by the previous hold.
        if case .task = intent,unfinished != nil {
            switch SpokenInstruction(text).plan {
            case .cancel:intent = .cancel
            case .clear:intent = .clear
            case .end:intent = .end
            default:break
            }
        }
        if intent != .ignore {
            brokenClause=nil
            clearVoiceMiss()
        }
        // "Close it." / "I don't want to play anymore." explains the
        // choice to leave the earlier activity. It must not cancel Close.
        if intent != .ignore,hasOngoingTask,let source=redirectOrigin,
           source.turn == nextToClarify,source.time.duration(to:.now) < .seconds(8),
           let verb=SpokenInstruction(text).declinedActivity,source.words.contains(verb) {
            if intent == .cancel {
                MicTrace.shared.event("previous_goal_declined",turn)
                return
            }
            if case .task(let words)=intent,SpokenInstruction(words).plan == .replace {
                if let i=upcoming.firstIndex(where:{$0.number==source.turn}) {
                    upcoming[i].text=SpeechPhrase.join(upcoming[i].text,words)
                } else {amend(words,turn:turn)}
                return
            }
        }
        switch intent {
        case .end:stop()
        case .cancel:cancelSpokenTask(SpokenInstruction(text),store:store)
        case .clear:cancelCurrent(store,clear:true)
        case .ignore:VoiceTimeline.mark(.rejected,turn)
        case .task(let words):ingest(words,turn:turn,store:store)
        }
    }
    private var hasOngoingTask:Bool {agentActive || mode == .acting || pausedRequest != nil || handoff != nil || hub?.controlledTask != nil}

    private static func cancellationNames(_ target:WindowWorkspace.Choice)->Set<String> {
        let app=target.name.components(separatedBy:" · ").first ?? ""
        return Set([SpeechPhrase.terms(app).joined(separator:" ")]+(target.shortcutHost?.names ?? []))
    }

    private func cancelSpokenTask(_ instruction:SpokenInstruction,store:SettingsStore) {
        guard let name=instruction.cancellationApp else {cancelCurrent(store,clear:false);return}
        // Match the whole application name, never a document title or
        // the contents of a job. A pin cannot grant control of a sibling.
        let issue="Name one active app or stop its task in Settings → Agents."
        guard !name.isEmpty,let hub,hub.owner==store.profile else {reportWindowIssue(issue);return}
        let matches=hub.tasks.filter {$0.active && Self.cancellationNames($0.target).contains(name)}
        if let lookup=windowLookup,lookup.id==generation,mode == .acting,hub.pinned==nil,!hub.restrictedMode {
            // Installed games already have an exact destination. Revoke the
            // lookup now, even if the resolver ignores cancellation.
            if let game=lookup.game,SpeechPhrase.terms(game).joined(separator:" ")==name {
                guard matches.isEmpty else {reportWindowIssue(issue);return}
                cancelCurrent(store,clear:false)
                return
            }
            if lookup.game==nil,matches.isEmpty {
                // Only the resolved app can identify an ordinary window.
                // Keep the stop on this lookup until that identity is known.
                windowLookup?.stops.insert(name)
                signalControl("Checking window")
                return
            }
        }
        guard matches.count==1,let job=matches.first,
              !job.external,hub.permits(job.target),
              (hub.pinned==nil ? job.automatic : hub.pinnedTask === job) else {
            MicTrace.shared.event("cancel_app_unresolved",matches.count)
            reportWindowIssue(issue)
            return
        }
        // Its completion callback revokes only work deferred to this job.
        let hint=windowHint("Stopped",for:job)
        job.stop()
        MicTrace.shared.event("cancel_app_confirmed")
        signalControl(hint)
    }

    /// A lifecycle command is never a new desktop request. A manual task in
    /// Settings must be pinned before the main bar can speak for its owner.
    private func resumeSpokenTask(_ store:SettingsStore) {
        if drawing,mode == .acting {
            if pausedDrawing==generation {pausedDrawing=nil;notice="Drawing";signalControl("Resuming")}
            return
        }
        if findingWindow==generation {windowLookup?.paused=false;signalControl("Resuming");return}
        if pausedRequest != nil {resumeControl(store);return}
        if agentActive || handoff != nil {return}
        // Opening an app owns the foreground, but has no pause state.
        // Resume the same window Pause can reach without interrupting the launch.
        let controlled=hub?.controlledTask
        if mode == .acting {
            guard openingApp==generation,let hub,hub.owner==store.profile,
                  let controlled,controlled.paused,hub.permits(controlled.target) else {return}
        }
        if let job=controlled {
            if job.paused {job.setPaused(false);signalControl("Resuming")}
            else {signalControl("Already running")}
            return
        }
        if let hub,!hub.tasks.isEmpty {
            reportWindowIssue("No paused task here. Check Window tasks in Settings → Agents.")
        } else {signalControl("Nothing paused")}
    }

    /// Do not run a deferred command immediately just because the task it
    /// refers to was launched outside this conversation or failed.
    private var unownedWindowForDeferral:Bool {
        guard let hub,!hasOngoingTask,findingWindow != generation else {return false}
        if hub.running>0 {return true}
        if let pin=hub.pinned {
            return hub.tasks.first(where:{$0.target==pin && !$0.external})?.complete == false
        }
        switch lastRequest {
        case .unavailable:return true
        case .window(let prior):return owner(of:prior,in:hub)?.complete != true
        default:return false
        }
    }

    private func ingest(_ words:String,turn:Int,store:SettingsStore) {
        guard canRecord() else {return}
        let incoming = SpokenInstruction(words)
        if unfinished==nil,incoming.microphoneCheck {
            // Verify a real accepted voice turn without taking a picture,
            // replacing a running goal or using a desktop model.
            lastVoiceTime=conversationNow()
            let reply="Yes, I can hear you."
            writeOnDisplay(reply)
            if store.enabled("spokenStatus") {
                // VoiceSession releases the live preview as the final
                // callback returns. Respect a new utterance or profile.
                if autoAsk {
                    let epoch=generation,profile=store.profile
                    Task { @MainActor [weak self] in
                        guard let self,epoch==generation,profile==store.profile,autoAsk,canRecord() else {return}
                        speakVoiceReply(reply,store:store)
                    }
                } else {
                    // The held mic has already been detached for this turn.
                    // A new key-down will interrupt playback as usual.
                    speakVoiceReply(reply,store:store)
                }
            }
            MicTrace.shared.event("mic_acknowledged",turn)
            relayout()
            return
        }
        if startsNewPhrase(incoming, at:conversationNow()) { clearPhrase() }
        // Never swallow an interruption into an unrelated dangling clause.
        // A deliberate scheduling preface may itself span a breath.
        if let unfinished,hasOngoingTask,incoming.holdDuringSpeech {
            let pending = SpokenInstruction(unfinished)
            let continuation = lastFragment.map{$0.duration(to:conversationNow()) <= .seconds(12)} == true &&
                SpeechPhrase.continuesCommand(pending,with:incoming)
            if case .later = pending.plan {} else if !continuation && !(pending.correction && pending.body.isEmpty) &&
                !(pending.plan == .replace && incoming.plan == .clarify) {
                clearPhrase()
            }
        }
        let combined = SpeechPhrase.join(unfinished ?? "",words)
        let instruction = SpokenInstruction(combined)
        let plan = instruction.plan
        // A background job can continue while the user asks for another
        // action. Only explicit corrections or stop commands replace it.
        if !agentActive, pausedRequest==nil, hub?.pinned==nil,
           findingWindow==generation || windowTurn != nil || hub?.controlledTask != nil,
           let separate=instruction.parallelRequest {
            clearPhrase()
            lastVoiceTime=conversationNow()
            receiveSpokenTurn(separate,store:store,turn:turn)
            return
        }
        switch SpeechPhrase.completion(combined,plan:plan) {
        case .ready:break
        case .tooLong:
            reportVoiceMiss("Request too long. Try shorter parts.")
            return
        case .needsMore:
            unfinished = combined
            lastFragment = conversationNow()
            MicTrace.shared.event("phrase_open",turn)
            liveText = combined+" …"
            signalControl(Self.continueHint,for:.seconds(4))
            // Don't take another turn while "close this and open..." is unfinished.
            if agentActive && (plan == .replace || shouldSwitchNow(instruction)) {pauseControl(reason:"Listening",source:.fragment)}
            return
        }
        if unfinished != nil {MicTrace.shared.event("phrase_joined",turn)}
        clearPhrase()
        let recent = lastVoiceTime.map{$0.duration(to:conversationNow()) < .seconds(8)} ?? false
        lastVoiceTime = conversationNow()
        switch plan {
        case .end:stop();return
        case .clear:cancelCurrent(store,clear:true);return
        case .cancel:cancelSpokenTask(instruction,store:store);return
        case .pause:
            if drawing,mode == .acting {
                pausedDrawing=generation
                notice="Drawing paused · say Resume or Cancel"
                signalControl("Paused")
                return
            }
            if findingWindow==generation {windowLookup?.paused=true;signalControl("Paused");return}
            if !agentActive,pausedRequest==nil,let job=hub?.controlledTask {job.setPaused(true);signalControl("Paused");return}
            if agentActive {pauseControl(reason:"Paused",source:.voice)}
            return
        case .resume:
            resumeSpokenTask(store)
            return
        case .pace(let pace):
            guard hasOngoingTask else {signalControl("Listening");return}
            if findingWindow==generation {windowLookup?.pace=pace}
            else if !agentActive,pausedRequest==nil,let job=hub?.controlledTask {job.setPace(pace)}
            else if let loop = activeLoop {loop.setPace(pace)}
            else if pausedRequest != nil {
                var cp = savedProgress ?? AgentLoop.Checkpoint()
                cp.pace = pace
                savedProgress = cp
            } else {
                var cp = preparingCheckpoint ?? AgentLoop.Checkpoint()
                cp.pace = pace
                preparingCheckpoint = cp
            }
            nextToClarify = nil
            signalControl(pace == .faster ? "Faster" : pace == .slower ? "Slower" : "Normal pace")
            MicTrace.shared.event("pace_changed",pace == .faster ? 1 : pace == .slower ? -1 : 0)
            return
        case .later(let task):
            guard !task.isEmpty else {return}
            // A hold begun during the failed request can finish after it.
            if failedTypedDraft != nil,!busy,pausedRequest==nil {return}
            if unownedWindowForDeferral {
                reportWindowIssue("Choose a window with Use with main bar in Settings → Agents, then ask again.")
                return
            }
            if hasOngoingTask {signalControl("Up next")}
            if !agentActive,hub?.pinned==nil,
               SpokenInstruction(task).followsWindow || InstantCommand.parse(task) == .again {
                switch lastRequest {
                case .window,.unavailable:
                    // With no confirmed target, ask immediately rather than
                    // attaching a relative command to an unrelated live job.
                    enqueue(SpokenTurn(text:task,number:turn,afterWindow:windowTurn?.id),store:store)
                    return
                default:break
                }
            }
            enqueue(SpokenTurn(text:task,number:turn,isDeferred:true),store:store)
            return
        case .replace:
            if !agentActive,pausedRequest==nil,let hub,hub.pinned==nil,
               findingWindow==generation || windowTurn != nil || hub.controlledTask != nil,
               instruction.independentlyAddressed {
                guard WindowDispatch(combined,automatic:store.value("workMode")=="Background") != nil ||
                      WindowDispatch.shortcut(combined)?.app != nil else {
                    reportWindowIssue("Name an open app and say “in the background”.")
                    return
                }
                receiveSpokenTurn(combined,store:store,turn:turn)
                return
            }
            if !agentActive,pausedRequest==nil,let hub,hub.pinned==nil,let turnContext=windowTurn,
               instruction.followsWindow || WindowDispatch.correctedTab(combined,previous:turnContext.goal) != nil {
                receiveSpokenTurn(combined,store:store,turn:turn)
                return
            }
            if !agentActive,pausedRequest==nil,let hub,let job=hub.controlledTask,
               hub.pinned != nil || windowTurn.flatMap({owner(of:$0,in:hub)}) === job {
                if hub.pinned==nil {
                    // An automatic game is not a permanent pin. Leave that
                    // agent before resolving "close it and open ..." so the
                    // new request never targets whichever app the user opened.
                    let old=job.request,app=job.target.name.components(separatedBy:" · ").first ?? "unknown"
                    job.stop()
                    replaceTask(with:combined,turn:turn,store:store,previous:(old,app))
                } else {redirectWindow(combined,to:job)}
                return
            }
            if agentActive || pausedRequest != nil || handoff != nil || mode == .acting {
                replaceTask(with:combined,turn:turn,store:store)
                return
            }
        case .clarify:
            // A pause-prefaced constraint addresses live work even when
            // the previous turn just scheduled a different request.
            let currentConstraint = (instruction.body.first=="wait" || instruction.body.starts(with:["hold","on"])) &&
                (agentActive || pausedRequest != nil || findingWindow==generation || hub?.pinnedTask != nil ||
                 (windowTurn != nil && windowTurn?.id==hub?.controlledTask?.id))
            if !currentConstraint,recent,let last = nextToClarify,let index = upcoming.lastIndex(where:{$0.number == last}) {
                upcoming[index].text = SpeechPhrase.join(upcoming[index].text,combined)
                MicTrace.shared.event("queued_continuation",turn)
                return
            }
            if !agentActive,pausedRequest==nil,let job=hub?.pinnedTask {
                redirectWindow(SpeechPhrase.join(job.request,combined),to:job)
                return
            }
            if agentActive || pausedRequest != nil {
                amend(combined,turn:turn)
                return
            }
        case .ordinary:
            if let job=hub?.pinnedTask {
                let revised=instruction.direct ? combined:SpeechPhrase.join(job.request,combined)
                redirectWindow(revised,to:job)
                return
            }
            if shouldSwitchNow(instruction,contextual:handsFree?.requestInContext == true) {
                replaceTask(with:combined,turn:turn,store:store)
                return
            }
        }
        receiveSpokenTurn(combined,store:store,turn:turn)
    }
    /// A paused goal has no way to drain the queue. Give the user the
    /// floor for a fresh request, whatever its first verb. The same rule
    /// applies once the agent has made progress. Rapid requests received
    /// before work starts keep their order. Explicit deferrals, corrections,
    /// fragments and pace controls are resolved separately in ingest.
    private func shouldSwitchNow(_ instruction:SpokenInstruction,contextual:Bool=false) -> Bool {
        guard instruction.plan == .ordinary, !instruction.microphoneCheck, !instruction.body.isEmpty, instruction.direct || contextual,
              pausedRequest != nil ||
              (agentActive && activeLoop?.checkpoint.hasProgress == true) else {return false}
        if let unfinished,case .later = SpokenInstruction(unfinished).plan {return false}
        return true
    }
    private func amend(_ words:String,turn:Int) {
        if let loop = activeLoop {loop.clarify(words)}
        else if pausedRequest != nil {
            var cp = savedProgress ?? AgentLoop.Checkpoint()
            cp.append(words)
            savedProgress = cp
        } else {
            var cp = preparingCheckpoint ?? AgentLoop.Checkpoint()
            cp.append(words)
            preparingCheckpoint = cp
        }
        lastVoiceInput = AgentContext.excerpt(SpeechPhrase.join(lastVoiceInput ?? draft,words),bytes:12288)
        nextToClarify = currentVoiceTurn
        MicTrace.shared.event("task_continuation",turn)
    }
    private func replaceTask(with words:String,turn:Int,store:SettingsStore,previous:(String,String)? = nil) {
        let progress = activeLoop?.checkpoint ?? savedProgress ?? preparingCheckpoint
        let prior = previous?.0 ?? pausedRequest ?? (draft.isEmpty ? lastVoiceInput ?? "" : draft)
        let app = previous?.1 ?? progress?.lastApplication ?? "unknown"
        let note = """
        The user interrupted a different task. It is over. Previous goal (context only) \(String(reflecting:String(prior.prefix(350)))). Its last visible app was \(String(reflecting:app)). Resolve "it" against that context and the fresh screen. Never resume that old goal. If asked to close it, close only the intended window, tab or app once, then do the rest of the new request. Do not close Cloudy or a newly opened destination.
        """
        upcoming.removeAll { $0.interruption != nil }
        upcoming.insert(SpokenTurn(text:words,number:turn,interruption:note),at:0)
        nextToClarify = turn
        redirectOrigin = (turn,Set(SpeechPhrase.terms(String(prior.prefix(350)))),.now)
        MicTrace.shared.event("task_redirect",turn)
        cancelCurrent(store,clear:false,redirecting:true)
        signalControl("Switching")
    }
    private(set) var reviewPill:String?
    func countdown(_ name:String,interval:Duration = .seconds(1)) async throws {
        let id = generation
        defer {if generation == id {reviewPill = nil;relayout()}}
        for remaining in (1...3).reversed() {
            guard generation == id,canRecord() else {throw AgentFailure.cancelled}
            reviewPill = name+" in "+String(remaining)+"s"
            relayout()
            try await Task.sleep(for:interval)
            while speaking || sessionStatus == "Transcribing" {
                try Task.checkCancellation()
                guard id == generation else {throw AgentFailure.cancelled}
                try await Task.sleep(for:.milliseconds(20))
            }
        }
        guard generation == id,canRecord() else {throw AgentFailure.cancelled}
    }
    private(set) var pausedRequest:String?
    private var pausedVoice = false
    private(set) var pauseLabel = "Control paused"
    private var savedProgress:AgentLoop.Checkpoint?
    @ObservationIgnored private var closingWork:Task<Void,Never>?
    private var spentSteps = 0
    private var remaining:Duration?
    @ObservationIgnored var taskDuration:Duration = .seconds(600)
    @ObservationIgnored private var deadline:ContinuousClock.Instant?
    @ObservationIgnored private var timer:Task<Void,Never>?
    private func cancelTimer() {
        reviewPill = nil
        timer?.cancel()
        timer = nil
        deadline = nil
    }
    private func timeTask(_ id:UUID,_ store:SettingsStore) {
        cancelTimer()
        let duration = remaining ?? taskDuration
        remaining = nil
        deadline = .now.advanced(by:duration)
        timer = Task { [weak self] in
            do {try await Task.sleep(for:duration)} catch {return}
            guard let self,generation == id,mode == .acting else {return}
            if agentActive && queuedSpeech.isEmpty {
                MicTrace.shared.event("time_limit")
                pauseControl(reason:"Time limit · progress kept",renew:true,source:.timeout)
            } else {
                remember(draft,"Time limit. "+(activeLoop?.checkpoint.summary ?? ""))
                cancelCurrent(store,clear:false)
                writeOnDisplay("Task timed out. Moving to the next request.")
            }
        }
    }
    enum PauseSource:String {
        case button, settings, voice, fragment, timeout, limit, takeover, model, screen
    }
    func pauseControl(reason:String = "Control paused",renew:Bool = false,source:PauseSource = .button) {
        guard agentActive,pausedRequest == nil else {return}
        savedProgress = activeLoop?.checkpoint ?? preparingCheckpoint
        preparingCheckpoint = nil
        pauseLabel = reason
        if renew {
            remaining = nil
            spentSteps = 0
        } else {
            if let deadline {remaining = max(.zero,ContinuousClock.now.duration(to:deadline))}
            spentSteps += activeLoop?.stepCount ?? 0
        }
        cancelTimer()
        pausedRequest = draft
        pausedVoice = voiceTask
        activity.finish(generation,.paused,steps:activeLoop?.stepCount ?? 0,calls:activeLoop?.callCount ?? 0)
        remember(draft,"Paused during control. Check what already changed before continuing. "+(activeLoop?.progress ?? ""))
        generation = UUID()
        activeLoop?.stop()
        activeLoop = nil
        agentActive = false
        closingWork = work
        work?.cancel()
        work = nil
        dropLink()
        draft = ""
        mode = handsFree == nil ? .draft : .recording
        notice = reason+" · say Resume or Cancel"
        MicTrace.shared.paused(source,completed:savedProgress?.completed ?? 0)
        cue(.error("Paused"))
        relayout()
    }
    func resumeControl(_ store:SettingsStore) {
        guard let request = pausedRequest,canRecord(),!agentActive else {return}
        pausedRequest = nil
        MicTrace.shared.event("task_resumed",savedProgress?.completed ?? 0)
        mode = .draft
        draft = request
        voiceTask = pausedVoice
        startAgent(store,start:DispatchTime.now().uptimeNanoseconds)
    }
    func cancelOne(_ store:SettingsStore) {
        // Only a manual stop draws an audio boundary. A spoken stop can
        // already have a newer, valid request waiting behind its final.
        handsFree?.retirePendingSpeech()
        cancelCurrent(store,clear:false)
    }
    func cancelFromEscape(_ store:SettingsStore) {
        deferQueueForEscape(store)
        cancelOne(store)
    }
    // A global first press may be followed by a completion or a takeover
    // before the second press. Delay only the dequeue, never cancellation.
    func deferQueueForEscape(_ store:SettingsStore) {
        if !upcoming.isEmpty {
            escapeDelay?.cancel()
            escapeDelay=Task { [weak self] in
                do {try await Task.sleep(for:.seconds(1))} catch {return}
                guard let self,!Task.isCancelled else {return}
                escapeDelay=nil
                drainSpokenQueue(store)
            }
        }
    }
    private var sessionStatus = "Listening"
    private(set) var speaking = false
    var permissionNeeded:Capability?
    private var lastSpokenRequest:String?
    var listeningStatus:String {
        sessionStatus
    }
    @ObservationIgnored private var heldKey:UUID?
    /// Every caption in one held shortcut belongs to a single instruction.
    /// A rejected middle or final segment might contain "except" or "don't".
    /// Never run just the surviving prefix as if it were the whole request.
    struct HeldUtterance {
        var target:WindowWorkspace.Choice?
        private(set) var words=""
        private(set) var issue:String?
        mutating func append(_ fragment:String) {
            guard issue == nil else {return}
            let text=fragment.trimmingCharacters(in:.whitespacesAndNewlines)
            if !text.isEmpty {words += (words.isEmpty ? "" : " ") + text}
        }
        mutating func reject(_ reason:String) {
            words=""
            if issue==nil {issue=reason}
        }
    }
    @ObservationIgnored private var held=HeldUtterance()
    // One released turn owns recognition. A second press can already have
    // its own recorder, but cannot deliver words or start a second deadline.
    private var currentMic:ComposerSession?
    private var nextMic:ComposerSession?
    var followUpMic:ComposerSession? {nextMic ?? currentMic}
    @ObservationIgnored private var waitForTurn:AsyncStream<Void>?
    @ObservationIgnored private var allowTurn:AsyncStream<Void>.Continuation?
    @ObservationIgnored private var returnToTask:((String?)->Void)?
    // Follow-up children are single-use. A press declined before its first
    // buffer cannot have lost words from a partially spoken request.
    @ObservationIgnored private var capturedFollowUp = false
    @ObservationIgnored private var followUpWatch:Task<Void,Never>?
    private var releasingHold:Bool {
        heldRelease != nil || releasedWhileOpening
    }
    private var canOverlapHold:Bool {
        returnToTask == nil && nextMic == nil && reviewPill == nil && (currentMic ?? self).releasingHold
    }
    var acceptingHold:Bool {
        if canOverlapHold {return true}
        return !preparingVoice && heldKey == nil && followUpMic == nil &&
            (autoAsk || hasOngoingTask || (!busy && (canAsk || continuingFailedDraft)))
    }
    /// Reuse the actual hold-to-talk flow during a foreground action without
    /// taking ownership of its work handle, generation, draft or checkpoint.
    /// The capture has no dispatch authority. It returns one utterance to the
    /// controller that still owns the conversation, even if the work finished
    /// or a background window became available during the hold.
    private func captureFollowUp(_ store:SettingsStore,waiting:Bool=false) -> UUID? {
        guard returnToTask == nil,reviewPill==nil else {return nil}
        let mic=ComposerSession()
        let profile=store.profile,route=hub?.route.context,pin=hub?.pinned
        mic.canRecord={ [weak self] in
            guard let self else {return false}
            return store.profile==profile && self.hub?.route.context==route && self.hub?.pinned==pin && self.canRecord()
        }
        mic.microphoneAccess=microphoneAccess
        mic.returnToTask = { [weak self,weak mic] words in
            guard let mic else {return}
            if let words {self?.finishFollowUp(mic,words:words,store:store)}
            else {self?.missedFollowUp(mic,store:store)}
        }
        mic.hub=hub
        if waiting {
            let gate=AsyncStream<Void>.makeStream()
            mic.waitForTurn=gate.stream
            mic.allowTurn=gate.continuation
            nextMic=mic
        } else {currentMic=mic}
        stopVoiceReply()
        mic.heldInput=heldInput
        let id=mic.beginHeldSpeech(store)
        watchFollowUp(mic,store:store)
        relayout()
        return id
    }
    private func advanceHold() {
        guard !releasingHold,currentMic==nil,let mic=nextMic else {return}
        currentMic=mic
        nextMic=nil
        mic.allowTurn?.finish()
        mic.allowTurn=nil
    }
    func finishFollowUp(_ mic:ComposerSession,words:String,store:SettingsStore) {
        guard currentMic===mic,mic.canRecord() else {return}
        releaseFollowUp(mic)
        defer {advanceHold()}
        // The editor stays live between holds. Park its latest value (even a
        // deletion) only when a valid final needs the composer for dispatch.
        if !busy,pausedRequest==nil,continuingFailedDraft || (failedTypedDraft != nil && !draft.isEmpty) {
            failedTypedDraft=(draft,nil)
            draft=""
            continuingFailedDraft=false
        }
        finishHeldWords(words,store:store)
        drainSpokenQueue(store)
    }
    private func watchFollowUp(_ mic:ComposerSession,store:SettingsStore) {
        mic.followUpWatch?.cancel()
        mic.followUpWatch=Task { [weak self,weak mic] in
            guard let mic else {return}
            await mic.waitForTask()
            guard !Task.isCancelled,let self,!mic.preparingVoice,
                  mic.mode != .recording && mic.mode != .transcribing else {return}
            missedFollowUp(mic,store:store)
        }
    }
    private func missedFollowUp(_ mic:ComposerSession,store:SettingsStore) {
        guard currentMic===mic || nextMic===mic else {return}
        let declined=nextMic===mic
        if !declined,mic.capturedFollowUp,unfinished != nil {clearPhrase()}
        let message=mic.notice.isEmpty ? "Hold again to speak" : mic.notice
        releaseFollowUp(mic)
        advanceHold()
        if declined {
            signalControl("Hold again to retry",for:.seconds(2),kind:.retryHold)
        } else if followUpMic==nil,!releasingHold {
            signalControl(message,for:.seconds(3))
            if !busy && notice.isEmpty && answer.isEmpty {notice=message}
        }
        relayout()
        drainSpokenQueue(store)
    }
    private func releaseFollowUp(_ mic:ComposerSession) {
        mic.followUpWatch?.cancel()
        mic.followUpWatch=nil
        mic.returnToTask=nil
        if nextMic===mic {nextMic=nil}
        if currentMic===mic {currentMic=nil}
    }
    private func finishHeldWords(_ words:String,store:SettingsStore) {
        // Key-down supplies the address, so these words bypass directive().
        // Keep the same continuation deadline as hands-free speech.
        expirePhrase(at:conversationNow())
        heldTurn+=1
        acceptLocalFinal(words,turn:heldTurn,store:store,accepted:.task(words))
        if unfinished != nil,!autoAsk,!busy {
            notice="Keep going. Hold the shortcut again to finish your request."
        }
        relayout()
    }
    @ObservationIgnored private var heldRelease:UUID?
    @ObservationIgnored private var heldWatchdog:Task<Void,Never>?
    @ObservationIgnored private var openingMic:VoiceRecorder?
    @ObservationIgnored private var openingCaption:VoiceCaption?

    // Hardware startup can outlive cancellation. Retire its decoder now,
    // without waiting for the audio driver to return from open().
    func prepareOpeningCaption(_ caption:VoiceCaption) {
        openingCaption?.stop()
        openingCaption=caption
        caption.prepare()
    }
    func releaseOpeningCaption(_ caption:VoiceCaption?,attached:Bool=false) {
        guard let caption,openingCaption===caption else {return}
        openingCaption=nil
        if !attached {caption.stop()}
    }
    @ObservationIgnored private var releasedWhileOpening=false
    @ObservationIgnored private var heldTurn=0
    // Text-only inputs use the same ownership, cancellation and release
    // queue as the recorder. No injected input can fall through to hardware.
    struct HeldInput {
        var begin:(UUID)->Void
        var freeze:(UUID)->Void
        var finish:@MainActor (UUID) async throws -> HeldUtterance
        var timeout:@MainActor (UUID) async -> Bool = {_ in false}
    }
    @ObservationIgnored var heldInput:HeldInput?
    private func startHeldInput(_ source:HeldInput,store:SettingsStore) -> UUID {
        let id=UUID()
        generation=id
        heldKey=id
        held=HeldUtterance(target:hub?.pinned)
        mode = .recording
        bindLiveVoice(VoiceSession(),store:store)
        capturedFollowUp = returnToTask != nil
        source.begin(id)
        return id
    }

    private func awaitTurn() async {
        guard let gate=waitForTurn else {return}
        var iterator=gate.makeAsyncIterator()
        _=await iterator.next()
        waitForTurn=nil
    }

    @discardableResult func beginHeldSpeech(_ store:SettingsStore) -> UUID? {
        guard canRecord() else {return nil}
        if hintKind == .retryHold {signalControl(nil)}
        let mic=followUpMic ?? self
        if mic.releasingHold || mic.mode == .transcribing {
            // An uploaded clip has its own consent and cannot be spliced
            // into a live session. Never return a previous press's token.
            guard canOverlapHold,!usesHostedVoice(store),!usesLiveAPI(store) else {
                signalControl("Finishing. Hold again.",for:.seconds(2),kind:.retryHold)
                return nil
            }
            return captureFollowUp(store,waiting:true)
        }
        guard acceptingHold else {return nil}
        if autoAsk {
            // A physical hold can silence a reply without taking over the
            // live mic, bypassing intent checks or ending it on key-up.
            if let input=handsFree {
                input.onBarge()
                if handsFree === input {signalControl("Listening")}
            }
            return nil
        }
        if (!busy && continuingFailedDraft) || (hasOngoingTask && (busy || pausedRequest != nil || !canAsk)) {
            return captureFollowUp(store)
        }
        guard !busy,canAsk else {return nil}
        if let heldInput {return startHeldInput(heldInput,store:store)}
        voice(store)
        guard preparingVoice else {return nil}
        heldKey=generation
        held=HeldUtterance(target:hub?.pinned)
        return heldKey
    }
    // The shortcut owns this capture only. A hands-free session, a declined
    // follow-up or a later generation cannot be ended by its release.
    var heldSpeechID:UUID? {
        let mic=followUpMic ?? self
        guard mic.heldKey==mic.generation,mic.heldRelease==nil,!mic.releasedWhileOpening else {return nil}
        return mic.heldKey
    }
    func cancelHeldSpeech(_ id:UUID,store:SettingsStore) {
        guard heldSpeechID==id else {return}
        if let mic=followUpMic {
            releaseFollowUp(mic)
            mic.stop()
        } else {discardOwnHold()}
        relayout()
        drainSpokenQueue(store)
    }
    private func discardOwnHold() {
        generation=UUID()
        work?.cancel()
        work=nil
        discardCapture()
        preparingVoice=false
        meter=0
        mode = .draft
        if let parkedDraft,draft.isEmpty {draft=parkedDraft}
        parkedDraft=nil
        cue(nil)
    }
    func endHeldSpeech(_ store:SettingsStore) {
        if let mic=followUpMic {
            mic.endHeldSpeech(store)
            if followUpMic===mic {watchFollowUp(mic,store:store)}
            return
        }
        endOwnHold(store)
    }
    private func endOwnHold(_ store:SettingsStore) {
        guard let token=heldKey,!releasingHold else {return}
        guard generation==token else {heldKey=nil;held=HeldUtterance();return}
        guard held.target==hub?.pinned else {stop();return}
        if preparingVoice || (openingMic != nil && handsFree == nil) {
            // The recorder can already have a full phrase while intent
            // identification is loading. Freeze that queue at key-up.
            if let openingMic {
                releasedWhileOpening=true
                _=openingMic.finish(keep:false,reuse:true,drainLive:true)
                if !preparingVoice {
                    LocalMedia.shared.cue(starting:false)
                    mode = .transcribing
                }
            } else {
                voiceFailure("The mic was still starting. Hold until it lights up, then speak.")
            }
            return
        }
        if recordingHostedRequest {
            heldKey=nil
            endHostedVoiceHold(store,token:token)
            return
        }
        guard mode == .recording,let input=handsFree else {heldKey=nil;return}
        heldRelease=token
        // Close this exact tap synchronously. The hardware lane queues any
        // new open behind its removal. The decoder still owns its samples.
        if let heldInput {heldInput.freeze(token)}
        else if let recording {
            if recording.liveSample != nil {
                _=recording.finish(keep:false,reuse:true,drainLive:true)
                LocalMedia.shared.cue(starting:false)
            }
            self.recording=nil
        }
        mode = .transcribing
        meter=0
        cue(.thinking)
        relayout()
        let profile=store.profile
        work=Task { [weak self,weak input] in
            guard let self,let input,handsFree === input,generation==token else {return}
            if waitForTurn != nil {await awaitTurn()}
            guard !Task.isCancelled,handsFree === input,generation==token,heldRelease==token else {return}
            heldWatchdog=Task { [weak self,weak input,heldInput] in
                guard let input,!Task.isCancelled else {return}
                let expired:Bool
                if let heldInput {expired=await heldInput.timeout(token)}
                else {expired=await input.heldReleaseTimedOut()}
                guard expired,!Task.isCancelled,let self,generation==token,heldRelease==token,handsFree === input else {return}
                failHeldRelease("Dictation didn’t finish. Hold again to retry.",store:store)
            }
            let result:HeldUtterance
            do {
                if let heldInput {result=try await heldInput.finish(token)}
                else {
                    try await input.drainHeldSpeech {}
                    result=held
                }
            } catch {
                if generation==token,!Task.isCancelled,handsFree === input {
                    failHeldRelease("Couldn’t finish dictation. Hold again to retry.",store:store)
                }
                return
            }
            guard generation==token,!Task.isCancelled,handsFree === input,heldRelease==token else {return}
            heldWatchdog?.cancel()
            heldWatchdog=nil
            held=HeldUtterance();heldKey=nil;heldRelease=nil
            unbindLiveVoice()
            speaking=false;liveText="";parkedDraft=nil
            MicTrace.shared.end()
            guard profile==store.profile,canRecord(),canAsk,result.target==hub?.pinned else {stop();return}
            // A dependent job may have completed while the key was down.
            defer {drainSpokenQueue(store);advanceHold()}
            // Capture is already detached. Stopping the entire conversation
            // here used to erase a pending question on a recoverable miss.
            mode = .draft
            if unfinished != nil,result.issue != nil || result.words.isEmpty {clearPhrase()}
            if let issue=result.issue {
                notice=issue+". Hold again and repeat the request."
                cue(.error("Repeat request"))
                relayout()
                return
            }
            guard !result.words.isEmpty else {
                notice="No speech heard. Hold until the mic lights up, then speak."
                cue(.error("Try again"))
                relayout()
                return
            }
            if let returnToTask {returnToTask(result.words)}
            else {finishHeldWords(result.words,store:store)}
        }
    }
    private func failHeldRelease(_ message:String,store:SettingsStore) {
        // The public key token can already belong to the next press. Retire
        // only this input, including on a timeout with a late decoder result.
        discardOwnHold()
        if unfinished != nil {clearPhrase()}
        notice=message
        if let returnToTask {returnToTask(nil);return}
        relayout()
        drainSpokenQueue(store)
        advanceHold()
    }
    private func cancelFollowUp() {
        for mic in [nextMic,currentMic].compactMap({$0}) {
            releaseFollowUp(mic)
            mic.stop()
        }
    }
    private func discardCapture(deviceFailed:Bool=false) {
        let ownsTrace=waitForTurn==nil
        heldWatchdog?.cancel()
        heldWatchdog=nil
        allowTurn?.finish()
        allowTurn=nil
        waitForTurn=nil
        heldKey=nil;heldRelease=nil;held=HeldUtterance()
        releaseOpeningCaption(openingCaption)
        _=openingMic?.finish(keep:false)
        openingMic=nil;releasedWhileOpening=false
        let active = autoAsk
        unbindLiveVoice()
        speaking = false
        liveText = ""
        activeClip=nil
        if let recording {
            // A failed engine must not enter the reusable input slot.
            _ = recording.finish(keep:false,reuse:active && !deviceFailed)
            self.recording = nil
            if active { LocalMedia.shared.cue(starting:false) }
        }
        if ownsTrace {MicTrace.shared.end()}
    }
    private func cancelStream() {
        cancelFollowUp()
        cancelTimer()
        pausedRequest = nil
        savedProgress = nil
        spentSteps = 0
        remaining = nil
        brokenClause=nil
        clearPhrase()
        lastVoiceTime = nil
        lastRequest=nil
        pendingQuestion=false
        unresolvedGoal=nil
        escapeDelay?.cancel()
        escapeDelay=nil
        handoff?.cancel()
        handoff = nil
        dropLink()
        inputChange?.cancel()
        inputChange = nil
        switchingInput = false
        discardCapture()
        stopVoiceReply()
        upcoming.removeAll()
        redirectOrigin = nil
        nextToClarify = nil
        currentVoiceTurn = nil
        speechHoldOwner = nil
        preparingCheckpoint = nil
        signalControl(nil)
        restoreTypedDraft(ending:true)
        if let parkedDraft { draft = parkedDraft; self.parkedDraft = nil }
    }
    func receiveSpokenTurn(_ raw:String,store:SettingsStore,turn:Int = 0) {
        guard canRecord() else { return }
        let text = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let phrase = text.lowercased().trimmingCharacters(in:.punctuationCharacters.union(.whitespacesAndNewlines))
        if ["stop listening","end voice","hang up"].contains(phrase) { stop(); return }
        if ["stop","cancel","stop everything"].contains(phrase) {
            cancelCurrent(store,clear:phrase == "stop everything")
            return
        }
        let instruction=SpokenInstruction(text)
        switch instruction.plan {
        case .cancel where instruction.cancellationApp != nil:cancelSpokenTask(instruction,store:store)
        case .resume:resumeSpokenTask(store)
        case .later:ingest(text,turn:turn,store:store)
        default:enqueue(SpokenTurn(text:text,number:turn),store:store)
        }
    }
    private func enqueue(_ incoming:SpokenTurn,store:SettingsStore) {
        MicTrace.shared.event(incoming.isDeferred ? "defer_request" : "enqueue",upcoming.count+1)
        var scheduled=incoming
        if incoming.isDeferred && findingWindow==generation {
            scheduled.afterWindow=generation
        } else if incoming.isDeferred && !agentActive && mode != .acting {
            scheduled.afterWindow=hub?.controlledTask?.id
            if scheduled.afterWindow != nil {scheduled.windowPin=hub?.pinned}
        }
        upcoming.append(scheduled)
        nextToClarify = incoming.number
        drainSpokenQueue(store)
    }
    private func cancelWindowWork(_ id:UUID?) {
        if id==nil,findingWindow==generation,let hub {
            // No job exists yet. Cancelling the lookup must not dispatch its backlog.
            upcoming.removeAll()
            cancelFollowUp()
            cancelCurrent(hub.store,clear:false)
        } else {
            upcoming.removeAll { turn in
                guard let owner=turn.afterWindow else {return false}
                return id==nil || owner==id
            }
            restoreTypedDraft()
        }
    }
    // Stop removes submitted speech. A later edit replaces the parked draft
    // and is restored after cancellation or after the remaining queue drains.
    private func discardSubmittedDraft() {
        if let submitted=failedTypedDraft?.submitted,!draft.isEmpty,draft != submitted {
            failedTypedDraft=(draft,nil)
        }
        draft=""
    }
    private func cancelCurrent(_ store:SettingsStore,clear:Bool,redirecting:Bool = false) {
        // Stop current must not invalidate a held key while leaving its input live.
        if heldKey != nil {
            if clear {stopAll()} else {hub?.controlledTask?.stop();stop()}
            return
        }
        var stopHint="Stopped"
        if clear {
            escapeDelay?.cancel()
            escapeDelay=nil
        } else if !redirecting && !agentActive && mode != .acting && pausedRequest==nil {
            if let job=hub?.controlledTask {
                stopHint=windowHint("Stopped",for:job)
                job.stop()
            } else if let hub,hub.pinned==nil,handoff==nil,mode == .draft || mode == .recording,
                      hub.tasks.contains(where:{$0.active && !$0.automatic && !$0.external}) {
                stopHint="Stop in Agents"
            }
        }
        let keepDraft = !busy && pausedRequest==nil && (continuingFailedDraft || failedTypedDraft != nil)
        if clear || keepDraft {cancelFollowUp()}
        clearPhrase()
        // A lookup owns no input. Revoke it without waiting for its resolver.
        let resolving=findingWindow==generation
        if resolving {upcoming.removeAll {$0.afterWindow==generation}}
        let interruptedWork = (!resolving && (agentActive || mode == .acting) ? work : nil) ?? closingWork
        closingWork = nil
        preparingCheckpoint = nil
        if !redirecting {
            if mode == .acting,nativeAction==generation {discardRelativeShortcuts()}
            brokenClause=nil
            pendingQuestion=false
            unresolvedGoal=nil
            lastVoiceTime=nil
            lastSpokenRequest=nil
            lastVoiceInput=nil
            lastRequest=nil
            if clear {recentResults.removeAll();guideHistory.removeAll()}
            redirectOrigin = nil
            upcoming.removeAll { clear || $0.interruption != nil }
            nextToClarify = nil
            signalControl(stopHint)
            MicTrace.shared.event("task_cancelled",clear ? 1 : 0)
        }
        stopVoiceReply()
        cancelTimer()
        pausedRequest = nil
        savedProgress = nil
        remaining = nil
        spentSteps = 0
        #if CLOUDY_MEASURE
        if agentActive {measureCancel()}
        #endif
        generation = UUID()
        if clear {hub?.shutdown()}
        activeLoop?.stop()
        activeLoop = nil
        agentActive = false
        work?.cancel()
        work = nil
        if !keepDraft {discardSubmittedDraft()}
        answer = ""
        mode = .draft
        clearTray()
        if handsFree != nil { mode = .recording; cue(.listening) }
        if let interruptedWork {
            dropLink()
            handoff = Task { [weak self] in
                await interruptedWork.value
                guard let self,!Task.isCancelled else {return}
                self.handoff = nil
                self.drainSpokenQueue(store)
            }
        } else {drainSpokenQueue(store)}
    }
    // Keep the failed text editable once the accepted speech has drained.
    // An edit made during that speech takes precedence over the parked text.
    private func restoreTypedDraft(ending:Bool=false) {
        guard let saved=failedTypedDraft,
              ending || (!busy && pausedRequest==nil && followUpMic==nil && upcoming.isEmpty) else {return}
        failedTypedDraft=nil
        if draft.isEmpty {draft=saved.text}
        continuingFailedDraft = !ending && unfinished != nil
    }
    private func drainSpokenQueue(_ store:SettingsStore) {
        defer {restoreTypedDraft()}
        guard !upcoming.isEmpty else {return}
        // Completion and an exit can both precede the queued callback. Never
        // reinterpret a lost pin or a removed job as a desktop destination.
        upcoming.removeAll { turn in
            guard let id=turn.afterWindow,id != findingWindow else {return false}
            guard let job=hub?.tasks.first(where:{$0.id==id}) else {return true}
            guard hub?.pinned==turn.windowPin else {return true}
            if let pin=turn.windowPin {
                guard pin==job.target else {return true}
            } else if !job.automatic {return true}
            return !job.active && !job.complete && (turn.isDeferred || job.conclusion != .ask)
        }
        guard heldKey==nil,heldRelease==nil,currentMic==nil,
              escapeDelay == nil,handoff == nil,pausedRequest == nil,!upcoming.isEmpty,!agentActive,canRecord(),draft.isEmpty,
              mode == .draft || mode == .recording || mode == .transcribing else { return }
        // "After this" belongs to a specific job. It must not block the next
        // unrelated instruction or wait for a different, newer window.
        let live = Set(hub?.tasks.filter(\.active).map(\.id) ?? [])
        guard let ready=upcoming.firstIndex(where: { turn in
            guard let job=turn.afterWindow else {return true}
            return !live.contains(job)
        }) else {return}
        let next = upcoming.remove(at:ready)
        // During lookup a relative request is deferred against a temporary
        // ID. Once resolved, it still belongs to that exact automatic job.
        if let expected=next.afterWindow,
           !next.isDeferred || InstantCommand.parse(next.text) == .again ||
           (hub?.pinned==nil && SpokenInstruction(next.text).followsWindow) {
            guard let hub,let turn=windowTurn,turn.id==expected,owner(of:turn,in:hub) != nil else {
                reportWindowIssue("The target changed. Name the window again.")
                drainSpokenQueue(store)
                return
            }
        }
        let words = next.text
        let turn = next.number
        currentVoiceTurn = turn
        if redirectOrigin?.turn != turn {redirectOrigin = nil}
        if let context = next.interruption {
            var cp = AgentLoop.Checkpoint()
            cp.interruptedContext = context
            savedProgress = cp
        }
        // A second hold can deliberately repeat the same words. Its prior
        // turn is still the last one dispatched, even after the mic closed.
        if let prior = lastVoiceInput {lastSpokenRequest = prior}
        lastVoiceInput = words
        #if CLOUDY_MEASURE
        measureTurn(turn)
        #endif
        VoiceTimeline.mark(.taskStart,turn)
        onTaskStart()
        mode = .transcribing
        acceptTranscript(words,ask:true,preferences:store,start:DispatchTime.now().uptimeNanoseconds)
    }
    // "After this" schedules a turn. Only relative actions depend on the
    // native handoff and could otherwise act on the old foreground tab.
    private func discardRelativeShortcuts() {
        // The next navigation or new tab verifies its own handoff. If it
        // fails or stays in the background, it drops its own follow-ups.
        let nextHandoff=upcoming.firstIndex { turn in
            guard turn.afterWindow==nil else {return false}
            if let shortcut=NativeShortcut.request(turn.text) {
                return shortcut.action == .newTab && shortcut.app?.browser != false
            }
            return BrowserDestination.parse(turn.text) != nil || BrowserSearch.parse(turn.text) != nil
        } ?? upcoming.endIndex
        upcoming[..<nextHandoff].removeAll { turn in
            guard turn.isDeferred,turn.afterWindow==nil else {return false}
            if let shortcut=NativeShortcut.request(turn.text) {
                return shortcut.app==nil && shortcut.action != .newTab
            }
            // Plain scroll up/down bypass NativeShortcut's page grammar.
            let next=SpokenInstruction(turn.text)
            return next.followsWindow || (next.body.first=="scroll" && !next.independentlyAddressed)
        }
    }

    // Local and planned failures must release the same queue. A transcript
    // is submitted, while typed text stays editable after the queue drains.
    private func releaseFailedDraft(_ original:String) {
        if nativeAction==generation {discardRelativeShortcuts()}
        else if !voiceTask {upcoming.removeAll {$0.isDeferred && $0.afterWindow==nil}}
        if voiceTask {
            if draft==original {draft=""}
            return
        }
        guard followUpMic != nil || !upcoming.isEmpty else {return}
        failedTypedDraft=(draft,nil)
        draft=""
        lastRequest=nil
        unresolvedGoal=nil
    }
    private func resumeConversation(_ store:SettingsStore) {
        restoreTypedDraft()
        // A follow-up may have arrived via the shortcut while the original
        // typed task owned the composer. Its queue is independent of the
        // capture mode used for the original request.
        guard !busy,canAsk,canRecord() else { return }
        if handsFree != nil {lastVoiceTime = conversationNow()}
        if !upcoming.isEmpty {
            drainSpokenQueue(store)
            if busy || !draft.isEmpty {return}
        }
        guard handsFree != nil else { return }
        mode = .recording
        cue(.listening)
        relayout()
    }
    private func voiceFailure(_ reason:String,permission:Capability? = nil) {
        stop()
        permissionNeeded = permission
        notice = reason
        // The startup watcher can already have returned while recording.
        // stop() retired the key token, so key-up cannot release this child.
        if let returnToTask {returnToTask(nil);return}
        relayout()
    }
    #if CLOUDY_MEASURE
    @ObservationIgnored var measureTurn:(Int)->Void = {_ in}
    @ObservationIgnored var measureCancel:()->Void = {}
    @ObservationIgnored var measureGuard:(DesktopCommand,AgentFrame)throws->Void = {_,_ in}
    var measuringSpeech:Bool {playbackSpeaker?.isSpeaking == true}
    func speakSample() {speaker.speak(AVSpeechUtterance(string:"I am ready for your next request. You can interrupt me whenever you want to ask me something."))}
    func measureVoice(_ sample:VoiceSample,store:SettingsStore,expected:@escaping (String)->Bool,allowed:@escaping (String)->Bool) throws -> VoiceSession {
        guard !busy,!preparingVoice,!autoAsk,canRecord(),draft.isEmpty else {throw AgentFailure.inactive}
        for item in [Capability.accessibility,.screen,.monitoring,.posting] where access.inspect(item) != .authorized {
            throw AgentFailure.permissions
        }
        autoAsk = true
        mode = .recording
        voiceTask = true
        sessionStatus = "Listening · generated audio only"
        relayout()
        return openHandsFree(sample,store:store,generated:true,expected:expected,allowed:allowed)
    }
    #endif
    #if DEBUG || CLOUDY_ACOUSTIC_CHECK
    var liveCheckInkVisible:Bool {displayInk.visible}
    /// Real device, real recognizer and normal hands-free dispatch. An isolated
    /// verifier can veto unrelated sounds but never supply a caption.
    func checkLiveTasks(_ sample:VoiceSample,store:SettingsStore,decoder:VoiceCaption,
                        allowed:@escaping (String)->Bool) -> VoiceSession {
        autoAsk=true
        mode = .recording
        voiceTask=true
        sessionStatus="Listening"
        return openHandsFree(sample,store:store,prepared:decoder,allowed:allowed)
    }
    #endif
    func connectVoicePolicy(_ input:VoiceSession,store:SettingsStore) {
        input.needsEmptyResult = { [weak self] in self?.unfinished != nil }
        input.onEmptyResult = { [weak self] in
            self?.activity.voiceMiss(.missed)
            self?.reportVoiceMiss("Didn’t catch that")
        }
        input.onMiss = { [weak self] in
            self?.activity.voiceMiss(.address)
            self?.reportVoiceMiss("Try a direct request")
        }
        input.onNameRequired = { [weak self] in
            self?.activity.voiceMiss(.nameRequired)
            // This is a complete, separate request without its required
            // address. It did not drop any words from the open clause.
            self?.reportVoiceMiss("Say “Cloudy” before your request", invalidatesPhrase:false)
        }
        input.reception = { [weak self,weak input] text,background in
            guard let self else {return .init(accept:false,hold:false)}
            if self.heldKey == self.generation {return .init(accept:true,hold:false)}
            var reason:VoiceIntent.Rejection?
            let contextual=input?.requestInContext == true
            let directive = self.directive(text,store:store,background:background,requestInContext:contextual) {reason=$0}
            let instruction = SpokenInstruction(text)
            let updatingWindow=self.hub?.pinnedTask != nil && instruction.plan == .ordinary && instruction.direct && !instruction.microphoneCheck
            return .init(accept:directive != .ignore,hold:updatingWindow || instruction.holdDuringSpeech || self.shouldSwitchNow(instruction,contextual:contextual),
                         rejection:reason,directive:directive)
        }
        input.onBarge = { [weak self] in self?.stopVoiceReply() }
        input.holdChanged = { [weak self] hold in
            guard let self else {return}
            if hold {
                if !agentActive,pausedRequest==nil,let job=hub?.controlledTask {
                    heldWindow=job
                    job.setSpeechHold(true)
                    MicTrace.shared.event("speech_hold")
                    return
                }
                guard agentActive else {return}
                speechHoldOwner = generation
                activeLoop?.speechStarted()
                MicTrace.shared.event("speech_hold")
            } else {
                heldWindow?.setSpeechHold(false)
                heldWindow=nil
                if speechHoldOwner == generation {activeLoop?.speechEnded()}
                speechHoldOwner = nil
            }
        }
    }
    private(set) var recognitionTitle="On this Mac"
    private(set) var finishOption:UUID?
    func finishRequest(_ id:UUID) {
        guard id==finishOption,autoAsk,!switchingInput,!preparingVoice,
              heldKey==nil,heldRelease==nil,followUpMic==nil,reviewPill==nil,
              let handsFree else {return}
        handsFree.requestFinish(id)
        finishOption=nil
    }
    // An accepted preview can overlap cold startup with the end of speech.
    // Never give a provisional caption, image or action to the planner.
    @ObservationIgnored var prepareVoicePlanner:(AgentProfile)->Void = { profile in
        if profile == .codex {CodexPlanner.prewarm()}
        else {profile.runtime?.prewarm()}
    }
    func bindLiveVoice(_ input:VoiceSession,store:SettingsStore,
                       checkAccess:@escaping @MainActor (PermissionCoordinator)->Capability? = ComposerSession.missingInputPermission) {
        let profile=store.profile
        let context=hub?.route.context ?? profile
        refreshContext(context)
        autoAsk=true
        input.explicitlyAddressed = heldKey == generation
        liveInput=(input,store,profile)
        connectVoicePolicy(input,store:store)
        input.onDecoderFailure = { [weak self,weak input] reason in
            guard let self,let input,handsFree === input else {return}
            MicTrace.shared.event("voice_error")
            guard (hub?.route.context ?? store.profile)==context else {voiceFailure(reason);return}
            inputRecoveryFailed(input,permission:checkAccess(access),reason:reason)
        }
        input.onDisplay = { [weak self,weak input] status,text,hearing in
            guard let self,let input,handsFree === input else { return }
            let option=input.activity.finishOption
            if finishOption != option {finishOption=option}
            if sessionStatus != status { sessionStatus = status }
            let visible = unfinished.map { prior in
                text.isEmpty ? prior+" …" : SpeechPhrase.join(prior,text)
            } ?? text
            if liveText != visible { liveText = visible }
            if speaking != hearing {
                speaking = hearing
                if hearing, !text.isEmpty, store.profile == profile,
                   let hub, hub.owner == profile, let selected=hub.profiles.selected,
                   selected.managedQwen || (selected == .codex && !hub.profiles.localOnly),
                   case .ordinary = SpokenInstruction(text).plan {
                    prepareVoicePlanner(selected)
                }
            }
        }
    }
    func unbindLiveVoice() {
        handsFree?.stop()
        clearVoiceMiss()
        recognitionTitle="On this Mac"
        finishOption=nil
        liveInput=nil
        autoAsk=false
    }
    @discardableResult private func openHandsFree(_ sample:VoiceSample,store:SettingsStore,prepared:VoiceCaption? = nil,buffered:VoicePacketBuffer? = nil,generated:Bool = false,
            initialRecovery:InputRecovery = .init(),
            expected:@escaping (String)->Bool = {_ in true},allowed:@escaping (String)->Bool = {_ in true}) -> VoiceSession {
        let profile = store.profile
        let input = VoiceSession()
        bindLiveVoice(input,store:store)
        // Report the decoder attached to this session, even if the user
        // subsequently switches the preference for the next session.
        input.onRecognition = { [weak self,weak input] title in
            guard let self,let input,handsFree === input,store.profile == profile else {return}
            recognitionTitle=title
        }
        // A dropped input tap must not end a long desktop task. Reopen only
        // this same mic once per outage and retire its old decoder first.
        var recovery=initialRecovery
        input.onCaptureStall = { [weak self,weak input] in
            guard let self,let input,handsFree === input,!generated,autoAsk,
                  !switchingInput,heldKey==nil,heldRelease==nil,
                  canRecord(),store.profile==profile,
                  AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {return false}
            guard let uid=recording?.selectedDevice,recovery.retry() else {
                inputRecoveryFailed(input,permission:Self.missingInputPermission(access))
                return true
            }
            signalControl("Reconnecting mic")
            switchInput(uid,reconnect:true)
            return true
        }
        input.onWords = { [weak self,weak input] turn,text in
            guard let self,let input,handsFree === input,store.profile == profile,allowed(text),expected(text) else {return}
            if heldKey==generation {
                held.append(text)
                return
            }
            acceptLocalFinal(text,turn:turn,store:store,accepted:input.acceptedDirective)
        }
        input.onError = { [weak self,weak input] reason in
            guard let self,let input,handsFree === input else {return}
            if reason.contains("permission") || reason.contains("access") {MicTrace.shared.event("voice_access_error")}
            else {MicTrace.shared.event("voice_error")}
            let missing = [Capability.microphone,.accessibility,.screen].first { access.inspect($0) != .authorized }
            voiceFailure(missing.map { "Allow "+$0.title+" to start voice." } ?? reason,permission:missing)
        }
        input.meter = { [weak self] in self?.meter = $0 }
        var nextCheck = ContinuousClock.now
        input.start(sample:sample,prepared:prepared,buffered:buffered) { [weak self] in
            guard let self else { return false }
            if ContinuousClock.now >= nextCheck {
                nextCheck = .now.advanced(by:.seconds(2))
                if access.inspect(.screen) != .authorized || access.inspect(.accessibility) != .authorized { return false }
            }
            return self.canRecord() && store.profile == profile && (generated || AVCaptureDevice.authorizationStatus(for:.audio) == .authorized)
        }
        return input
    }
    private var preview = CursorPreview()
    private var lastEscape: TimeInterval = 0
    var busy: Bool { mode != .draft }
    var expanded = false
    var statusVisible = true
    private(set) var connectionIssue: String?
    private var replyStatus = "Writing a reply"
    private(set) var optionsOpen = false
    var selectedOption: ComposerOption?
    var speedTarget:ComposerOption?
    @ObservationIgnored private(set) var hoverTip: String?
    @ObservationIgnored var showHint: (String?) -> Void = { _ in }
    var optionHeight: CGFloat = ComposerOption.height
    var microphoneTip: String { canAsk ? "Voice input" : "Start live voice and keep this draft" }
    func showOptions(_ show: Bool) {
        guard !show || (!busy && !preparingVoice) else { return }
        hint(nil)
        guard optionsOpen != show else { return }
        selectedOption = nil
        speedTarget = nil
        optionsOpen = show
        relayout()
    }
    func hint(_ label: String?) {
        let text = (busy || preparingVoice || hasTray || optionsOpen) ? nil : label
        if text != hoverTip { hoverTip = text; showHint(text) }
    }
    func choose(_ option: ComposerOption, store: SettingsStore) {
        guard optionsOpen, !option.speed || permitsOpenAI else { return }
        if !option.enabled(store) {
            selectedOption = nil
            speedTarget = option
            return
        }
        showOptions(false)
        switch option {
        case .standard, .fast, .ultra:
            if store.set("speed",option.rawValue) {
                SelectionAudio.shared.play(.change,enabled:store.enabled("effectSound"))
            }
            focusID += 1
        case .settings: settings()
        case .agents: agents()
        case .screen: permissions()
        }
    }
    var activityTitle: String {
        if let connectionIssue { return connectionIssue }
        if notice == "Press Escape again to stop" { return "Esc again to stop" }
        switch mode {
        case .preview: return "Preview"
        case .acting: return notice
        case .capturing: return "Reading screen"
        case .transcribing: return "Transcribing"
        case .answering: return replyStatus
        case .waiting: return replyStatus
        default: return actionSummary.isEmpty ? "Reply ready" : actionSummary
        }
    }
    func isCompact(_ preferences:SettingsStore) -> Bool {
        if agentActive { return true }
        if showingOutput && !busy { return false }
        if voiceTask && busy && !expanded && mode != .capturing { return true }
        if mode == .preview || connectionIssue != nil { return true }
        if typedProgress { return false }
        return !expanded && preferences.enabled("compactTask") && mode != .recording &&
            (busy || (!answer.isEmpty && notice.isEmpty))
    }
    func expand(_ show: Bool) {
        if mode == .preview { stop(); return }
        connectionIssue = nil
        expanded = show
        if show && !busy { focusID += 1 }
        relayout()
    }
    var hasTray: Bool { !notice.isEmpty || !answer.isEmpty }
    let fieldWidth:CGFloat = 244
    private(set) var textHeight:CGFloat = 18
    var editorHeight:CGFloat { typedProgress || draft.isEmpty ? 38 : max(38,textHeight+19) }
    func measureText(_ height:CGFloat) {
        guard height.isFinite, height > 0 else { return }
        let next = min(156,max(18,ceil(height)))
        guard next != textHeight else { return }
        textHeight = next
        relayout()
    }
    var trayHeight: CGFloat {
        guard hasTray else { return 0 }
        if answer.isEmpty { return notice.count > 44 ? 62 : 42 }
        let height = (answer as NSString).boundingRect(with: .init(width: 388,height: 10000),
                options: [.usesLineFragmentOrigin,.usesFontLeading],attributes: [.font:NSFont.systemFont(ofSize:14)]).height
        return min(300, max(94, ceil(height)+76) + (notice.isEmpty ? 0 : 32))
    }
    func previewCursor() { preview.show(mode: currentMotion) }
    func previewActivity() {
        guard !busy, !preparingVoice, !hasTray else { return }
        showOptions(false)
        let id = UUID()
        generation = id
        statusVisible = true
        mode = .preview
        relayout()
        work = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(8)) } catch { return }
            guard let self, generation == id, mode == .preview else { return }
            stop()
        }
    }
    func escape() {
        if optionsOpen { showOptions(false); return }
        if agentActive { stop(); return }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastEscape = now }
        if busy {
            if mode == .recording || mode == .preview || now - lastEscape < 1 { stop() }
            else { notice = "Press Escape again to stop"; relayout() }
        } else if hasTray { clearTray() } else { hide() }
    }
    func clearTray() {
        permissionNeeded = nil
        agentInk.clear()
        removeInk()
        drawing = false
        cue(nil)
        connectionIssue = nil
        actionSummary = ""
        expanded = false
        focusID += 1
        answer = ""; notice = ""; timing = ""
        relayout()
    }
    func stopAll() {
        SpeechStandby.shared.discard()
        stop()
        hub?.shutdown()
    }
    func suspendVoice() {
        SpeechStandby.shared.discard()
        if mode == .acting || agentActive { stop(); return }
        lastChrome = nil
        cancelStream()
        if onScreen && !busy { clearTray() }
        else { removeInk() }
        if preparingVoice || mode == .recording || mode == .capturing || mode == .transcribing { stop() }
    }
    func stop() {
        cancelMicrophoneCheck?()
        // Discard submitted speech before restoring any parked draft.
        if mode == .acting && voiceTask {discardSubmittedDraft()}
        guideHistory.removeAll()
        agentCursor.hide()
        activeLoop?.stop()
        activeLoop = nil
        agentActive = false
        lastChrome = nil
        cancelStream()
        showOptions(false)
        generation = UUID()
        preparingVoice = false
        work?.cancel()
        work = nil
        preview.close()
        meter = 0
        autoAsk = false
        voiceStartTime = nil
        mode = .draft
        clearTray()
    }

    private func inspect(_ reading:ScreenReading, preferences:SettingsStore) {
        let id = UUID(), target = screenID(display), original = draft
        generation = id
        mode = .acting
        notice = "Reading screen"
        answer = ""; timing = ""; expanded = false
        cue(.working)
        relayout()
        work = Task { [weak self] in
            guard let self, generation == id, !Task.isCancelled else { return }
            do {
                let pixels = try await capture(display)
                try Task.checkCancellation()
                let scan = try await readScreen(pixels)
                guard generation == id, !Task.isCancelled else { return }
                guard target == screenID(display), canRecord() else { stop(); return }
                draft = ""; mode = .draft; notice = ""
                switch reading.result(from:scan) {
                case .text(let message):
                    answer = message
                    writeOnDisplay(message)
                case .highlight(let scene):
                    paint(scene,preferences:preferences)
                }
                cue(.done)
                relayout()
                resumeConversation(preferences)
            } catch {
                guard generation == id, !Task.isCancelled else { return }
                mode = .draft
                releaseFailedDraft(original)
                notice = error.localizedDescription
                cue(.error("Check screen access"))
                writeOnDisplay(notice)
                relayout()
                resumeConversation(preferences)
            }
        }
    }

    // A screen match can guide the user when a native control is inaccessible.
    // Never click an OCR coordinate, which may already be stale.
    private func markVisibleLabel(_ label:String) async -> InkScene? {
        let target = screenID(display)
        guard canRecord(), !Task.isCancelled, !label.isEmpty,
              let data = try? await capture(display), !Task.isCancelled,
              let scan = try? await readScreen(data), !Task.isCancelled,
              target == screenID(display), canRecord(),
              case let .highlight(scene) = ScreenReading.locate(label).result(from:scan) else { return nil }
        let title = "I marked the matching text. Choose the profile in Chrome."
        return InkScene(marks:scene.marks + [.label(.init(x:320,y:130),title,"#FFFFFF")],summary:title)
    }

    private func perform(_ request:LocalRequest, preferences:SettingsStore, start:UInt64, chromePID:pid_t?) {
        let id = UUID()
        generation = id
        nativeAction=id
        if case .app=request {openingApp=id}
        activity.begin(id,.local,action:RecentAction.local(request))
        let original = draft
        expanded = false
        connectionIssue = nil
        statusVisible = true
        notice = MacActions.progress(request)
        answer = ""
        timing = ""
        mode = .acting
        relayout()
        cue(.working)
        work = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard let self, self.generation == id else { return }
                let result:MacActions.Result
                if let run { result = try await run(request) }
                else { result = try await MacActions.run(request,source:original,settings:preferences,recentChrome:chromePID,
                                                         allowProviderLookup:permitsOpenAI) }
                guard generation == id, !Task.isCancelled else { return }
                var hint:InkScene?
                if result.canHighlight, case let .chromeProfile(profile) = request {
                    notice = "Reading screen"
                    hint = await markVisibleLabel(profile.name)
                    guard generation == id, !Task.isCancelled else { return }
                }
                let ms = (DispatchTime.now().uptimeNanoseconds - start)/1_000_000
                timing = result.problem ? "" : "Completed in \(ms) ms"
                mode = .draft
                notice = ""
                activity.finish(id,result.problem ? .unverified : .finished)
                cue(result.problem ? .missing : .done)
                if result.problem {releaseFailedDraft(original)}
                else {
                    if let pid = result.chromePID, pid > 0 {
                        lastChrome = (pid,.now.advanced(by:.seconds(90)))
                    }
                    if draft == original { draft = "" }
                    actionSummary = result.title
                    confirmAction(preferences)
                }
                answer = result.title
                expanded = result.problem
                if let hint { paint(hint,preferences:preferences) }
                else if result.problem { writeOnDisplay(result.title) }
                statusVisible = true
                relayout()
                resumeConversation(preferences)
            } catch {
                guard let self, generation == id, !Task.isCancelled else { return }
                mode = .draft
                releaseFailedDraft(original)
                notice = ActivityStatus.connection(error) ?? (error as? ComposerFailure)?.localizedDescription ?? "Couldn’t open that. Check the app or browser."
                activity.finish(id,.failed)
                cue(.error((error as? ComposerFailure)?.badge ?? "Couldn’t open"))
                writeOnDisplay(notice)
                relayout()
                resumeConversation(preferences)
            }
        }
    }

    private func instant(_ command:InstantCommand,store:SettingsStore,start:UInt64,repeating:ForegroundTurn?=nil,
                         backgroundTabPID:pid_t?=nil) {
        let id = UUID(), original = draft
        generation = id
        nativeAction=id
        if case .open=command {openingApp=id}
        if case .shortcut = command {activity.begin(id,.shortcut,action:RecentAction.instant(command))}
        else {activity.begin(id,.local,action:RecentAction.instant(command))}
        timeTask(id,store)
        mode = .acting
        statusVisible = true
        answer = "";timing = "";notice = "Working"
        cue(.working)
        if backgroundTabPID==nil {yieldFocus()}
        relayout()
        work = Task { [weak self] in
            guard let self, generation == id,!Task.isCancelled else { return }
            do {
                if let repeating,!matches(repeating,store:store) {throw WindowPlanError.expired}
                // A native shortcut already resolves its own validated AX
                // destination while reading the menu. Do not serialise an
                // extra window query in front of those concurrent reads.
                let target:Recipient?
                if let repeating {target=repeating.target}
                else if backgroundTabPID != nil {target=nil}
                else if runInstant==nil,injectedWorld==nil,case .shortcut=command {target=nil}
                else if case .quit=command {target=nil}
                else if command.opensURL {target=nil}
                else {target=recipient()}
                let result:MacActions.Result
                if let backgroundTabPID {
                    guard let hub,hub.owner==store.profile,hub.pinned==nil,repeating==nil,
                          case .shortcut(.newTab,let host?)=command,host.browser,
                          store.value("workMode")=="Foreground" else {throw WindowPlanError.revised}
                    guard !hub.tasks.contains(where:{$0.active && $0.target.pid==backgroundTabPID})
                    else {throw WindowPlanError.inUse}
                    if let open=hub.openBackgroundTab {result=try await open(host,backgroundTabPID)}
                    else {result=try await BackgroundTab.open(host:host,pid:backgroundTabPID)}
                }
                else if let runInstant {result = try await runInstant(command)}
                else if let run,case .open(let name) = command {result = try await run(.app(name))}
                else {
                    result = try await command.run(allowBrowserActivation:repeating==nil && store.value("workMode")=="Foreground",
                                                   repeatingTarget:repeating?.target.lease)
                }
                guard generation == id,!Task.isCancelled else { return }
                onStep(1,0,Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000))
                if case .shortcut = command {MicTrace.shared.event("shortcut_sent",result.problem ? 0 : 1)}
                MicTrace.shared.event("instant_done",result.problem ? 0 : 1)
                let issue:RecentWork.Issue?
                if case .shortcut(.newTab,_) = command {
                    issue = result.problem ? .browser : nil
                    ShortcutTrace.mark(result.problem ? .failed : .finished)
                } else {issue=nil}
                activity.finish(id,result.problem ? .unverified : .finished,issue:issue)
                if result.problem || (backgroundTabPID != nil && result.deliveredTo==nil) {discardRelativeShortcuts()}
                onTaskEnd(!result.problem,0,0)
                timing = "Local · \((DispatchTime.now().uptimeNanoseconds-start)/1_000_000) ms"
                if let pid = result.chromePID {lastChrome = (pid,.now.advanced(by:.seconds(90)))}
                // A window lease cannot identify an individual tab after
                // closing it, or a new instance of an app that just quit.
                if !result.problem {
                    switch command {
                    case .quit,.search,.website,.shortcut(.closeTab,_):break
                    default:
                        let verified=target ?? result.deliveredTo.map(Recipient.window)
                        rememberForeground(original,.instant(command),from:verified,store:store)
                    }
                }
                if voiceTask {lastSpokenRequest = original}
                remember(original,result.title)
                actionSummary = result.title
                answer = result.title
                notice = ""
                cue(result.problem ? .error("Check action") : .done)
                if !autoAsk {confirmAction(store)}
            } catch InstantCommand.Fallback.needsAgent where repeating==nil {
                // Only available before any key was sent. Never replay a
                // shortcut if the target changed during dispatch.
                guard generation==id,!Task.isCancelled,draft==original else {return}
                if case .shortcut(.newTab,_) = command {
                    // Even a failed menu lookup is a local targeting issue.
                    // A screenshot cannot tell us which browser the user meant.
                    discardRelativeShortcuts()
                    MicTrace.shared.event("local_tab_unresolved")
                    notice = "Name the browser for the new tab."
                    signalControl(notice,for:.seconds(3),kind:.status)
                    activity.finish(id,.unverified,issue:.browser)
                    onTaskEnd(false,0,0)
                } else {
                    activity.handoff(id)
                    MicTrace.shared.event("shortcut_needs_screen")
                    startAgent(store,start:start)
                    return
                }
            } catch {
                guard generation == id,!Task.isCancelled else { return }
                discardRelativeShortcuts()
                if let failure=error as? DesktopInputFailure.AtLine {MicTrace.shared.inputFailure(failure.reason,kind:.press)}
                else if let failure=error as? DesktopInputFailure {MicTrace.shared.inputFailure(failure,kind:.press)}
                onTaskEnd(false,0,0)
                notice = (error as? LocalizedError)?.errorDescription ?? "Couldn’t complete the shortcut."
                writeOnDisplay(notice)
                if case .shortcut(.newTab,_) = command {ShortcutTrace.mark(.failed)}
                activity.finish(id,.failed,issue:RecentWork.Issue(error))
                cue(.error("Check action"))
            }
            cancelTimer()
            mode = .draft
            if draft == original {draft = ""}
            relayout()
            resumeConversation(store)
        }
    }
    /// Acquire an independent workspace before the foreground input monitor
    /// starts. The model and native controls stay bound to that one window.
    private func showWindowResult(_ job:WindowAgent,store:SettingsStore) {
        guard job.status != "Stopped",!agentActive else {return}
        if job.conclusion == .answer || job.conclusion == .ask {
            // Keep responses from an older window out of a new request.
            guard draft.isEmpty,mode == .recording || mode == .draft else {return}
            answer=job.status
            pendingQuestion = job.conclusion == .ask
            if pendingQuestion {lastVoiceTime=conversationNow()}
            writeOnDisplay(answer)
            if voiceTask {speakVoiceReply(answer,store:store)}
            relayout()
        } else if job.complete {
            signalControl(windowHint("Done",for:job),kind:.status)
        } else {
            reportWindowIssue(job.status)
        }
    }
    private func windowHint(_ status:String,for job:WindowAgent)->String {
        // A completion has already left the active count. Never name its successor or the document.
        guard hub?.tasks.contains(where:{$0.active && $0 !== job}) == true,
              let app=job.target.name.components(separatedBy:" · ").first,!app.isEmpty else {return status}
        return status+" · "+app
    }
    private func reportWindowIssue(_ message:String) {
        guard !agentActive else {return}
        notice=message
        signalControl(message,for:.seconds(4))
        if autoAsk {writeOnDisplay(message)}
        relayout()
    }
    private func requestTarget(_ store:SettingsStore) {
        lastSpokenRequest=nil
        lastVoiceInput=nil
        reportWindowIssue("Name the app and request again.")
        if voiceTask {draft="";resumeConversation(store)}
    }
    private func repeatRequest(_ prior:LastRequest?,store:SettingsStore,start:UInt64) {
        switch prior {
        case .window(let turn):
            _=continueWindow(turn,store:store,repeatLast:true)
        case .foreground(let turn):
            guard savedProgress==nil else {requestTarget(store);return}
            let valid:Bool
            if case .drawing = turn.action {
                valid = matchesDrawing(turn,store:store)
            } else {valid = matches(turn,store:store)}
            guard valid else {requestTarget(store);return}
            switch turn.action {
            case .instant(let command):
                draft=turn.goal
                instant(command,store:store,start:start,repeating:turn)
            case .desktop:
                if !pendingQuestion,unresolvedGoal==nil {draft=turn.goal}
                startAgent(store,start:start,repeating:turn)
            case .drawing(let scene):
                draft=turn.goal
                drawBasic(scene,store:store,target:turn.target)
            }
        case .unavailable,nil:
            lastRequest=prior
            requestTarget(store)
        }
    }
    static func answersWindowQuestion(_ text:String)->Bool {
        if BrowserDestination.parse(text) != nil || BrowserSearch.parse(text) != nil {return false}
        guard SpeechPhrase.identifiesChoice(text) else {return false}
        // A location alone can answer a question. A complete shortcut with
        // its own destination must not inherit the previous window's goal.
        if let request=NativeShortcut.request(text.trimmingCharacters(in:.whitespacesAndNewlines)),
           let host=request.app,request.action.supports(host),!request.action.needsObservation {return false}
        return true
    }
    private func continueWindow(_ turn:WindowTurn,store:SettingsStore,repeatLast:Bool=false)->Bool {
        let correction=WindowDispatch.correctedTab(draft,previous:turn.goal)
        guard repeatLast || correction != nil || SpokenInstruction(draft).followsWindow ||
              (pendingQuestion && Self.answersWindowQuestion(draft)) else {return false}
        lastSpokenRequest=nil
        lastVoiceInput=nil
        lastRequest = .window(turn)
        func decline()->Bool {
            if correction != nil {lastRequest = .unavailable(turn)}
            requestTarget(store)
            return true
        }
        guard let hub,let job=owner(of:turn,in:hub),job.active || job.complete || job.conclusion == .ask,
              !repeatLast || job.complete else {return decline()}
        if let correction {
            guard WindowDispatch.shortcut(correction)?.app?.browser==true,
                  let request=WindowDispatch(correction,automatic:true) else {return decline()}
            draft=correction
            background(.find(request),hub:hub,store:store,replacing:turn)
        } else if job.active,job.pendingFinalPress {
            // Do not cancel readback or put an acknowledged action back into the goal.
            guard voiceTask,let number=currentVoiceTurn else {return decline()}
            let next=SpokenTurn(text:draft,number:number,afterWindow:job.id)
            draft=""
            enqueue(next,store:store)
            resumeConversation(store)
        } else if job.active {
            redirectWindow(SpeechPhrase.join(job.request,draft),to:job)
            var revised=turn
            revised.goal=job.request
            lastRequest = .window(revised)
            draft=""
            resumeConversation(store)
        } else {
            if repeatLast {draft=turn.goal}
            else if job.conclusion == .ask {draft=SpeechPhrase.join(turn.goal,draft)}
            background(.previous(turn),hub:hub,store:store)
        }
        return true
    }

    private enum Destination {
        case find(WindowDispatch)
        case previous(WindowTurn)
    }
    private func background(_ destination:Destination,hub:AgentHub,store:SettingsStore,replacing:WindowTurn?=nil) {
        let token=UUID(),goal=draft,profile=hub.profiles.selectedID
        let context=hub.route.context,workMode=store.value("workMode")
        let replacingLive=replacing.flatMap {owner(of:$0,in:hub)}?.active
        lastRequest=nil
        pendingQuestion=false
        unresolvedGoal=nil
        // Never export a window goal into a later desktop prompt.
        lastSpokenRequest=nil
        lastVoiceInput=nil
        generation=token
        var game:String?
        if case .find(let request)=destination {game=request.game?.deletingPathExtension().lastPathComponent}
        windowLookup=WindowLookup(id:token,game:game)
        mode = .acting
        notice="Finding window"
        answer="";timing=""
        relayout()
        work=Task { [weak self,weak hub] in
            guard let self,let hub,generation==token,!Task.isCancelled else {return}
            do {
                defer {
                    if findingWindow==token {
                        upcoming.removeAll {$0.afterWindow==token}
                        windowLookup=nil
                    }
                }
                _ = try hub.checkedRoute(using:profile)
                let target:WindowWorkspace.Choice
                switch destination {
                case .find(let request):target=try await hub.findTarget(request)
                case .previous(let turn):
                    guard let prior=owner(of:turn,in:hub),!prior.active,
                          prior.complete || prior.conclusion == .ask else {throw WindowPlanError.revised}
                    target=prior.target
                }
                try Task.checkCancellation()
                guard generation==token,let lookup=windowLookup,lookup.id==token else {return}
                guard self.hub===hub,hub.owner==store.profile,hub.profiles.selectedID==profile,
                      hub.pinned==nil,hub.route.context==context,store.value("workMode")==workMode else {throw WindowPlanError.revised}
                if !lookup.stops.isDisjoint(with:Self.cancellationNames(target)) {
                    cancelCurrent(store,clear:false)
                    return
                }
                let old=replacing.flatMap {owner(of:$0,in:hub)}
                if replacing != nil {
                    guard let old,old.active==replacingLive,!old.pendingFinalPress || !old.active else {throw WindowPlanError.expired}
                }
                let job=try hub.submitAutomatic(goal,to:target)
                old?.stop()
                lastRequest = .window(WindowTurn(id:job.id,context:context,mode:workMode,goal:goal))
                if lookup.paused {job.setPaused(true)}
                if let pace=lookup.pace {job.setPace(pace)}
                for i in upcoming.indices where upcoming[i].isDeferred &&
                    (upcoming[i].afterWindow==token || upcoming[i].afterWindow==nil) {
                    upcoming[i].afterWindow=job.id
                }
                savedProgress=nil
                draft="";notice=""
                if lookup.stops.isEmpty {
                    signalControl("Background · "+(target.name.components(separatedBy:" · ").first ?? "Window"),kind:.status)
                } else {
                    reportWindowIssue("No matching app was stopped. Check Settings → Agents.")
                }
                Task { [weak self,weak hub] in
                    await job.waitUntilDone()
                    guard let self,let hub,self.hub===hub else {return}
                    defer {if self.canRecord() && !self.queuedSpeech.isEmpty {self.drainSpokenQueue(store)}}
                    guard hub.tasks.contains(where:{$0===job}) else {return}
                    MicTrace.shared.event(job.complete ? "background_done":"background_ended",job.steps)
                    self.onTaskEnd(job.complete,job.steps,job.calls)
                    if self.generation==token,let turn=self.windowTurn,self.owner(of:turn,in:hub)===job {
                        self.showWindowResult(job,store:store)
                    }
                }
            } catch {
                guard generation==token,!Task.isCancelled else {return}
                lastRequest = .unavailable(replacing)
                notice=(error as? WindowDispatch.Failure)?.errorDescription ?? WindowAgent.reason(error)
                reportWindowIssue(notice)
                activity.unavailableWindow()
                MicTrace.shared.event("background_unavailable")
                onTaskEnd(false,0,0)
                if voiceTask {draft=""}
            }
            mode = .draft
            resumeConversation(store)
            relayout()
        }
    }

    @ObservationIgnored private var guideHistory:[String]=[]
    @ObservationIgnored private var guideOwner:UUID?
    private func guide(_ store:SettingsStore,hub:AgentHub) {
        let id=UUID(),request=draft,route=hub.route
        if guideOwner != route.context {guideHistory.removeAll();guideOwner=route.context}
        let prompt=guideHistory.isEmpty ? request :
            "Earlier questions and guidance, for context only. Use only the latest picture for positions.\n" +
            guideHistory.joined(separator:"\n")+"\nCurrent question\n"+request
        generation=id
        mode = .acting
        activity.begin(id,.guide,action:RecentAction.goal(request))
        notice="Looking for the next step"
        answer="";timing="";statusVisible=true
        agentCursor.hide()
        cue(.thinking)
        yieldFocus()
        relayout()
        work=Task { [weak self] in
            guard let self else {return}
            do {
                let (reply,frame)=try await CloudyGuide.read(prompt,store:store,route:route)
                try Task.checkCancellation()
                guard generation==id,hub === self.hub else {return}
                guard store.value("workMode")=="Guide",store.profile==route.owner,
                      route.context==hub.route.context else {throw WindowPlanError.revised}
                if let point=reply.point {
                    agentCursor.show(point,angle:0,pressed:false,screen:try AgentCapture.screen(frame.space),space:frame.space)
                    agentCursor.rest(after:12)
                }
                notice="";answer=reply.explanation
                guideHistory.append("Q "+String(request.prefix(480))+"\nA "+String(answer.prefix(600)))
                guideHistory=Array(guideHistory.suffix(6))
                writeOnDisplay(answer)
                if voiceTask {speakVoiceReply(answer,store:store)}
                cue(.done)
                activity.finish(id,.finished,calls:1)
                onTaskEnd(true,0,1)
            } catch {
                guard generation==id,!Task.isCancelled else {return}
                notice=WindowAgent.reason(error)
                activity.finish(id,.failed)
                cue(.error("Guide paused"))
                onTaskEnd(false,0,0)
            }
            draft=""
            mode = .draft
            resumeConversation(store)
            relayout()
        }
    }

    // Only the two independent, non-destructive launch intents may
    // discard the voice preface. Do not rewrite a planner or search prompt.
    static func spokenLaunch(_ raw:String)->String? {
        guard let candidate=SpokenInstruction(raw).standaloneLaunch else {return nil}
        switch InstantCommand.parse(candidate) {
        case .shortcut(.newTab,_),.open:return candidate
        default:return nil
        }
    }

    func send(_ preferences: SettingsStore) {
        if pausedRequest != nil {
            if ["resume","continue"].contains(draft.lowercased()) {resumeControl(preferences)}
            else if ["cancel","stop"].contains(draft.lowercased()) {cancelCurrent(preferences,clear:false)}
            return
        }
        guard !optionsOpen, !busy, !preparingVoice,
              !draft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { return }
        if continuingFailedDraft,voiceStartTime==nil {
            cancelFollowUp()
            clearPhrase()
        }
        hint(nil)
        removeInk()
        voiceTask = voiceStartTime != nil
        let start = voiceStartTime ?? DispatchTime.now().uptimeNanoseconds
        voiceStartTime = nil
        actionSummary = ""
        let chromePID = recentChrome
        lastChrome = nil
        guard LogRedactor.clean(draft) == draft else {
            cancelStream()
            expanded = true
            answer = ""
            notice = "Remove the credential from your request."
            cue(.error("Check request"))
            relayout()
            return
        }
        let prior=lastRequest,priorWindow=windowTurn
        lastRequest=nil
        let rawGoal=draft.trimmingCharacters(in:.whitespacesAndNewlines)
        let shortcutGoal=voiceTask ? Self.spokenLaunch(rawGoal) ?? rawGoal : rawGoal
        var quick=InstantCommand.parse(shortcutGoal)
        let directNavigation=quick?.opensURL==true
        if voiceTask,shortcutGoal != rawGoal {MicTrace.shared.event("local_spoken_launch")}
        if quick == .again {
            repeatRequest(prior,store:preferences,start:start)
            return
        }
        if case .unavailable=prior {
            let instruction=SpokenInstruction(draft)
            if instruction.followsWindow || instruction.correction || instruction.body.last=="instead" {
                // A live original task may still be amended after a failed replacement.
                guard let hub,let priorWindow,owner(of:priorWindow,in:hub)?.active==true else {
                    lastRequest=prior
                    requestTarget(preferences)
                    return
                }
            }
        }
        if preferences.value("workMode")=="Guide" {
            guard let hub,hub.owner==preferences.profile else {notice="Choose a planner for Guide.";relayout();return}
            guide(preferences,hub:hub)
            return
        }
        if preferences.value("workMode")=="Private" && hub?.pinned==nil {
            reportWindowIssue("Choose one window in Settings → General → Private.")
            cue(.error("Choose a window"))
            if voiceTask {draft="";resumeConversation(preferences)}
            relayout()
            return
        }
        if let hub,let target=hub.pinned {
            // A window assignment is exclusive. A stale, unsupported or
            // busy target must never redirect the request to the front app.
            do {
                let command=draft
                if let job=hub.pinnedTask {
                    try hub.redirect(command,to:job)
                    signalControl("Updated")
                } else {
                    _=try hub.submit(command,to:target,using:hub.profiles.selectedID)
                    signalControl("Working in background",kind:.status)
                }
                draft=""
                notice=""
                mode = .draft
                resumeConversation(preferences)
                relayout()
            } catch {
                reportWindowIssue(WindowAgent.reason(error))
                cue(.error("Check Agents"))
                if voiceTask {draft="";mode = .draft;resumeConversation(preferences)}
                relayout()
            }
            return
        }
        // A spoken retry of the same live game must not create a second
        // window job, consume its owner or unpause a deliberate pause.
        // Validate both the current route and the currently running goal.
        if let turn=priorWindow,case .window=prior,let hub,
           let job=owner(of:turn,in:hub),job.active,job.automatic,
           let game=WindowDispatch(draft)?.game,
           WindowDispatch(job.request)?.game==game,
           SpokenInstruction(job.request).body==SpokenInstruction(draft).body {
            lastRequest = .window(turn)
            draft=""
            notice=""
            signalControl(job.paused ? "Game paused · say Resume" : "Already playing",kind:.status)
            MicTrace.shared.event("active_game_retained")
            resumeConversation(preferences)
            relayout()
            return
        }
        if let turn=priorWindow,continueWindow(turn,store:preferences) {return}
        if let hub,let request=WindowDispatch(draft,automatic:preferences.value("workMode")=="Background") {
            background(.find(request),hub:hub,store:preferences)
            return
        }
        if let progress = savedProgress,progress.interruptedContext != nil {
            // A standalone focused-app keyboard operation belongs to the
            // new goal. Pronouns and multi-part requests still need context.
            let independent:Bool
            switch quick {
            case .open: independent=SpokenInstruction(draft).changesForeground
            case .shortcut(let action,_): independent = !action.needsObservation
            default: independent=false
            }
            if independent,progress.completed==0,progress.additions.isEmpty {savedProgress=nil}
            else {quick=nil}
        }
        // A named inactive browser in Automatic can create a tab via
        // its own menu without activating it or redirecting the user's keys.
        if case .shortcut(.newTab,target:.some)=quick,let hub,
           preferences.value("workMode")=="Foreground",
           hub.openBackgroundTab != nil || (injectedWorld==nil && runInstant==nil),
           let quick,let request=WindowDispatch(shortcutGoal,automatic:true),
           let scope=request.independent(in:hub.runningApps(),front:hub.foregroundPID(),browserTab:true),
           let pid=scope.expectedProcess {
            // A standalone browser menu does not need window inventory,
            // screen recording, a planner profile, or a full page snapshot.
            pendingQuestion=false
            unresolvedGoal=nil
            instant(quick,store:preferences,start:start,backgroundTabPID:pid)
            return
        }
        // A URL launch cannot be restricted to just one existing window.
        // Guide, private and pinned tasks have already branched above.
        if directNavigation,preferences.value("workMode") != "Foreground" || savedProgress != nil {
            quick=nil
        }
        if let quick {
            pendingQuestion=false
            unresolvedGoal=nil
            instant(quick,store:preferences,start:start)
            return
        }
        if case .foreground(let turn)? = prior,case .drawing(let scene) = turn.action,
           InkIntent.addsToDrawing(draft),matchesDrawing(turn,store:preferences) {
            generateDrawing(solid:false,store:preferences,base:scene,previous:turn)
            return
        }
        if mayDrawStandalone(preferences),let intent=InkIntent.standalone(draft) {
            localDrawing(intent,preferences:preferences)
            return
        }
        if preferences.enabled("localFast") && !autoAsk && savedProgress?.interruptedContext == nil {
            if let screen = ScreenReading.parse(draft), screen != .preview && screen != .stop {
                inspect(screen,preferences:preferences)
                return
            }
            if let intent = InkIntent.parse(draft) {
                switch intent {
                case .clear,.reset:
                    if intent == .reset { FaceInk.resetScore() }
                    draft = ""; clearTray(); cue(.done)
                    resumeConversation(preferences)
                    return
                case .face:
                    localDrawing(intent,preferences:preferences)
                    return
                case let .words(words):
                    draft = ""; answer = words; notice = ""; timing = ""
                    writeOnDisplay(words)
                    cue(.done)
                    resumeConversation(preferences)
                    return
                default: break
                }
            } else if !directNavigation,let action = LocalRequest.parse(draft,recentChrome:chromePID != nil) {
                let local:Bool
                if case .app(let name) = action { local = InstalledApp.resolve(name) != nil }
                else { local = true }
                if local || run != nil {
                    perform(action,preferences:preferences,start:start,chromePID:chromePID)
                    return
                }
            }
        }
        startAgent(preferences,start:start)
    }

    private func startAgent(_ store:SettingsStore,start:UInt64,repeating:ForegroundTurn?=nil) {
        // The persisted desktop mode is Automatic. Resolve a qualified
        // independent app before starting any desktop input monitor.
        if repeating==nil,let hub,store.value("workMode")=="Foreground",injectedWorld==nil,
           savedProgress==nil,let request=WindowDispatch(draft,automatic:true),
           let scoped=request.independent(in:hub.runningApps(),front:hub.foregroundPID()) {
            background(.find(scoped),hub:hub,store:store)
            return
        }
        // A failed shortcut must never escalate a Background request.
        if store.value("workMode")=="Background" {
            mode = .draft
            reportWindowIssue("Name the app or choose Automatic in Settings → General.")
            if voiceTask {draft="";resumeConversation(store)}
            return
        }
        let route=hub?.route
        refreshContext(route?.context ?? store.profile)
        let id = UUID(), original = draft, spoken = voiceTask
        let unfinishedContext=unresolvedGoal
        let target=repeating?.target ?? (injectedWorld != nil ? recipient():nil)
        pendingQuestion=false
        preparingCheckpoint = savedProgress
        if let lease=repeating?.target.lease {preparingCheckpoint=AgentLoop.Checkpoint(repeatingTarget:lease)}
        savedProgress = nil
        let previousWork = closingWork
        closingWork = nil
        generation = id
        activity.begin(id,.desktop,action:RecentAction.goal(original))
        drawing = false
        statusVisible = true
        connectionIssue = nil
        expanded = false
        answer = ""; timing = ""; notice = "Reading display"
        mode = .acting
        agentActive = true
        activityStage = nil
        timeTask(id,store)
        cue(.working)
        yieldFocus()
        relayout()
        work = Task { [weak self] in
            guard let self, generation == id, !Task.isCancelled else { return }
            var routeRefusal: (any Error)?
            var paidCallRefused = false
            do {
                if let previousWork {
                    await previousWork.value
                    guard generation == id,!Task.isCancelled else {return}
                }
                let world:any AgentWorld
                let journal:(any AgentHistory)?
                let transport:Responder
                var preferLocal=false
                if let injectedWorld {
                    world = injectedWorld
                    journal = nil
                    transport = { [respond] profile,trial,callback in
                        try route?.checkDispatch()
                        return try await respond(profile,trial,callback)
                    }
                } else {
                    // Allow the submit gesture to end and the previous app to regain keyboard focus.
                    if !spoken {try await Task.sleep(for:.milliseconds(45))}
                    for _ in 0..<12 where NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier {
                        try await Task.sleep(for:.milliseconds(35))
                    }
                    try Task.checkCancellation()
                    if let repeating,!matches(repeating,store:store) {throw WindowPlanError.expired}
                    guard generation == id, canRecord() else { throw AgentFailure.inactive }
                    agentInk.speedMultiplier = Double(store.value("drawSpeed")) ?? 4
                    agentInk.smoothing = Double(store.value("smoothing")) ?? 1
                    let desktop = AgentDesktop(settings:store,ink:agentInk,marker:agentCursor) { [weak self] in
                        guard let self, self.generation == id else { return }
                        if self.reviewPill != nil {self.cancelFromEscape(store)} else {self.pauseControl(source:.takeover)}
                    }
                    desktop.countdown = { [weak self] name in
                        guard let self,generation == id else {throw AgentFailure.cancelled}
                        try await countdown(name)
                    }
                    world = desktop
                    // Keep native shortcuts and on-device intent matching
                    // available even when there is no permitted model.
                    let nativeOnly = route.map { $0.profiles.localOnly && !$0.local } ?? true
                    guard nativeOnly || route?.vision != false else {throw WindowPlanError.foregroundVision}
                    if hub?.watchMotion == true {desktop.includeMotion()}
                    desktop.startObservation(original)
                    if nativeOnly {
                        dropLink()
                        preferLocal=true
                        transport={ _,_,_ in throw WindowPlanError.localOnly }
                    } else if let route,route.custom != nil {
                        dropLink()
                        preferLocal=route.local
                        transport={ _,trial,callback in try await route.compatible(trial,delta:callback) }
                    } else {
                        guard let route else {throw WindowPlanError.localOnly}
                        try route.checkDispatch()
                        let channel = link(route.owner)
                        let availability=await CredentialVault(profile:route.owner).state()
                        try Task.checkCancellation()
                        guard generation==id else {return}
                        try route.checkDispatch()
                        preferLocal=availability == .empty
                        if availability == .present {
                            Task { [weak self] in
                                guard self?.connection === channel,!route.profiles.localOnly else {return}
                                try? await channel.warm()
                            }
                        }
                        transport = { _,trial,callback in
                            try route.checkDispatch()
                            guard availability != .empty else {throw CredentialIssue.missing}
                            try await channel.warm()
                            try Task.checkCancellation()
                            try route.checkDispatch()
                            try AgentBudget.shared.reserve()
                            MicTrace.shared.event("model_dispatch")
                            return try await channel.send(trial,task:id,delta:callback)
                        }
                    }
                    // A missing local profile must not open the built-in
                    // provider's encrypted history or request its journal key.
                    if nativeOnly {journal=nil}
                    else {
                        journal = try AgentJournal(profile:route?.context ?? store.profile,notes:Int(store.value("notes")) ?? 8,
                                          words:Int(store.value("words")) ?? 1000,memory:Int(store.value("memory")) ?? 100,
                                          retention:Int(store.value("retention")) ?? 30,
                                          persist:store.enabled("saveHistory"))
                    }
                }
                let configured = Int(Double(store.value("steps")) ?? 100)
                let available = min(100,configured)-spentSteps
                guard available > 0 else {throw AgentFailure.limit}
                let loop = AgentLoop(world:world,history:journal,store:store,
                    limit:available,maxCalls:available,preferLocal:preferLocal,route:route,
                    status:{ [weak self] status in
                        guard let self,self.generation == id else { return }
                        self.notice = status
                        self.cue(status == "Thinking" ? .thinking : .working)
                    },transport:{ profile,trial,callback in
                        // A fresh screen cannot fix a provider refusal or missing local setup.
                        if let routeRefusal {throw routeRefusal}
                        do {return try await transport(profile,trial,callback)}
                        catch AgentFailure.limit {
                            // Step limits are raised by the loop, outside the transport.
                            paidCallRefused = route?.local == false
                            throw AgentFailure.limit
                        }
                        catch let issue as WindowPlanError where issue == .localOnly || issue == .missing {
                            routeRefusal=issue
                            throw issue
                        }
                        catch let issue as LocalModelServer.Issue {
                            routeRefusal=issue
                            throw issue
                        }
                        catch let issue as CompatibleEndpoint.Failure where issue == .localAccess {
                            routeRefusal=issue
                            throw issue
                        }
                    })
                if let preparingCheckpoint {loop.checkpoint = preparingCheckpoint}
                preparingCheckpoint = nil
                if speechHoldOwner == id {loop.speechStarted()}
                MicTrace.shared.event("step_allowance",available)
                loop.actionTiming = { [weak self] step,cap,action in
                    MicTrace.shared.event("step_number",step)
                    MicTrace.shared.event("capture_ms",cap)
                    MicTrace.shared.event("action_ms",action)
                    self?.activity.action(id,step:step,captureMS:cap)
                    self?.onStep(step,cap,action)
                }
                loop.event = { [weak self] name in
                    guard let self,generation == id else {return}
                    onCommand(name)
                    if let stage = ActivityStage(command:name),activityStage != stage {
                        activityStage = stage
                    }
                }
                #if CLOUDY_MEASURE
                loop.measureGuard = measureGuard
                #endif
                if let repeating,!matches(repeating,store:store) {throw WindowPlanError.expired}
                activeLoop = loop
                let prior=spoken ? lastSpokenRequest : nil
                let result = try await loop.run(original,spoken:spoken,previous:prior,recent:recentResults,
                                                unresolved:unfinishedContext == prior ? nil:unfinishedContext)
                guard generation == id,!Task.isCancelled else { return }
                activeLoop = nil
                agentActive = false
                cancelTimer()
                spentSteps = 0
                if draft == original { draft = "" }
                let completed = loop.checkpoint.goal(original)
                // A typed question can be answered by voice and a push-to-talk
                // question outlives its capture. Opening the next microphone
                // clears the visible tray, but the request still needs its reply.
                pendingQuestion=result.outcome == .ask || result.answer.last=="?"
                if pendingQuestion {lastVoiceTime=conversationNow()}
                unresolvedGoal=result.completed ? nil : Self.contextForRepair(completed,prior:unfinishedContext)
                if spoken, handsFree != nil {
                    lastSpokenRequest=AgentContext.excerpt(completed,bytes:12288)
                    lastVoiceInput=lastSpokenRequest
                }
                if loop.checkpoint.uncertain.isEmpty {
                    rememberForeground(completed,.desktop,from:target ?? loop.firstRecipient.map(Recipient.window),store:store)
                }
                remember(completed,result.answer)
                answer = result.answer
                let ms = (DispatchTime.now().uptimeNanoseconds-start)/1_000_000
                timing = "\(result.steps) steps · \(result.calls) calls · \(ms) ms"
                if !result.operations.isEmpty {
                    timing += " · " + result.operations.suffix(12).joined(separator:", ")
                }
                if result.completed {MicTrace.shared.event("agent_done",result.steps)}
                else if result.outcome == .ask {MicTrace.shared.event("agent_question",result.steps)}
                else {MicTrace.shared.event("agent_unverified",result.steps)}
                activity.finish(id,result.completed ? .finished : (result.outcome == .ask ? .question : .unverified),
                                steps:result.steps,calls:result.calls)
                onTaskEnd(result.completed,result.steps,result.calls)
                if let checked = result.verification { timing += " · " + checked }
                mode = .draft; notice = ""
                if result.drew && agentInk.visible {
                    onScreen = true
                    if result.outcome == .answer || result.answer.count > 36 || result.answer.hasSuffix("?") {
                        writeOnDisplay(result.answer)
                    }
                } else if spoken && handsFree != nil && !result.operations.isEmpty &&
                            result.answer.count <= 32 && !result.answer.hasSuffix("?") {
                    signalControl(result.answer,kind:result.completed ? .status : .control)
                } else { writeOnDisplay(result.answer) }
                if result.completed {cue(.done)}
                else if result.outcome == .blocked {cue(.error("Check result"))}
                else {cue(handsFree == nil ? nil : .listening)}
                if handsFree == nil,result.completed {confirmAction(store)}
                if spoken || handsFree != nil {
                    speakVoiceReply(result.answer,store:store)
                }
                relayout()
                resumeConversation(store)
            } catch let failure {
                guard generation == id, !Task.isCancelled else { return }
                let error=routeRefusal ?? failure
                if let failure = error as? AgentFailure {
                    switch failure {
                    case .limit:
                        MicTrace.shared.event(paidCallRefused ? "call_limit" : "step_limit",activeLoop?.stepCount ?? 0)
                        let reason = paidCallRefused ? "Call limit reached" : "Step limit · progress kept"
                        pauseControl(reason:reason,renew:true,source:.limit)
                        return
                    case .interrupted,.paused:
                        MicTrace.shared.event(failure == .interrupted ? "physical_pause" : "agent_pause")
                        pauseControl(source:failure == .interrupted ? .takeover : .model)
                        return
                    case .stale:
                        pauseControl(reason:"Screen changed · progress kept",source:.screen)
                        return
                    default:break
                    }
                }
                cancelTimer()
                spentSteps = 0
                let attempted=activeLoop?.checkpoint.goal(original) ?? original
                unresolvedGoal=Self.contextForRepair(attempted,prior:unfinishedContext)
                // Both typed failure paths discard repeat authority.
                if spoken,(error as? WindowPlanError) != .expired,activeLoop?.checkpoint.uncertain.isEmpty==true {
                    rememberForeground(attempted,.desktop,from:target ?? activeLoop?.firstRecipient.map(Recipient.window),store:store)
                }
                if spoken,handsFree != nil {
                    lastVoiceInput=AgentContext.excerpt(attempted,bytes:12288)
                    lastSpokenRequest=lastVoiceInput
                }
                remember(attempted,"Task stopped before completion. "+(activeLoop?.checkpoint.summary ?? ""))
                onCommand((error as? AgentFailure).map{String(describing:$0)} ?? String(describing:type(of:error)))
                if let failure = error as? JournalError,case .conflict = failure {MicTrace.shared.event("journal_busy")}
                else if error is AgentFailure {MicTrace.shared.event("desktop_failure")}
                else if error is ComposerFailure {MicTrace.shared.event("request_failure")}
                MicTrace.shared.event("agent_failed",activeLoop?.stepCount ?? 0)
                activity.finish(id,.failed,steps:activeLoop?.stepCount ?? 0,calls:activeLoop?.callCount ?? 0)
                onTaskEnd(false,activeLoop?.stepCount ?? 0,activeLoop?.callCount ?? 0)
                guard generation==id,!Task.isCancelled else {return}
                timing = activeLoop?.progress ?? ""
                activeLoop = nil
                agentActive = false
                releaseFailedDraft(original)
                if (spoken && handsFree != nil) || followUpMic != nil || !upcoming.isEmpty {
                    mode = .draft
                    let message = (error as? CredentialIssue) == .missing
                        ? "This task needs an API key in Settings. Local commands still work."
                        : (error as? LocalizedError)?.errorDescription ?? "Couldn’t complete this task."
                    if handsFree == nil {notice=message}
                    writeOnDisplay(message)
                    resumeConversation(store)
                } else { fail(error,id:id) }
            }
        }
    }

    private func mayDrawStandalone(_ store:SettingsStore)->Bool {
        store.value("workMode") == "Foreground" && hub?.pinned == nil &&
        (hub == nil || hub?.owner == store.profile) && savedProgress == nil &&
        !pendingQuestion && unresolvedGoal == nil
    }

    // Display ink never targets an app control. Bind repeats to the front
    // process without asking Accessibility for a window or a focused element.
    private func drawingRecipient()->Recipient? {
        if injectedWorld != nil {return recipient()}
        guard let pid=hub?.foregroundPID(),pid>0 else {return nil}
        return .runner(pid)
    }

    private func drawBasic(_ scene:InkScene,store preferences:SettingsStore,target:Recipient?,generated:UUID?=nil) {
        let request=draft
        let drawingID=generated ?? UUID(),calls=generated == nil ? 0:1
        if generated == nil {activity.begin(drawingID,.drawing,action:RecentAction.drawing(request))}
        draft="";notice="";timing="";connectionIssue=nil
        drawing=false
        mode = .draft
        paint(scene,preferences:preferences)
        activity.finish(drawingID,.finished,calls:calls)
        pendingQuestion=false
        unresolvedGoal=nil
        if voiceTask {lastSpokenRequest=request}
        if let target {
            lastRequest = .foreground(ForegroundTurn(goal:request,action:.drawing(scene),target:target,
                context:hub?.route.context ?? preferences.profile,finished:conversationNow()))
        }
        remember(request,"Drawn on screen")
        onTaskEnd(true,0,calls)
        cue(.done)
        relayout()
        resumeConversation(preferences)
    }

    private func matchesDrawing(_ turn:ForegroundTurn,store:SettingsStore)->Bool {
        mayDrawStandalone(store) && turn.context == (hub?.route.context ?? store.profile) &&
        turn.finished.duration(to:conversationNow()) < Self.followUpPeriod && turn.target == drawingRecipient()
    }

    private func generateDrawing(solid:Bool,store:SettingsStore,base:InkScene?=nil,previous:ForegroundTurn?=nil) {
        let id=UUID(),request=draft,profile=store.profile,owner=hub,route=hub?.route
        let injected=injectedWorld != nil,target=drawingRecipient(),screen=display
        generation=id
        activity.begin(id,.drawing,action:base != nil ? .editDrawing : (solid ? .draw3D : .sketch))
        timeTask(id,store)
        if let base {paint(base,preferences:store)}
        drawing=true
        expanded=false
        notice="Drawing";answer="";timing="";connectionIssue=nil
        mode = .acting
        cue(.working)
        relayout()
        work=Task { [weak self] in
            guard let self,generation==id,!Task.isCancelled else {return}
            var calls=0
            do {
                @MainActor func checkScope() throws {
                    try Task.checkCancellation()
                    if let previous,!self.matchesDrawing(previous,store:store) {throw WindowPlanError.expired}
                    guard self.generation==id,self.hub===owner,self.display===screen,
                          store.profile==profile,self.mayDrawStandalone(store),
                          self.draft==request,owner?.profiles.selectedID==route?.custom?.id,
                          owner?.profiles.selected==route?.custom,
                          route?.custom != nil || route == nil || store.value("agent")==route?.model,
                          injected || self.canRecord() else {throw WindowPlanError.revised}
                    try route?.checkDispatch()
                }
                try await waitForDrawing(id)
                try checkScope()
                var prompt=request
                if let base,let previous {
                    prompt="""
                    Existing drawing requested as \(String(reflecting:previous.goal)). Geometry in the same 0...1000 square:
                    \(base.drawingGeometry)
                    Return only the additional marks for this edit. The existing marks stay in place.
                    \(request)
                    """
                }
                let trial=TextTrial(model:route?.model ?? store.value("agent"),text:prompt,
                    speed:route?.speed ?? store.value("speed"),effort:route?.windowEffort ?? store.reasoning,
                    drawing:solid ? .solid:.diagram,
                    agentInstructions:route?.custom == nil ? nil:InkDocument.instructions(solid:solid))
                // Buffer a single document. No partial text or invalid output
                // can reach the command parser, a preview or a visual retry.
                var body=""
                var oversized=false
                let collect:Delta = { part,_ in
                    guard !oversized,body.utf8.count+part.utf8.count <= InkDocument.byteLimit else {
                        oversized=true
                        return
                    }
                    body+=part
                }
                if injected {
                    calls=1
                    _=try await respond(route?.context ?? profile,trial,collect)
                } else if let route,route.custom != nil {
                    // The adapter owns local vs paid accounting and the
                    // subscription route. Never fall back to the API.
                    calls=1
                    body=try await route.compatible(trial,delta:nil)
                } else {
                    guard let route else {throw WindowPlanError.localOnly}
                    let vault=CredentialVault(profile:route.owner)
                    let state=await vault.state()
                    try checkScope()
                    switch state {
                    case .empty:throw CredentialIssue.missing
                    case .locked:throw CredentialIssue.locked
                    case .unavailable:throw CredentialIssue.unavailable
                    case .present:break
                    }
                    try AgentBudget.shared.reserve()
                    calls=1
                    MicTrace.shared.event("model_dispatch")
                    // One reserved call covers exactly one network attempt.
                    _=try await vault.trial(trial,allowRetry:false,delta:collect)
                }
                try await waitForDrawing(id)
                try checkScope()
                guard !oversized else {throw InkDecodingError.malformed}
                let overlay=try InkDocument.decode(body,solid:solid,standalone:true)
                let scene=try base?.adding(overlay) ?? overlay
                cancelTimer()
                drawBasic(scene,store:store,target:target,generated:id)
            } catch {
                guard generation==id,!Task.isCancelled else {return}
                cancelTimer()
                drawing=false
                mode = .draft
                let limited=(error as? AgentFailure) == .limit
                if limited {calls=0}
                activity.finish(id,.failed,calls:calls)
                releaseFailedDraft(request)
                if limited {notice="Call limit reached"}
                else if (error as? WindowPlanError) == .revised {notice="Drawing cancelled because the request or destination changed."}
                else {notice=(error as? LocalizedError)?.errorDescription ?? "Drawing unavailable."}
                onTaskEnd(false,0,calls)
                cue(.error("Drawing unavailable"))
                relayout()
                resumeConversation(store)
            }
        }
    }

    private func paint(_ scene:InkScene,preferences:SettingsStore) {
        answer = scene.summary
        guard let display,canRecord() else { return }
        onScreen = true
        displayInk.show(scene,on:display,animated:preferences.enabled("motionFX"))
    }
    private func localDrawing(_ intent:InkIntent,preferences:SettingsStore) {
        if intent != .face {refreshContext(hub?.route.context ?? preferences.profile)}
        switch intent {
        case .basic(let shape,let color):
            drawBasic(.basic(shape,color),store:preferences,target:drawingRecipient())
            return
        case .cube:
            drawBasic(InkScene(marks:SolidInk.cube(),summary:"Wireframe cube",isotropic:true),
                      store:preferences,target:drawingRecipient())
            return
        case .sketch,.solid(false):
            generateDrawing(solid:intent == .solid(false),store:preferences)
            return
        case .face:break
        default:return
        }
        let id = UUID(), text = draft
        generation = id
        notice = "Drawing"; answer = ""; timing = ""; drawing = true
        expanded = false
        mode = .acting
        cue(.working)
        relayout()
        work = Task { [weak self] in
            guard let self,!Task.isCancelled,generation == id else { return }
            do {
                let snapshot = try await capture(display)
                try Task.checkCancellation()
                let scene = try await FaceInk.render(text,jpeg:snapshot)
                try await waitForDrawing(id)
                guard generation == id,!Task.isCancelled else { return }
                draft = ""; notice = ""; mode = .draft; drawing = false
                paint(scene,preferences:preferences)
                cue(.done)
                relayout()
                resumeConversation(preferences)
            } catch {
                guard generation == id,!Task.isCancelled else { return }
                drawing = false; mode = .draft; notice = error.localizedDescription
                releaseFailedDraft(text)
                writeOnDisplay(notice)
                cue(.error("Try again"))
                relayout()
                resumeConversation(preferences)
            }
        }
    }

    private struct ClipDisabled: LocalizedError {
        var errorDescription: String? {
            "“Dictate into draft” requires OpenAI. Use Voice while Local only is on."
        }
    }

    @ObservationIgnored private let hostedReplies=VoiceReplies()
    @ObservationIgnored private var fallbackPlayback:FallbackPlayback?
    private(set) var lastVoiceFallback:VoiceFallback?

    private func confirmAction(_ store:SettingsStore) {
        guard followUpMic == nil,store.enabled("effectSound") else {return}
        SelectionAudio.shared.play(.confirm,enabled:true)
    }

    private func endFallbackPlayback() {
        playbackSpeaker?.delegate=nil
        fallbackPlayback=nil
        lastVoiceFallback?.finish()
    }
    // A subscription authorizes planning only. Live API audio has its own
    // opt-in. A legacy clip preference never opts Codex users into billing.
    func permitsSpeechAPI(_ store:SettingsStore)->Bool {
        hub?.profiles.localOnly == false && hub?.owner==store.profile
    }
    func usesLiveAPI(_ store:SettingsStore)->Bool {
        store.value("speechInput")=="GPT Live" && permitsSpeechAPI(store)
    }
    func usesReplyAPI(_ store:SettingsStore)->Bool {
        permitsSpeechAPI(store) && (store.value("speechReply")=="Realtime API" ||
            (allowsHostedRequests && store.value("speechReply")=="OpenAI"))
    }
    private var activeClip:VoiceClipConsent?
    @ObservationIgnored private var draftTranscription:UUID?

    func stopVoiceReply() {
        hostedReplies.stop()
        endFallbackPlayback()
        playbackSpeaker?.stopSpeaking(at:.immediate)
    }

    private func replyRoute(_ store:SettingsStore) -> VoiceReplyRoute {
        VoiceReplyRoute.choose(enabled:store.enabled("spokenStatus"),choice:usesReplyAPI(store) ? "OpenAI":"On this Mac",
                               hosted:permitsSpeechAPI(store))
    }

    // A held follow-up owns a separate input. Its previews never set the
    // parent's speaking flag, and it queues words only after key release.
    var canSpeakVoiceReply:Bool {
        !speaking && upcoming.isEmpty && followUpMic == nil && heldKey == nil
    }

    private func speakVoiceReply(_ answer:String,store:SettingsStore) {
        guard canSpeakVoiceReply else {return}
        lastVoiceFallback=nil
        guard let line=VoiceReplyRoute.excerpt(answer) else {return}
        let profile=store.profile,turn=generation
        let route=replyRoute(store)
        guard route != .silent else {return}
        stopVoiceReply()
        if route == .mac {
            if let playSystemReply {playSystemReply(line);return}
            speaker.speak(AVSpeechUtterance(string:line))
            return
        }
        let options=RealtimeReplyOptions(store)
        hostedReplies.play(line,profile:profile,options:options,allowed:{ [weak self] in
            guard let self else {return false}
            return generation==turn && canSpeakVoiceReply && canRecord() &&
                usesReplyAPI(store) && store.profile==profile && store.enabled("spokenStatus") &&
                RealtimeReplyOptions(store) == options
        },fallback:{ [weak self] reason in
            guard let self else {return}
            let utterance=AVSpeechUtterance(string:line)
            fallbackPlayback=FallbackPlayback(utterance) { [weak self] started in
                guard let self else {return}
                if started {lastVoiceFallback=VoiceFallback(profile:profile,reason:reason)}
                else {endFallbackPlayback()}
            }
            speaker.delegate=fallbackPlayback
            speaker.speak(utterance)
        })
    }

    func usesHostedVoice(_ store:SettingsStore)->Bool {
        allowsHostedRequests && hub?.owner==store.profile && store.value("speechInput")=="OpenAI"
    }

    private func permitsClip(_ clip:VoiceClipConsent,_ store:SettingsStore)->Bool {
        clip.permits(owner:hub?.owner,current:store.profile,hosted:allowsHostedRequests,input:store.value("speechInput"))
    }

    var recordingHostedRequest:Bool {mode == .recording && activeClip?.automatic == true}

    /// Only the recording control and mic shortcut may submit a clip.
    /// Escape, timeout, loss of permission and general Stop always discard.
    func stopVoiceRecording(_ store:SettingsStore) {
        guard mode == .recording else {return}
        if recordingHostedRequest {finishVoice(store,ask:canAsk)}
        else {stop()}
    }

    // The bridge can retain this token across key down/up. A delayed key up
    // must never send a later recording or end a local listening session.
    func beginHostedVoiceHold(_ store:SettingsStore)->UUID? {
        guard usesHostedVoice(store),!busy,!preparingVoice,!autoAsk,canRecord(),canAsk else {return nil}
        voice(store)
        return preparingVoice ? generation : nil
    }

    func endHostedVoiceHold(_ store:SettingsStore,token:UUID) {
        guard token==generation else {return}
        if preparingVoice {stop();return}
        if recordingHostedRequest {finishVoice(store,ask:true)}
    }

    @ObservationIgnored private var recordingAllowsDirectInput=false
    static func permitsDirectStart(clip:Bool,hosted:Bool,spokenReplies:Bool)->Bool {
        !clip && !hosted && !spokenReplies
    }

    // No microphone tap or network request. A hover can refresh a decoder
    // that expired while the composer was left visible.
    func prepareVoiceInput(_ store:SettingsStore) {
        guard mayChangeVoiceInput,!usesHostedVoice(store),
              AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {return}
        let hosted=usesLiveAPI(store)
        VoiceRecorder.prepareStoppedInput(allowDirect:Self.permitsDirectStart(clip:false,hosted:hosted,
            spokenReplies:store.enabled("spokenStatus")))
        primeVoiceModels()
        if !hosted,LocalSpeechEngine.current(LiveSpeechLocale.preferred()) == .parakeet {
            SpeechStandby.shared.prewarm()
        }
    }
    private func primeVoiceModels() {
        Task(priority:.utility) {await SpeechAudience.shared.prepare()}
    }
    func voice(_ preferences: SettingsStore, clip explicitClip:Bool = false) {
        guard !checkingMicrophone else {showHint("Finish the microphone check first"); return}
        if !explicitClip,recordingHostedRequest {stopVoiceRecording(preferences);return}
        if autoAsk,!explicitClip,!preparingVoice,heldKey==nil,heldRelease==nil,followUpMic==nil,
           let liveInput,liveInput.store === preferences,liveInput.profile==preferences.profile,canRecord() {
            inputChange?.cancel()
            MicTrace.shared.event("microphone_muted")
            endListening(reason:"Microphone off",deviceFailed:false)
            return
        }
        if autoAsk || preparingVoice {stop();return}
        let clip=explicitClip || usesHostedVoice(preferences)
        let liveAPI = !clip && usesLiveAPI(preferences)
        let consent=VoiceClipConsent(profile:preferences.profile,automatic:!explicitClip)
        let waiting=waitForTurn != nil
        if !clip,!waiting {
            MicTrace.shared.begin(Capability.allCases.map{($0,access.inspect($0))},requireName:preferences.enabled("addressVoice"),liveAPI:liveAPI)
        }
        permissionNeeded = nil
        showOptions(false)
        guard !busy, !preparingVoice, followUpMic==nil, canRecord() else {
            MicTrace.shared.event("panel_unavailable");MicTrace.shared.end()
            return
        }
        stopVoiceReply()
        removeInk()
        connectionIssue = nil
        preparingVoice = true
        let id = UUID()
        generation = id
        work = Task { [weak self] in
            guard let self,generation==id,!Task.isCancelled else { return }
            defer {
                if generation == id {
                    preparingVoice = false
                    // Permission/visibility can change during opening. A
                    // declined hold must not keep the next key locked out.
                    if heldKey==id,mode == .draft {
                        heldKey=nil
                        releasedWhileOpening=false
                        held=HeldUtterance()
                        advanceHold()
                    }
                }
            }
            if clip,!permitsClip(consent,preferences) {
                fail(ClipDisabled(),id:id)
                return
            }
            if !clip {
                if !liveAPI, LocalSpeechEngine.current(LiveSpeechLocale.preferred()) == .parakeet,
                   !LocalSpeechEngine.installed {
                    voiceFailure("Open Settings → Voice to install Parakeet or choose Apple Speech.")
                    return
                }
                for item in [Capability.microphone,.accessibility,.screen,.monitoring,.posting] where access.inspect(item) != .authorized {
                    voiceFailure("Allow "+item.title+" to use the voice assistant.",permission:item)
                    return
                }
            }
            let action = await access.voiceAction()
            guard generation == id, !Task.isCancelled else { return }
            switch action {
            case .record: break
            case .ready:
                notice = "Microphone ready. Tap the mic to record."
                relayout()
                return
            case .review: microphoneAccess(); return
            case .busy: return
            }
            if liveAPI {
                let activeProfile=preferences.profile
                let state=await CredentialVault(profile:activeProfile).state()
                guard generation==id,!Task.isCancelled else {return}
                guard activeProfile==preferences.profile,usesLiveAPI(preferences) else {stop();return}
                guard state == .present else {
                    voiceFailure("GPT Live needs a separate OpenAI API key. Choose local speech in Voice or add a key.")
                    return
                }
            }
            if clip {
                guard permitsClip(consent,preferences) else {fail(ClipDisabled(),id:id);return}
                let state=await CredentialVault(profile:preferences.profile).state()
                guard generation==id,!Task.isCancelled else {return}
                guard permitsClip(consent,preferences) else {fail(ClipDisabled(),id:id);return}
                guard state == .present else {fail(CredentialIssue.missing,id:id);return}
            }
            guard generation == id, !Task.isCancelled, mode == .draft, canRecord() else { return }
            do {
                guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { microphoneAccess(); return }
                if !clip {
                    parkedDraft = draft; draft = ""
                    if !waiting && permitsOpenAI && hub?.pinned==nil && preferences.value("workMode")=="Foreground" {
                        let profile=preferences.profile
                        let channel = link(profile)
                        Task { [weak self] in
                            guard let self,self.permitsOpenAI,self.connection === channel,!Task.isCancelled,
                                  await CredentialVault(profile:profile).state() == .present,
                                  self.permitsOpenAI,self.connection === channel,!Task.isCancelled else {return}
                            try? await channel.warm()
                        }
                    }
                }
                MicTrace.shared.event("engine_start")
                let profile=preferences.profile
                let cloud:VoiceCaption.Hosted? = liveAPI ? .init(profile:profile,allowed:{ [weak self] in
                    guard let self else {return false}
                    return preferences.profile==profile && usesLiveAPI(preferences) && canRecord() &&
                        AVCaptureDevice.authorizationStatus(for:.audio) == .authorized
                }):nil
                let preparingCaption:VoiceCaption? = clip ? nil : VoiceCaption(locale:LiveSpeechLocale.preferred(),hosted:cloud)
                if !waiting,let preparingCaption {prepareOpeningCaption(preparingCaption)}
                if !clip {primeVoiceModels()}
                defer {releaseOpeningCaption(preparingCaption)}
                let uid = UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
                let direct=Self.permitsDirectStart(clip:clip,hosted:liveAPI,spokenReplies:preferences.enabled("spokenStatus"))
                let noAudio="No microphone audio. Check the input in Sound settings."
                var recovery=InputRecovery()
                var recorder = try await VoiceRecorder.open(live:!clip,preferred:uid,allowDirect:direct)
                guard generation==id,!Task.isCancelled,canRecord(),profile==preferences.profile else {
                    _=recorder.finish(keep:false)
                    return
                }
                // Stop must retire the tap synchronously, even during the wait.
                openingMic=recorder
                defer {if openingMic===recorder {openingMic=nil}}
                var liveSample=recorder.liveSample
                // Keep Starting visible until this input actually delivers PCM.
                // A held key or an explicit clip must never span two recorders.
                if await liveSample?.waitForFrames() != true {
                    let device=recorder.selectedDevice
                    _=recorder.finish(keep:false)
                    guard generation==id,!Task.isCancelled else {return}
                    guard !clip,heldKey==nil,let device,!device.isEmpty,canRecord(),profile==preferences.profile,
                          AVCaptureDevice.authorizationStatus(for:.audio) == .authorized,
                          recovery.retry() else {
                        voiceFailure(noAudio)
                        return
                    }
                    MicTrace.shared.event("input_retry")
                    recorder=try await VoiceRecorder.open(live:true,preferred:device,reconnecting:true,allowDirect:direct)
                    guard generation==id,!Task.isCancelled else {_=recorder.finish(keep:false);return}
                    openingMic=recorder
                    liveSample=recorder.liveSample
                    guard await liveSample?.waitForFrames() == true else {
                        _=recorder.finish(keep:false)
                        if generation==id,!Task.isCancelled {voiceFailure(noAudio)}
                        return
                    }
                }
                guard generation==id,!Task.isCancelled,canRecord(),profile==preferences.profile,
                      !(clip && releasedWhileOpening),
                      AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
                    _=recorder.finish(keep:false)
                    if generation==id {stop()}
                    return
                }
                capturedFollowUp = returnToTask != nil
                var buffered:VoicePacketBuffer?
                if waiting,let liveSample {
                    // Stage only this press's packets in the usual bounded
                    // buffer. Overflow rejects the whole turn. No second
                    // recognizer or release watchdog runs while we wait.
                    buffered=VoicePacketBuffer(liveSample)
                    // Signal the actual capture boundary, even if the
                    // previous decoder is still finishing mid-utterance.
                    if !releasedWhileOpening {LocalMedia.shared.cue(starting:true)}
                    preparingVoice=false
                    mode = .recording
                    await awaitTurn()
                    guard generation==id,!Task.isCancelled,canRecord(),profile==preferences.profile,
                          heldKey==id,held.target==hub?.pinned,!usesHostedVoice(preferences),!usesLiveAPI(preferences),
                          AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {
                        _=recorder.finish(keep:false)
                        if generation==id {stop()}
                        return
                    }
                    // A key released in the queue drains before the first
                    // live access poll. Recheck the original permissions here.
                    let permissions=Capability.allCases.map {($0,access.inspect($0))}
                    if let (missing,_)=permissions.first(where:{$0.1 != .authorized}) {
                        voiceFailure("Allow "+missing.title+" to use the voice assistant.",permission:missing)
                        return
                    }
                    MicTrace.shared.begin(permissions,requireName:preferences.enabled("addressVoice"))
                    if let preparingCaption {prepareOpeningCaption(preparingCaption)}
                }
                guard generation == id,!Task.isCancelled,canRecord(),profile==preferences.profile else {
                    _ = recorder.finish(keep:false)
                    if generation==id {stop()}
                    return
                }
                guard !clip || permitsClip(consent,preferences) else {
                    _=recorder.finish(keep:false)
                    fail(ClipDisabled(),id:id)
                    return
                }
                activeClip=clip ? consent : nil
                recordingAllowsDirectInput=direct
                preparingVoice = false
                inputTitle = recorder.inputTitle
                echoEnabled = recorder.echoEnabled
                if !clip,!waiting,heldKey != id,!releasedWhileOpening,let liveSample {
                    MicTrace.shared.event("input_setup_discard_ms",liveSample.beginListening())
                }
                if !waiting && !releasedWhileOpening {LocalMedia.shared.cue(starting:true)}
                openingMic=nil
                recording = recorder
                voiceTask = true
                actionSummary = ""
                autoAsk = !clip
                sessionStatus = "Listening"
                statusVisible = true
                mode = .recording
                cue(.listening)
                answer = ""; notice = ""; timing = ""
                relayout()
                if autoAsk {
                    guard let sample=liveSample else {stop();return}
                    releaseOpeningCaption(preparingCaption,attached:true)
                    openHandsFree(sample,store:preferences,prepared:preparingCaption,buffered:buffered,initialRecovery:recovery)
                    // The preceding capture already started reply preparation.
                    // A staged child must not start a second warm-up timer.
                    if !waiting {replyPreparation.prepare(replyRoute(preferences))}
                    if releasedWhileOpening,heldKey==id {
                        releasedWhileOpening=false
                        endOwnHold(preferences)
                    }
                    return
                }
                for _ in 0..<900 {
                    try await Task.sleep(for: .milliseconds(50))
                    guard generation == id, mode == .recording else { return }
                    guard canRecord() else { suspendVoice(); return }
                    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized {
                        stop()
                        notice = "Microphone access changed. Listening stopped."
                        cue(.error("Microphone off"))
                        relayout()
                        return
                    }
                    meter = recorder.level
                }
                // Never commit a live turn or upload a clip after a timeout.
                if generation == id {
                    stop()
                    notice = "Listening ended after 45 seconds."
                    cue(.error("Timed out"))
                    relayout()
                }
            } catch {
                MicTrace.shared.event("input_start_error",(error as NSError).code)
                fail(error,id:id)
            }
        }
    }
    func beginClipTranscription(ask:Bool) -> UUID {
        let id=UUID()
        generation=id
        draftTranscription=ask ? nil : id
        expanded=false
        mode = .transcribing
        return id
    }

    func finishVoice(_ preferences: SettingsStore, ask:Bool = false) {
        guard mode == .recording,let recording,handsFree == nil else {return}
        // Consume consent synchronously. A second click or key up is inert.
        guard canRecord(),!ask || canAsk,AVCaptureDevice.authorizationStatus(for:.audio) == .authorized,
              let consent=VoiceClipConsent.claim(&activeClip,owner:hub?.owner,current:preferences.profile,
                                                 hosted:allowsHostedRequests,input:preferences.value("speechInput"))
        else {stop();return}
        let bytes = recording.finish(keep:true)
        self.recording = nil
        autoAsk = false
        meter = 0
        work?.cancel()
        LocalMedia.shared.cue(starting:false)
        let id=beginClipTranscription(ask:ask)
        cue(.thinking)
        notice = "Transcribing"
        relayout()
        let model = preferences.value("transcribe")
        let profile = preferences.profile
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let start = DispatchTime.now().uptimeNanoseconds
                let words:String
                try Task.checkCancellation()
                guard generation==id,mode == .transcribing,canRecord(),permitsClip(consent,preferences) else {
                    throw ClipDisabled()
                }
                guard let bytes else {throw ComposerFailure.paused}
                words=try await CredentialVault(profile:profile).transcribe(bytes,model:model)
                guard generation==id,!Task.isCancelled,mode == .transcribing else {return}
                guard canRecord(),permitsClip(consent,preferences) else {stop();return}
                if ask,canAsk {
                    mode = .draft
                    if let returnToTask {returnToTask(words)}
                    else {finishHeldWords(words,store:preferences)}
                } else {
                    acceptTranscript(words,ask:false,preferences:preferences,start:start)
                }
            } catch { fail(error, id: id) }
        }
    }

    func acceptTranscript(_ words:String,ask:Bool,preferences:SettingsStore,start:UInt64) {
        guard mode == .transcribing else { return }
        if ask, canAsk, canRecord() {
            let end = words.lowercased().trimmingCharacters(in:.punctuationCharacters.union(.whitespacesAndNewlines))
            if ["stop listening","end voice","stop","cancel","hang up"].contains(end) { stop(); return }
            draft = words
            notice = ""
            mode = .draft
            voiceStartTime = start
            send(preferences)
            return
        }
        draft += (draft.isEmpty || draft.last?.isWhitespace == true ? "" : " ") + words
        notice = preferences.enabled("developer") && preferences.enabled("timings") ? "Transcribed in \((DispatchTime.now().uptimeNanoseconds - start)/1_000_000) ms" : "Review the text, then press Return"
        cue(.done)
        mode = .draft
        focusID += 1
        relayout()
    }

    static func contextForRepair(_ request:String,prior:String?)->String {
        let words=SpeechPhrase.terms(request)
        if let prior,words.count<=14,
           words.contains(where:{["it","that","this","same","again","instead","still"].contains($0)}) ||
           SpeechPhrase.shortAnswer(request) {
            return prior
        }
        return AgentContext.excerpt(request,bytes:12288)
    }

    private func fail(_ error: Error, id: UUID) {
        guard id == generation, !Task.isCancelled else { return }
        let audio = mode == .transcribing
        cancelStream()
        mode = .draft
        focusID += 1
        if let message = ActivityStatus.connection(error) {
            connectionIssue = message
            statusVisible = true
            let retryByVoice = audio || (voiceTask && draft.isEmpty)
            notice = retryByVoice ? message + ". Record again when connected." : message + ". Review your text and try again."
        } else if let error = error as? CredentialIssue {
            notice = error == .missing ? "Add your API key in Settings" : error.localizedDescription
        } else if let error = error as? ComposerFailure { notice = error.localizedDescription }
        else if let error = error as? InkDecodingError { notice = error.localizedDescription }
        else if let localized = error as? LocalizedError,let detail = localized.errorDescription { notice = detail }
        else { notice = "Couldn’t complete the request. Try again." }
        drawing = false
        writeOnDisplay(answer.isEmpty ? notice : answer + "\n" + notice)
        let reason = error is ClipDisabled ? "Clip disabled" :
            (error as? ComposerFailure)?.badge ?? (error is InkDecodingError ? "Drawing unavailable" : nil)
        cue(.error(connectionIssue ?? reason ?? (audio ? "Couldn’t hear you" : "Check request")))
        relayout()
    }
}
