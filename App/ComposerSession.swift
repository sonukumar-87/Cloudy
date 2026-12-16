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
        let maxWidth = max(120,min(650,size.width*0.59))
        let maxHeight = max(70,min(size.height*0.55,size.height-180))
        let font = NSFont.systemFont(ofSize:22,weight:.semibold)
        let chars = Array(firstOnly ? String(value.prefix(1450)) : value)
        var result:[String] = []
        var i = 0
        while i < chars.count {
            var low = i+1,high = min(chars.count,i+1450)
            while low < high {
                let end = (low+high+1)/2
                let bounds = (String(chars[i..<end]) as NSString).boundingRect(with:.init(width:maxWidth,height:100000),options:[.usesLineFragmentOrigin,.usesFontLeading],attributes:[.font:font])
                if bounds.height*1.24 <= maxHeight { low = end } else { high = end-1 }
            }
            if low < chars.count,let space = chars[(i+(low-i)/2)..<low].lastIndex(where:\.isWhitespace) { low = space+1 }
            result.append(String(chars[i..<low]))
            if firstOnly { break }
            i = low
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
    private(set) var voiceFocusTitle = "Listening for your first request"
    /// A one-shot choice in this composer, never a preference. A live
    /// switch is offered only after the current profile's saved voice loaded.
    enum VoiceSharing:Equatable {
        case off, next(UUID), owner(UUID), guest(UUID)
        func live(for profile:UUID)->Bool {self == .owner(profile) || self == .guest(profile)}
    }
    private(set) var voiceSharing:VoiceSharing = .off
    var settings: () -> Void = {}
    var agents: () -> Void = {}
    var hub:AgentHub?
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
    var mayChangeDestination:Bool {
        !busy && !preparingVoice && followUpMic == nil && !agentActive && pausedRequest==nil &&
        handoff==nil && upcoming.isEmpty && !autoAsk && hub?.pinnedTask==nil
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
        lastCompletedRequest=nil
        agentCursor.hide()
        speedTarget = nil
        clearSpeakerContext()
        dropLink()
        savedProgress=nil
        clearTray()
        if let hub {contextProfile=hub.route.context}
    }
    var permissions: () -> Void = {}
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
    private var generation = UUID()
    @ObservationIgnored private var work: Task<Void,Never>?
    typealias Delta = @MainActor @Sendable (String,Int) -> Void
    typealias Responder = @MainActor (UUID, TextTrial, @escaping Delta) async throws -> String?
    typealias Runner = @MainActor (LocalRequest) async throws -> MacActions.Result
    private let run:Runner?
    @ObservationIgnored var runInstant:((InstantCommand) async throws -> MacActions.Result)?
    private var lastCompletedRequest:String?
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
            lastCompletedRequest = nil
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
    func retryInput() {
        guard sessionStatus == "No mic signal",let uid=recording?.selectedDevice else {return}
        switchInput(uid,reconnect:true)
    }
    func switchInput(_ uid:String,reconnect:Bool=false) {
        guard let input = handsFree,autoAsk,!switchingInput else {return}
        switchingInput = true
        input.suspendInput()
        _ = recording?.finish(keep:false)
        recording = nil
        inputTitle = "Switching microphone…"
        sessionStatus = "Switching microphone"
        if reconnect {MicTrace.shared.event("input_retry")} else {MicTrace.shared.event("input_change")}
        inputChange = Task { [weak self,weak input] in
            guard let self,let input else {return}
            defer {if handsFree === input {switchingInput = false}}
            do {
                let next = try await VoiceRecorder.open(live:true,preferred:uid,reconnecting:reconnect)
                guard handsFree === input,autoAsk,let sample = next.liveSample else {
                    _ = next.finish(keep:false)
                    return
                }
                recording = next
                inputTitle = next.inputTitle
                echoEnabled = next.echoEnabled
                input.replaceInput(sample)
            } catch {
                guard !Task.isCancelled,handsFree === input else {return}
                MicTrace.shared.event("input_change_failed",(error as NSError).code)
                voiceFailure("Couldn’t switch microphones. Choose an available input in Settings.")
            }
        }
    }
    @ObservationIgnored private var handsFree:VoiceSession?
    private var speakerHandoffIdle:Bool {
        // hasOngoingTask includes pauses and the actual cancellation handoff.
        // A completed closingWork handle can outlive an ended session.
        !switchingInput && !hasOngoingTask && reviewPill == nil && upcoming.isEmpty
    }
    var canArmGuest:Bool {
        !busy && !autoAsk && !preparingVoice && handsFree == nil && speakerHandoffIdle
    }
    func setNextGuest(_ enabled:Bool,profile:UUID) {
        if enabled {
            guard canArmGuest else {return}
            voiceSharing = .next(profile)
        } else if voiceSharing == .next(profile) {voiceSharing = .off}
    }
    func canSwitchGuest(profile:UUID)->Bool {
        voiceSharing.live(for:profile) && mode == .recording && autoAsk && !preparingVoice &&
        speakerHandoffIdle && draft.isEmpty && handsFree != nil
    }
    @discardableResult func setLiveGuest(_ enabled:Bool,profile:UUID)->Bool {
        guard canSwitchGuest(profile:profile),let input=handsFree,
              input.setGuest(enabled),handsFree === input else {return false}
        clearSpeakerContext()
        voiceSharing=enabled ? .guest(profile) : .owner(profile)
        return true
    }
    /// A speaker change is a conversation boundary, not a task cancellation.
    /// Never give the next speaker a dangling clause, implicit “again”, or
    /// the previous speaker's follow-up context. Leave the parked draft alone.
    private func clearSpeakerContext() {
        brokenClause=nil
        clearPhrase()
        pendingQuestion=false
        unresolvedGoal=nil
        lastVoiceTime=nil
        lastVoiceInput=nil
        lastSpokenRequest=nil
        lastCompletedRequest=nil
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
    @ObservationIgnored private let speaker = AVSpeechSynthesizer()
    @ObservationIgnored private var replyPreparation = LocalReplyPreparation()
    private(set) var liveText = ""
    private struct SpokenTurn {
        var text:String
        let number:Int
        var interruption:String?
        var isDeferred = false
        var afterWindow:UUID?
    }
    private var upcoming:[SpokenTurn] = []
    var queuedSpeech:[String] { upcoming.map(\.text) }
    private var currentVoiceTurn:Int?
    private var nextToClarify:Int?
    private var redirectOrigin:(turn:Int, words:Set<String>, time:ContinuousClock.Instant)?
    private var preparingCheckpoint:AgentLoop.Checkpoint?
    private var findingWindow:UUID?
    private var windowPace:TaskPace?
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
            nextToClarify = nil
            signalControl("Cleared")
        }
    }
    /// One short hint can be shown over the existing activity pill. A
    /// rejected turn must not cancel an action or flood a busy desktop.
    @ObservationIgnored private var lastMissHint:ContinuousClock.Instant?
    @ObservationIgnored private var missHint:String?
    private func reportVoiceMiss(_ hint:String) {
        if heldKey == generation {held.reject(hint)}
        // Joining around an inaudible section changes the user's words.
        // Invalidate just this open clause, not the active task, a prior
        // clarification or the rest of the conversation.
        if let unfinished {
            // A split can happen immediately after an address or a polite
            // request. Those have no action word, but still own what follows.
            let lead=SpokenInstruction(unfinished).body.first
            let intro=lead == nil ? Array(SpeechPhrase.terms(unfinished).prefix(8)) : []
            brokenClause=(lead,intro,conversationNow().advanced(by:.milliseconds(2200)))
            clearPhrase()
            let retry="Missed part. Repeat the request."
            missHint=retry
            lastMissHint=conversationNow()
            signalControl(retry,for:.seconds(4))
            return
        }
        let now=conversationNow()
        if hasOngoingTask,let lastMissHint,lastMissHint.duration(to:now) < .seconds(6) {return}
        guard controlHint == nil || controlHint == missHint else {return}
        lastMissHint=now
        missHint=hint
        signalControl(hint,for:.milliseconds(1950))
    }
    private func signalControl(_ hint:String?,for duration:Duration = .milliseconds(1100)) {
        hintTimer?.cancel()
        controlHint = hint
        guard hint != nil else {return}
        hintTimer = Task { [weak self] in
            do {try await Task.sleep(for:duration)} catch {return}
            self?.controlHint = nil
        }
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
    private var lastVoiceTime:ContinuousClock.Instant?
    private var lastFragment:ContinuousClock.Instant?
    @ObservationIgnored var conversationNow:()->ContinuousClock.Instant = {.now}
    private static let followUpPeriod:Duration = .seconds(180)
    // A decoder can split the suffix of one turn into another final. After a
    // missing segment, allow the full retry, a new address or explicit stop
    // immediately. Never run an isolated suffix inside that short boundary.
    @ObservationIgnored private var brokenClause:(lead:String?,intro:[String],until:ContinuousClock.Instant)?
    private static let continueHint="Go on…"
    private func clearPhrase() {
        unfinished = nil
        lastFragment = nil
        liveText = ""
        if controlHint == Self.continueHint {signalControl(nil)}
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
        if let lastFragment,lastFragment.duration(to:clock) > Self.followUpPeriod {clearPhrase()}
        let continuing = unfinished != nil
        let fresh=lastFragment.map{$0.duration(to:clock) <= .seconds(12)} ?? false
        let awaitingAnswer = !agentActive && pausedRequest == nil && (pendingQuestion || answer.last == "?") &&
            (lastVoiceTime.map{$0.duration(to:clock) < Self.followUpPeriod} ?? false)
        let fragment=(continuing || awaitingAnswer) && SpeechPhrase.shortAnswer(text)
        return VoiceIntent.check(text,requireName:store.enabled("addressVoice") && !continuing,
                                 conversational:true,fragment:continuing || awaitingAnswer,
                                 background:background,joining:continuing && fresh || fragment,
                                 requestInContext:requestInContext,answering:awaitingAnswer,rejected:rejected)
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
            if let missHint,controlHint == missHint {signalControl(nil)}
            missHint=nil
            lastMissHint=nil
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
        case .cancel:cancelCurrent(store,clear:false)
        case .clear:cancelCurrent(store,clear:true)
        case .ignore:VoiceTimeline.mark(.rejected,turn)
        case .task(let words):ingest(words,turn:turn,store:store)
        }
    }
    private var hasOngoingTask:Bool {agentActive || mode == .acting || pausedRequest != nil || handoff != nil || hub?.controlledTask != nil}

    private func ingest(_ words:String,turn:Int,store:SettingsStore) {
        guard canRecord() else {return}
        let incoming = SpokenInstruction(words)
        // Explicitly addressing a new request marks a boundary even when
        // the last clause is recent. Unaddressed dictation stays literal.
        if unfinished != nil,incoming.addressed,!incoming.body.isEmpty {
            clearPhrase()
        }
        // Only a final may displace a dangling clause after a long silence.
        if let lastFragment,lastFragment.duration(to:conversationNow()) > .seconds(12),
           incoming.plan == .ordinary,incoming.direct,!SpeechPhrase.shortAnswer(words) {
            clearPhrase()
        }
        // Never swallow an interruption into an unrelated dangling clause.
        // A deliberate scheduling preface may itself span a breath.
        if let unfinished,hasOngoingTask,incoming.holdDuringSpeech {
            let pending = SpokenInstruction(unfinished)
            if case .later = pending.plan {} else if !(pending.correction && pending.body.isEmpty) &&
                !(pending.plan == .replace && incoming.plan == .clarify) {
                clearPhrase()
            }
        }
        let combined = SpeechPhrase.join(unfinished ?? "",words)
        let instruction = SpokenInstruction(combined)
        let plan = instruction.plan
        // A background job can continue while the user asks for another
        // action. Only explicit corrections or stop commands replace it.
        if !agentActive, pausedRequest==nil, hub?.pinned==nil, hub?.controlledTask != nil,
           let separate=instruction.parallelRequest {
            clearPhrase()
            lastVoiceTime=conversationNow()
            receiveSpokenTurn(separate,store:store,turn:turn)
            return
        }
        let incompleteLater:Bool
        if case .later(let task)=plan { incompleteLater = task.isEmpty || SpeechPhrase.unfinished(task) }
        else {incompleteLater=false}
        if (SpeechPhrase.unfinished(combined) || incompleteLater) && combined.utf8.count < 7800 {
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
        case .cancel:cancelCurrent(store,clear:false);return
        case .pause:
            if !agentActive,pausedRequest==nil,let job=hub?.controlledTask {job.setPaused(true);signalControl("Paused");return}
            if agentActive {pauseControl(reason:"Paused",source:.voice)}
            return
        case .resume:
            if !agentActive,pausedRequest==nil,let job=hub?.controlledTask {job.setPaused(false);signalControl("Resuming");return}
            if pausedRequest != nil {resumeControl(store);return}
            if hasOngoingTask {return}
        case .pace(let pace):
            guard hasOngoingTask else {signalControl("Listening");return}
            if findingWindow==generation {windowPace=pace}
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
            if hasOngoingTask {signalControl("Up next")}
            enqueue(SpokenTurn(text:task,number:turn,isDeferred:true),store:store)
            return
        case .replace:
            if !agentActive,pausedRequest==nil,let job=hub?.controlledTask {
                if hub?.pinned==nil {
                    // An automatic game is not a permanent pin. Leave that
                    // agent before resolving "close it and open ..." so the
                    // new request never targets whichever app the user opened.
                    let old=job.request,app=job.target.name.components(separatedBy:" · ").first ?? "unknown"
                    job.stop()
                    replaceTask(with:combined,turn:turn,store:store,previous:(old,app))
                } else {redirectWindow(combined,to:job)}
                return
            }
            if hasOngoingTask {
                replaceTask(with:combined,turn:turn,store:store)
                return
            }
        case .clarify:
            if recent,let last = nextToClarify,let index = upcoming.lastIndex(where:{$0.number == last}) {
                upcoming[index].text = SpeechPhrase.join(upcoming[index].text,combined)
                MicTrace.shared.event("queued_continuation",turn)
                return
            }
            if !agentActive,pausedRequest==nil,let job=hub?.controlledTask {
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
        guard instruction.plan == .ordinary, !instruction.body.isEmpty, instruction.direct || contextual,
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
    func cancelOne(_ store:SettingsStore) {cancelCurrent(store,clear:false)}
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
    private(set) var followUpMic:ComposerSession?
    @ObservationIgnored private var returnToTask:((String)->Void)?
    @ObservationIgnored private var followUpWatch:Task<Void,Never>?
    var acceptingHold:Bool {
        !preparingVoice && heldKey == nil && followUpMic == nil &&
        (autoAsk || hasOngoingTask || (!busy && canAsk))
    }
    /// Reuse the actual hold-to-talk flow during a foreground action without
    /// taking ownership of its work handle, generation, draft or checkpoint.
    /// The capture has no dispatch authority. It returns one utterance to the
    /// controller that still owns the conversation, even if the work finished
    /// or a background window became available during the hold.
    private func captureFollowUp(_ store:SettingsStore) {
        guard returnToTask == nil,reviewPill==nil else {return}
        let mic=ComposerSession()
        let profile=store.profile,route=hub?.route.context
        mic.hub=hub
        mic.canRecord={ [weak self] in
            guard let self else {return false}
            return store.profile==profile && self.hub?.route.context==route && self.canRecord()
        }
        mic.microphoneAccess=microphoneAccess
        mic.returnToTask = { [weak self,weak mic] words in
            guard let self,let mic,self.followUpMic===mic,mic.canRecord() else {return}
            self.releaseFollowUp()
            self.finishHeldWords(words,store:store)
        }
        followUpMic=mic
        stopVoiceReply()
        mic.beginHeldSpeech(store)
        watchFollowUp(mic)
        relayout()
    }
    private func watchFollowUp(_ mic:ComposerSession) {
        followUpWatch?.cancel()
        followUpWatch=Task { [weak self,weak mic] in
            guard let mic else {return}
            await mic.waitForTask()
            guard !Task.isCancelled,let self,followUpMic===mic,!mic.preparingVoice,
                  mic.mode != .recording && mic.mode != .transcribing else {return}
            let message=mic.notice.isEmpty ? "Hold again to speak" : mic.notice
            releaseFollowUp()
            signalControl(message,for:.seconds(3))
            if !busy {notice=message}
            relayout()
        }
    }
    private func releaseFollowUp() {
        followUpWatch?.cancel()
        followUpWatch=nil
        followUpMic?.returnToTask=nil
        followUpMic=nil
    }
    private func finishHeldWords(_ words:String,store:SettingsStore) {
        heldTurn+=1
        acceptLocalFinal(words,turn:heldTurn,store:store,accepted:.task(words))
        if unfinished != nil,!autoAsk,!busy {
            notice="Keep going. Hold the shortcut again to finish your request."
        }
        relayout()
    }
    @ObservationIgnored private var heldRelease:UUID?
    @ObservationIgnored private var openingMic:VoiceRecorder?
    @ObservationIgnored private var releasedWhileOpening=false
    @ObservationIgnored private var heldTurn=0
    func beginHeldSpeech(_ store:SettingsStore) {
        guard acceptingHold,canRecord() else {return}
        if autoAsk {
            // A live session already owns this microphone. Never start a
            // second tap or discard the turn in progress on key-up.
            if handsFree != nil {signalControl("Listening")}
            return
        }
        if hasOngoingTask && (busy || pausedRequest != nil || !canAsk) {
            captureFollowUp(store)
            return
        }
        guard !busy,canAsk else {return}
        voice(store)
        guard preparingVoice else {return}
        heldKey=generation
        held=HeldUtterance()
    }
    func endHeldSpeech(_ store:SettingsStore) {
        if let mic=followUpMic {
            mic.endHeldSpeech(store)
            if followUpMic===mic {watchFollowUp(mic)}
            return
        }
        guard let token=heldKey,heldRelease==nil else {return}
        guard generation==token else {heldKey=nil;held=HeldUtterance();return}
        if preparingVoice {
            // The recorder can already have a full phrase while speaker
            // identification is loading. Freeze that queue at key-up.
            if let openingMic {
                releasedWhileOpening=true
                _=openingMic.finish(keep:false,reuse:true,drainLive:true)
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
        mode = .transcribing
        meter=0
        cue(.thinking)
        relayout()
        let profile=store.profile
        work=Task { [weak self,weak input] in
            guard let self,let input,handsFree === input,generation==token else {return}
            let watchdog=Task { [weak self] in
                try? await Task.sleep(for:.seconds(6))
                guard !Task.isCancelled,let self,heldRelease==token else {return}
                voiceFailure("Dictation didn’t finish. Try holding the shortcut again.")
            }
            defer {watchdog.cancel()}
            do {
                try await input.drainHeldSpeech {
                    _=self.recording?.finish(keep:false,reuse:true)
                    self.recording=nil
                }
            } catch {
                if generation==token,!Task.isCancelled {voiceFailure("Couldn’t finish dictation. Try again.")}
                return
            }
            guard generation==token,!Task.isCancelled,handsFree === input else {return}
            let result=held
            held=HeldUtterance();heldKey=nil;heldRelease=nil
            unbindLiveVoice()
            speaking=false;liveText="";parkedDraft=nil
            LocalMedia.shared.cue(starting:false)
            MicTrace.shared.end()
            guard profile==store.profile,canRecord(),canAsk else {stop();return}
            // Capture is already detached. Stopping the entire conversation
            // here used to erase a pending question on a recoverable miss.
            mode = .draft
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
    private func cancelStream() {
        let mic=followUpMic
        releaseFollowUp()
        mic?.stop()
        heldKey=nil;heldRelease=nil;held=HeldUtterance()
        _=openingMic?.finish(keep:false)
        openingMic=nil;releasedWhileOpening=false
        let active = autoAsk
        cancelTimer()
        pausedRequest = nil
        savedProgress = nil
        spentSteps = 0
        remaining = nil
        brokenClause=nil
        clearPhrase()
        lastVoiceTime = nil
        pendingQuestion=false
        unresolvedGoal=nil
        handoff?.cancel()
        handoff = nil
        dropLink()
        inputChange?.cancel()
        inputChange = nil
        switchingInput = false
        unbindLiveVoice()
        speaking = false
        liveText = ""
        activeClip=nil
        stopVoiceReply()
        upcoming.removeAll()
        redirectOrigin = nil
        nextToClarify = nil
        currentVoiceTurn = nil
        speechHoldOwner = nil
        preparingCheckpoint = nil
        signalControl(nil)
        if let recording {
            _ = recording.finish(keep:false,reuse:active)
            self.recording = nil
        }
        if let parkedDraft { draft = parkedDraft; self.parkedDraft = nil }
        if active { LocalMedia.shared.cue(starting:false) }
        MicTrace.shared.end()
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
        if pausedRequest != nil && ["resume","continue","resume task","continue task","cloudy resume","cloudy, resume"].contains(phrase) {
            resumeControl(store)
            return
        }
        enqueue(SpokenTurn(text:text,number:turn),store:store)
    }
    private func enqueue(_ incoming:SpokenTurn,store:SettingsStore) {
        MicTrace.shared.event(incoming.isDeferred ? "defer_request" : "enqueue",upcoming.count+1)
        var scheduled=incoming
        if incoming.isDeferred && !agentActive && mode != .acting {
            scheduled.afterWindow=hub?.controlledTask?.id
        }
        upcoming.append(scheduled)
        nextToClarify = incoming.number
        drainSpokenQueue(store)
    }
    private func cancelCurrent(_ store:SettingsStore,clear:Bool,redirecting:Bool = false) {
        if clear {hub?.shutdown()} else if !redirecting && !agentActive && mode != .acting && pausedRequest==nil {hub?.controlledTask?.stop()}
        clearPhrase()
        let interruptedWork = (agentActive || mode == .acting ? work : nil) ?? closingWork
        closingWork = nil
        preparingCheckpoint = nil
        if !redirecting {
            brokenClause=nil
            pendingQuestion=false
            unresolvedGoal=nil
            lastVoiceTime=nil
            lastSpokenRequest=nil
            lastVoiceInput=nil
            lastCompletedRequest=nil
            if clear {recentResults.removeAll();guideHistory.removeAll()}
            redirectOrigin = nil
            upcoming.removeAll { clear || $0.interruption != nil }
            nextToClarify = nil
            signalControl("Stopped")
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
        activeLoop?.stop()
        activeLoop = nil
        agentActive = false
        work?.cancel()
        work = nil
        draft = ""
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
    private func drainSpokenQueue(_ store:SettingsStore) {
        guard handoff == nil,pausedRequest == nil,!upcoming.isEmpty,!agentActive,canRecord(),draft.isEmpty,
              mode == .draft || mode == .recording || mode == .transcribing else { return }
        // "After this" belongs to a specific job. It must not block the next
        // unrelated instruction or wait for a different, newer window.
        let live = Set(hub?.tasks.filter(\.active).map(\.id) ?? [])
        guard let ready=upcoming.firstIndex(where: { turn in
            guard let job=turn.afterWindow else {return true}
            return !live.contains(job)
        }) else {return}
        let next = upcoming.remove(at:ready)
        let words = next.text
        let turn = next.number
        currentVoiceTurn = turn
        if redirectOrigin?.turn != turn {redirectOrigin = nil}
        if let context = next.interruption {
            var cp = AgentLoop.Checkpoint()
            cp.interruptedContext = context
            savedProgress = cp
        }
        if let prior = lastVoiceInput,prior != words {lastSpokenRequest = prior}
        lastVoiceInput = words
        #if CLOUDY_MEASURE
        measureTurn(turn)
        #endif
        VoiceTimeline.mark(.taskStart,turn)
        onTaskStart()
        mode = .transcribing
        acceptTranscript(words,ask:true,preferences:store,start:DispatchTime.now().uptimeNanoseconds)
    }
    private func resumeConversation(_ store:SettingsStore) {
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
        relayout()
    }
    #if CLOUDY_MEASURE
    @ObservationIgnored var measureTurn:(Int)->Void = {_ in}
    @ObservationIgnored var measureCancel:()->Void = {}
    @ObservationIgnored var measureGuard:(DesktopCommand,AgentFrame)throws->Void = {_,_ in}
    var measuringSpeech:Bool {speaker.isSpeaking}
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
    func connectVoicePolicy(_ input:VoiceSession,store:SettingsStore) {
        input.onEmptyResult = { [weak self] in
            self?.reportVoiceMiss("Didn’t catch that")
        }
        input.onFocusMiss = { [weak self] reason in
            guard let self else {return}
            switch reason {
            case .otherSpeaker: self.reportVoiceMiss("Voice didn’t match")
            case .multipleSpeakers: self.reportVoiceMiss("Voices overlapped")
            case .unclearSpeaker: self.reportVoiceMiss("Couldn’t hear clearly")
            default: break
            }
        }
        input.onMiss = { [weak self] in
            self?.reportVoiceMiss("For me? Say “Cloudy”")
        }
        input.reception = { [weak self,weak input] text,background in
            guard let self else {return .init(accept:false,hold:false)}
            if self.heldKey == self.generation {return .init(accept:true,hold:false)}
            var reason:VoiceIntent.Rejection?
            let contextual=input?.requestInContext == true
            let directive = self.directive(text,store:store,background:background,requestInContext:contextual) {reason=$0}
            let instruction = SpokenInstruction(text)
            let updatingWindow=self.hub?.pinnedTask != nil && instruction.plan == .ordinary && instruction.direct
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
    func bindLiveVoice(_ input:VoiceSession,store:SettingsStore,reference:VoiceReference?) {
        let profile=store.profile
        refreshContext(hub?.route.context ?? profile)
        // Work can start between arming the preference row and opening
        // the mic. Recheck at use time, including a paused typed task.
        let guest=voiceSharing == .next(profile) && reference?.enrolled == true && speakerHandoffIdle
        voiceSharing=reference?.enrolled == true ? (guest ? .guest(profile) : .owner(profile)) : .off
        if guest {clearSpeakerContext()}
        autoAsk=true
        input.explicitlyAddressed = heldKey == generation
        handsFree = input
        connectVoicePolicy(input,store:store)
        input.focusChanged = { [weak self] title in self?.voiceFocusTitle=title }
        input.configureFocus(reference,guest:guest)
        input.onDisplay = { [weak self] status,text,hearing in
            guard let self else { return }
            if sessionStatus != status { sessionStatus = status }
            let visible = unfinished.map { prior in
                text.isEmpty ? prior+" …" : SpeechPhrase.join(prior,text)
            } ?? text
            if liveText != visible { liveText = visible }
            if speaking != hearing { speaking = hearing }
        }
    }
    func unbindLiveVoice() {
        if case .guest = voiceSharing {clearSpeakerContext()}
        if handsFree != nil || preparingVoice {voiceSharing = .off}
        if let missHint,controlHint==missHint {signalControl(nil)}
        lastMissHint=nil
        missHint=nil
        recognitionTitle="On this Mac"
        handsFree?.stop()
        handsFree=nil
        autoAsk=false
        voiceFocusTitle="Listening for your first request"
    }
    @discardableResult private func openHandsFree(_ sample:VoiceSample,store:SettingsStore,prepared:VoiceCaption? = nil,reference:VoiceReference? = nil,generated:Bool = false,
            expected:@escaping (String)->Bool = {_ in true},allowed:@escaping (String)->Bool = {_ in true}) -> VoiceSession {
        let profile = store.profile
        let input = VoiceSession()
        bindLiveVoice(input,store:store,reference:reference)
        // Report the decoder attached to this session, even if the user
        // subsequently switches the preference for the next session.
        if prepared?.hosted != nil {recognitionTitle="GPT Live"}
        else if let engine=prepared?.engine {recognitionTitle = engine == .parakeet ? "Parakeet v3" : "Mac dictation"}
        // A dropped input tap must not end a long desktop task. Reopen only
        // this same mic once per outage and retire its old decoder first.
        var lastReconnect:ContinuousClock.Instant?
        input.onCaptureStall = { [weak self,weak input] in
            guard let self,let input,handsFree === input,!generated,autoAsk,
                  !switchingInput,heldKey==nil,heldRelease==nil,
                  canRecord(),store.profile==profile,let uid=recording?.selectedDevice,
                  AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {return false}
            let now=ContinuousClock.now
            if let lastReconnect,lastReconnect.duration(to:now) < .seconds(15) {return false}
            lastReconnect=now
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
        input.onError = { [weak self] reason in
            if reason.contains("permission") || reason.contains("access") {MicTrace.shared.event("voice_access_error")}
            else {MicTrace.shared.event("voice_error")}
            guard let self else { return }
            let missing = [Capability.microphone,.accessibility,.screen].first { access.inspect($0) != .authorized }
            voiceFailure(missing.map { "Allow "+$0.title+" to start voice." } ?? reason,permission:missing)
        }
        input.meter = { [weak self] in self?.meter = $0 }
        var nextCheck = ContinuousClock.now
        input.start(sample:sample,prepared:prepared) { [weak self] in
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
    func suspendVoice() {
        if agentActive { stop(); return }
        lastChrome = nil
        cancelStream()
        if onScreen && !busy { clearTray() }
        else { removeInk() }
        if preparingVoice || mode == .recording || mode == .capturing || mode == .transcribing { stop() }
    }
    func stop() {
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
        let id = UUID(), target = screenID(display)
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
                notice = error.localizedDescription
                cue(.error("Check screen access"))
                writeOnDisplay(notice)
                relayout()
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
                cue(result.problem ? .missing : .done)
                if !result.problem {
                    if let pid = result.chromePID, pid > 0 {
                        lastChrome = (pid,.now.advanced(by:.seconds(90)))
                    }
                    if draft == original { draft = "" }
                    actionSummary = result.title
                    SelectionAudio.shared.play(.confirm,enabled:preferences.enabled("effectSound"))
                }
                answer = result.title
                expanded = result.problem
                if let hint { paint(hint,preferences:preferences) }
                else if result.problem { writeOnDisplay(result.title) }
                statusVisible = true
                relayout()
                if !result.problem { resumeConversation(preferences) }
            } catch {
                guard let self, generation == id, !Task.isCancelled else { return }
                mode = .draft
                notice = ActivityStatus.connection(error) ?? (error as? ComposerFailure)?.localizedDescription ?? "Couldn’t open that. Check the app or browser."
                cue(.error((error as? ComposerFailure)?.badge ?? "Couldn’t open"))
                writeOnDisplay(notice)
                relayout()
            }
        }
    }

    private func instant(_ command:InstantCommand,store:SettingsStore,start:UInt64) {
        let id = UUID(), original = draft
        generation = id
        timeTask(id,store)
        mode = .acting
        statusVisible = true
        answer = "";timing = "";notice = "Working"
        cue(.working)
        yieldFocus()
        relayout()
        work = Task { [weak self] in
            guard let self, generation == id,!Task.isCancelled else { return }
            do {
                let result:MacActions.Result
                if let runInstant {result = try await runInstant(command)}
                else if let run,case .open(let name) = command {result = try await run(.app(name))}
                else {result = try await command.run(allowBrowserActivation:store.value("workMode")=="Foreground")}
                guard generation == id,!Task.isCancelled else { return }
                onStep(1,0,Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000))
                if case .shortcut = command {MicTrace.shared.event("shortcut_sent",result.problem ? 0 : 1)}
                MicTrace.shared.event("instant_done",result.problem ? 0 : 1)
                onTaskEnd(!result.problem,0,0)
                timing = "Local · \((DispatchTime.now().uptimeNanoseconds-start)/1_000_000) ms"
                if let pid = result.chromePID {lastChrome = (pid,.now.advanced(by:.seconds(90)))}
                if !result.problem {lastCompletedRequest = original}
                if voiceTask {lastSpokenRequest = original}
                remember(original,result.title)
                actionSummary = result.title
                answer = result.title
                notice = ""
                cue(result.problem ? .error("Check action") : .done)
                if !autoAsk {SelectionAudio.shared.play(.confirm,enabled:store.enabled("effectSound"))}
            } catch InstantCommand.Fallback.needsAgent {
                // Only available before any key was sent. Never replay a
                // shortcut if the target changed during dispatch.
                guard generation==id,!Task.isCancelled,draft==original else {return}
                MicTrace.shared.event("shortcut_needs_screen")
                startAgent(store,start:start)
                return
            } catch {
                guard generation == id,!Task.isCancelled else { return }
                if let failure=error as? DesktopInputFailure.AtLine {MicTrace.shared.inputFailure(failure.reason,kind:.press)}
                else if let failure=error as? DesktopInputFailure {MicTrace.shared.inputFailure(failure,kind:.press)}
                onTaskEnd(false,0,0)
                notice = (error as? LocalizedError)?.errorDescription ?? "Couldn’t complete the shortcut."
                writeOnDisplay(notice)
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
            signalControl("Done")
        } else {
            reportWindowIssue(job.status)
        }
    }
    private func reportWindowIssue(_ message:String) {
        guard !agentActive else {return}
        notice=message
        signalControl(message,for:.seconds(4))
        if autoAsk {writeOnDisplay(message)}
        relayout()
    }
    private func background(_ request:WindowDispatch,hub:AgentHub,store:SettingsStore) {
        let token=UUID(),goal=draft,profile=hub.profiles.selectedID
        generation=token
        findingWindow=token
        windowPace=nil
        mode = .acting
        notice="Finding window"
        answer="";timing=""
        relayout()
        work=Task { [weak self,weak hub] in
            guard let self,let hub else {return}
            do {
                defer {
                    if findingWindow==token {findingWindow=nil;windowPace=nil}
                }
                _ = try hub.checkedRoute(using:profile)
                let target=try await hub.findTarget(request)
                try Task.checkCancellation()
                guard generation==token else {return}
                guard hub.owner==store.profile,hub.profiles.selectedID==profile,hub.pinned==nil else {throw WindowPlanError.revised}
                let job=try hub.submitAutomatic(goal,to:target)
                if let windowPace {job.setPace(windowPace)}
                for i in upcoming.indices where upcoming[i].isDeferred && upcoming[i].afterWindow==nil {
                    upcoming[i].afterWindow=job.id
                }
                signalControl("Background · "+(target.name.components(separatedBy:" · ").first ?? "Window"))
                lastSpokenRequest=goal
                savedProgress=nil
                draft="";notice=""
                Task { [weak self,weak hub] in
                    await job.waitUntilDone()
                    guard let self,let hub,hub.tasks.contains(where:{$0 === job}) else {return}
                    MicTrace.shared.event(job.complete ? "background_done":"background_ended",job.steps)
                    self.onTaskEnd(job.complete,job.steps,job.calls)
                    if hub.latestAutomatic===job,self.generation==token,self.hub===hub {
                        self.showWindowResult(job,store:store)
                    }
                    if self.canRecord() && !self.queuedSpeech.isEmpty {self.drainSpokenQueue(store)}
                }
            } catch {
                guard generation==token,!Task.isCancelled else {return}
                notice=(error as? WindowDispatch.Failure)?.errorDescription ?? WindowAgent.reason(error)
                reportWindowIssue(notice)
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
                onTaskEnd(true,0,1)
            } catch {
                guard generation==id,!Task.isCancelled else {return}
                notice=WindowAgent.reason(error)
                cue(.error("Guide paused"))
                onTaskEnd(false,0,0)
            }
            draft=""
            mode = .draft
            resumeConversation(store)
            relayout()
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
                    let job=try hub.submit(command,to:target,using:hub.profiles.selectedID)
                    signalControl("Working in background")
                    Task { [weak self,weak hub] in
                        await job.waitUntilDone()
                        guard let self,let hub,hub.pinned==target,hub.tasks.contains(where:{$0.id==job.id}) else {return}
                        self.onTaskEnd(job.complete,job.steps,job.calls)
                        self.showWindowResult(job,store:preferences)
                        if self.canRecord() && !self.queuedSpeech.isEmpty {self.drainSpokenQueue(preferences)}
                    }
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
        if let hub,let request=WindowDispatch(draft) {
            background(request,hub:hub,store:preferences)
            return
        }
        var quick = InstantCommand.parse(draft)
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
        if quick == .again, pendingQuestion || unresolvedGoal != nil {
            // Ask the planner about the unfinished task with its context,
            // never replay an unrelated successful shortcut.
            quick=nil
        }
        if quick == .again, let lastCompletedRequest {
            draft = lastCompletedRequest
            quick = InstantCommand.parse(draft)
        }
        // A named inactive browser in Automatic can create a tab via
        // its own menu without activating it or redirecting the user's keys.
        if case .shortcut(.newTab,target:.some)=quick,let hub,
           preferences.value("workMode")=="Foreground",injectedWorld==nil,runInstant==nil,
           let request=WindowDispatch(draft,automatic:true),
           let scope=request.independent(in:hub.runningApps(),front:hub.foregroundPID(),browserTab:true) {
            background(scope,hub:hub,store:preferences)
            return
        }
        if let quick, quick != .again {
            pendingQuestion=false
            unresolvedGoal=nil
            instant(quick,store:preferences,start:start)
            return
        }
        if preferences.enabled("localFast") && autoAsk && savedProgress == nil,display != nil,
           let intent=InkIntent.parse(draft),case let .basic(shape,color)=intent {
            let request=draft
            draft="";notice="";timing=""
            paint(.basic(shape,color),preferences:preferences)
            pendingQuestion=false
            unresolvedGoal=nil
            onTaskEnd(true,0,0)
            cue(.done)
            lastSpokenRequest=request
            lastCompletedRequest=request
            remember(request,"Drawn on screen")
            resumeConversation(preferences)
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
                case let .basic(shape,color):
                    draft = ""; notice = ""; timing = ""
                    paint(.basic(shape,color),preferences:preferences)
                    cue(.done)
                    resumeConversation(preferences)
                    return
                case .face,.cube:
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
            } else if let action = LocalRequest.parse(draft,recentChrome:chromePID != nil) {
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

    private func startAgent(_ store:SettingsStore,start:UInt64) {
        // The persisted desktop mode is Automatic. Resolve a qualified
        // independent app before starting any desktop input monitor.
        if let hub,store.value("workMode")=="Foreground",injectedWorld==nil,
           savedProgress==nil,let request=WindowDispatch(draft,automatic:true),
           let scoped=request.independent(in:hub.runningApps(),front:hub.foregroundPID()) {
            background(scoped,hub:hub,store:store)
            return
        }
        // Never turn a failed explicit window lookup into desktop control.
        if let hub,store.value("workMode")=="Background",injectedWorld==nil {
            if let request=WindowDispatch(draft,automatic:true) {
                background(request,hub:hub,store:store)
            } else {
                mode = .draft
                notice="Name the app or choose Automatic in Settings → General."
                if voiceTask {draft="";resumeConversation(store)}
                relayout()
            }
            return
        }
        let route=hub?.route
        refreshContext(route?.context ?? store.profile)
        let id = UUID(), original = draft, spoken = voiceTask
        let unfinishedContext=unresolvedGoal
        pendingQuestion=false
        preparingCheckpoint = savedProgress
        savedProgress = nil
        let previousWork = closingWork
        closingWork = nil
        generation = id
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
                    guard generation == id, canRecord() else { throw AgentFailure.inactive }
                    agentInk.speedMultiplier = Double(store.value("drawSpeed")) ?? 4
                    agentInk.smoothing = Double(store.value("smoothing")) ?? 1
                    let desktop = AgentDesktop(settings:store,ink:agentInk,marker:agentCursor) { [weak self] in
                        guard let self, self.generation == id else { return }
                        if self.reviewPill != nil {self.cancelOne(store)} else {self.pauseControl(source:.takeover)}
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
                                          retention:Int(store.value("retention")) ?? 30)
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
                if result.completed {lastCompletedRequest = completed}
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
                onTaskEnd(result.completed,result.steps,result.calls)
                if let checked = result.verification { timing += " · " + checked }
                mode = .draft; notice = ""
                if result.drew && agentInk.visible {
                    onScreen = true
                    if result.answer.count > 36 || result.answer.hasSuffix("?") {
                        writeOnDisplay(result.answer)
                    }
                } else if spoken && handsFree != nil && !result.operations.isEmpty &&
                            result.answer.count <= 32 && !result.answer.hasSuffix("?") {
                    signalControl(result.answer)
                } else { writeOnDisplay(result.answer) }
                if result.completed {cue(.done)}
                else if result.outcome == .blocked {cue(.error("Check result"))}
                else {cue(handsFree == nil ? nil : .listening)}
                if handsFree == nil {
                    if result.completed { SelectionAudio.shared.play(.confirm,enabled:store.enabled("effectSound")) }
                }
                if (spoken || handsFree != nil),!speaking,queuedSpeech.isEmpty {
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
                onTaskEnd(false,activeLoop?.stepCount ?? 0,activeLoop?.callCount ?? 0)
                timing = activeLoop?.progress ?? ""
                activeLoop = nil
                agentActive = false
                if spoken, handsFree != nil || !queuedSpeech.isEmpty {
                    mode = .draft
                    draft = ""
                    let message = (error as? CredentialIssue) == .missing
                        ? "This task needs an API key in Settings. Local commands still work."
                        : (error as? LocalizedError)?.errorDescription ?? "Couldn’t complete this task."
                    writeOnDisplay(message)
                    resumeConversation(store)
                } else { fail(error,id:id) }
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
                let scene:InkScene
                if intent == .cube {
                    scene = InkScene(marks:SolidInk.cube(),summary:"Wireframe cube",isotropic:true)
                } else {
                    let snapshot = try await capture(display)
                    try Task.checkCancellation()
                    scene = try await FaceInk.render(text,jpeg:snapshot)
                }
                guard generation == id,!Task.isCancelled else { return }
                draft = ""; notice = ""; mode = .draft; drawing = false
                paint(scene,preferences:preferences)
                cue(.done)
                relayout()
                resumeConversation(preferences)
            } catch {
                guard generation == id,!Task.isCancelled else { return }
                drawing = false; mode = .draft; notice = error.localizedDescription
                writeOnDisplay(notice)
                cue(.error("Try again"))
                relayout()
            }
        }
    }

    private struct ClipDisabled: LocalizedError {
        var errorDescription: String? {
            "“Dictate into draft” requires OpenAI. Use Voice while Local only is on."
        }
    }

    @ObservationIgnored private let hostedReplies=VoiceReplies()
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

    func stopVoiceReply() {
        hostedReplies.stop()
        speaker.stopSpeaking(at:.immediate)
    }

    private func replyRoute(_ store:SettingsStore) -> VoiceReplyRoute {
        VoiceReplyRoute.choose(enabled:store.enabled("spokenStatus"),choice:usesReplyAPI(store) ? "OpenAI":"On this Mac",
                               hosted:permitsSpeechAPI(store))
    }

    private func speakVoiceReply(_ answer:String,store:SettingsStore) {
        guard let line=VoiceReplyRoute.excerpt(answer) else {return}
        let profile=store.profile,turn=generation
        let route=replyRoute(store)
        guard route != .silent else {return}
        stopVoiceReply()
        if route == .mac {
            speaker.speak(AVSpeechUtterance(string:line))
            return
        }
        hostedReplies.play(line,profile:profile,allowed:{ [weak self] in
            guard let self else {return false}
            return generation==turn && !speaking && queuedSpeech.isEmpty && canRecord() &&
                usesReplyAPI(store) && store.profile==profile && store.enabled("spokenStatus")
        },fallback:{ [weak self] in
            self?.speaker.speak(AVSpeechUtterance(string:line))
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

    func voice(_ preferences: SettingsStore, clip explicitClip:Bool = false) {
        if !explicitClip,recordingHostedRequest {stopVoiceRecording(preferences);return}
        if autoAsk || preparingVoice { stop(); return }
        let clip=explicitClip || usesHostedVoice(preferences)
        let liveAPI = !clip && usesLiveAPI(preferences)
        let consent=VoiceClipConsent(profile:preferences.profile,automatic:!explicitClip)
        if !clip {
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
            guard let self else { return }
            defer { if generation == id { preparingVoice = false } }
            if clip,!permitsClip(consent,preferences) {
                fail(ClipDisabled(),id:id)
                return
            }
            if !clip {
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
                    if permitsOpenAI && hub?.pinned==nil && preferences.value("workMode")=="Foreground" {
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
                var preparingCaption:VoiceCaption? = clip ? nil : VoiceCaption(locale:LiveSpeechLocale.preferred(),hosted:cloud)
                preparingCaption?.prepare()
                let focus:Task<VoiceReference?,Error>?=clip ? nil : Task {
                    async let prime:Void=VoiceEncoder.shared.prime()
                    async let audience:Void=SpeechAudience.shared.prepare()
                    let saved=try await VoiceReferenceStore.shared.load(profile)
                    _=try await (prime,audience)
                    return saved
                }
                defer {preparingCaption?.stop();focus?.cancel()}
                let uid = UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
                let recorder = try await VoiceRecorder.open(live:!clip,preferred:uid)
                let liveSample=recorder.liveSample
                if heldKey==id,!clip {openingMic=recorder}
                defer {if openingMic===recorder {openingMic=nil}}
                let reference:VoiceReference?
                do {reference=try await focus?.value}
                catch {
                    _=recorder.finish(keep:false)
                    guard generation==id,!Task.isCancelled else {return}
                    MicTrace.shared.event("speaker_setup_error")
                    voiceFailure(error is VoiceReferenceStore.Issue ?
                        "Unlock your login Keychain to use your saved voice." :
                        "The voice model couldn’t load. Reopen Cloudy and check Voice settings.")
                    return
                }
                guard generation == id,!Task.isCancelled,canRecord(),profile==preferences.profile else {
                    _ = recorder.finish(keep:false)
                    return
                }
                guard !clip || permitsClip(consent,preferences) else {
                    _=recorder.finish(keep:false)
                    fail(ClipDisabled(),id:id)
                    return
                }
                activeClip=clip ? consent : nil
                preparingVoice = false
                inputTitle = recorder.inputTitle
                echoEnabled = recorder.echoEnabled
                LocalMedia.shared.cue(starting:true)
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
                    openHandsFree(sample,store:preferences,prepared:preparingCaption,reference:reference)
                    replyPreparation.prepare(replyRoute(preferences))
                    preparingCaption = nil
                    if releasedWhileOpening,heldKey==id {
                        releasedWhileOpening=false
                        endHeldSpeech(preferences)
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
        let id = UUID()
        generation = id
        expanded = false
        mode = .transcribing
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
            notice = audio ? message + ". Record again when connected." : message + ". Review your text and try again."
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
