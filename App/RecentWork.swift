import AssistantCore
import AssistantControl
import OSLog
import SwiftUI
import Observation

/// A single local signpost per routing stage. No arguments, captions, titles,
/// keystrokes, process IDs or desktop data enter the system log.
enum ShortcutTrace:String,Sendable {
    case destination,activation,menu,lease,delivery,readback
    case tabBaseline,tabChanged,noTabChange,noMenu,finished,failed
    private static let log=Logger(subsystem:"local.cloudy.control",category:"Tab")
    static func mark(_ stage:Self) {
        log.notice("Tab stage \(stage.rawValue,privacy:.public)")
    }
}

/// Classify at the call site. A receipt can carry only one of these fixed
/// labels, never a command, app string, window title or generated summary.
enum RecentAction: String, CaseIterable, Sendable {
    case openApp = "Open app", quitApp = "Quit app"
    case openCalculator = "Open Calculator", openChess = "Open Chess"
    case openNotes = "Open Notes", openTextEdit = "Open TextEdit"
    case openSafari = "Open Safari", openChrome = "Open Chrome"
    case openFinder = "Open Finder", openCamera = "Open camera"
    case openWebsite = "Open website", searchWeb = "Search web"
    case searchVideos = "Search videos", playVideo = "Play video"
    case switchProfile = "Switch profile", repeatAction = "Repeat action"
    case newTab = "New tab", closeTab = "Close tab"
    case nextTab = "Next tab", previousTab = "Previous tab"
    case back = "Go back", forward = "Go forward", reload = "Reload page"
    case scrollUp = "Scroll up", scrollDown = "Scroll down"
    case zoomIn = "Zoom in", zoomOut = "Zoom out", resetZoom = "Reset zoom"
    case location = "Focus address bar", find = "Find text"
    case newDocument = "New document", newNote = "New note"
    case selectAll = "Select all", copySelection = "Copy selection"
    case bold = "Bold text", italic = "Italicize text", underline = "Underline text"
    case undo = "Undo", redo = "Redo"
    case playChess = "Play Chess", drawCube = "Draw cube", drawShape = "Draw shape"
    case sketch = "Draw sketch", draw3D = "Draw 3D shape", editDrawing = "Edit drawing"
    case explainSelection = "Explain selection", summarizeSelection = "Summarize selection"
    case explainScreen = "Explain screen", summarizePage = "Summarize page"

    private static func opening(_ name: String) -> Self? {
        switch name.lowercased() {
        case "calculator": .openCalculator
        case "chess": .openChess
        case "notes": .openNotes
        case "textedit": .openTextEdit
        case "safari": .openSafari
        case "google chrome", "chrome": .openChrome
        case "finder": .openFinder
        case "photo booth": .openCamera
        default: nil
        }
    }

    static func local(_ request: LocalRequest) -> Self {
        switch request {
        case .app(let name): opening(name) ?? .openApp
        case .website: .openWebsite
        case .search: .searchWeb
        case .youtube(_, let play): play ? .playVideo : .searchVideos
        case .chromeProfile: .switchProfile
        }
    }

    static func instant(_ command: InstantCommand) -> Self {
        switch command {
        case .open(let name): opening(name) ?? .openApp
        case .quit: .quitApp
        case .website: .openWebsite
        case .search(let search): search.video ? .searchVideos : .searchWeb
        case .shortcut(let action, _): shortcut(action)
        case .up: .scrollUp
        case .down: .scrollDown
        case .again: .repeatAction
        }
    }

    private static func shortcut(_ action: NativeShortcut) -> Self {
        switch action {
        case .newTab: .newTab
        case .closeTab: .closeTab
        case .nextTab: .nextTab
        case .previousTab: .previousTab
        case .back: .back
        case .forward: .forward
        case .reload: .reload
        case .pageScroll(let page): page.direction == .up ? .scrollUp : .scrollDown
        case .zoomIn: .zoomIn
        case .zoomOut: .zoomOut
        case .resetZoom: .resetZoom
        case .location: .location
        case .find, .findPage, .findDocument: .find
        case .newDocument: .newDocument
        case .newNote: .newNote
        case .selectAll: .selectAll
        case .copySelection: .copySelection
        case .bold: .bold
        case .italic: .italic
        case .underline: .underline
        case .undo: .undo
        case .redo: .redo
        }
    }

    @MainActor static func drawing(_ request: String) -> Self {
        InkIntent.standalone(request) == .cube ? .drawCube : .drawShape
    }

    /// Only whole, short requests qualify. Never resolve an app or window
    /// to label a task, and never fall back to an excerpt of the request.
    @MainActor static func goal(_ request: String) -> Self? {
        guard let words = NativeShortcut.words(request) else { return nil }
        if let command = WindowDispatch.shortcut(request) { return shortcut(command.action) }
        if words.starts(with: ["play", "chess"]), LocalChess.supports(request) { return .playChess }
        if let verb = words.first, ["open", "launch", "start"].contains(verb) {
            return opening(words.dropFirst().joined(separator: " "))
        }
        switch words.joined(separator: " ") {
        case "explain selection", "explain the selection", "explain this selection",
             "explain the selected text", "explain selected text": return .explainSelection
        case "summarize selection", "summarize the selection", "summarize the selected text",
             "summarise selection", "summarise the selection", "summarise the selected text": return .summarizeSelection
        case "explain the screen", "explain this screen": return .explainScreen
        case "summarize this page", "summarize the page", "summarise this page", "summarise the page": return .summarizePage
        case "draw a cube", "draw cube", "draw a 3d cube": return .drawCube
        default: return nil
        }
    }
}

/// On-demand receipts for the current session. This type accepts only
/// enumerations and counts. It never receives speech, targets or screen data.
@MainActor @Observable final class RecentWork {
    enum Path: String {
        case shortcut = "Mac shortcut"
        case local = "Local action"
        case drawing = "Screen drawing"
        case desktop = "Desktop task"
        case guide = "Guide"
        case window = "Background task"
        case shared = "MCP window"
        case voice = "Voice input"

        var icon: String {
            switch self {
            case .shortcut: "command"
            case .local: "bolt"
            case .drawing: "pencil.tip"
            case .desktop: "desktopcomputer"
            case .guide: "hand.point.up.left"
            case .window: "macwindow.on.rectangle"
            case .shared: "point.3.connected.trianglepath.dotted"
            case .voice: "waveform"
            }
        }
    }
    enum State: String {
        case running = "Working"
        case finished = "Finished"
        case paused = "Paused"
        case stopped = "Stopped"
        case question = "Needs an answer"
        case failed = "Couldn’t finish"
        case unverified = "Couldn’t verify"
        case missed = "No clear words"
        case address = "Not sure it was for me"
        case nameRequired = "“Cloudy” was required for this request"
        case noWindow = "Window unavailable"

        var needsAttention: Bool { self != .running && self != .finished && self != .stopped }
        var tip: String? {
            switch self {
            case .missed: "Check the level bars and selected microphone in Voice."
            case .address: "Try a direct request or hold your talk shortcut."
            case .nameRequired: "You can hold your talk shortcut to speak without using the name."
            case .noWindow: "Check the app’s open windows in Agents & MCP."
            case .unverified: "Check the result in the app before repeating the action."
            default: nil
            }
        }
    }
    // Do not keep arbitrary errors or localized messages. They can contain
    // recognized words, process names, URLs and selected window contents.
    enum Issue:Equatable {
        case agent(AgentFailure)
        case input(DesktopInputFailure)
        case workspace(WindowWorkspace.Failure)
        case planner(WindowPlanError)
        case browser
        init?(_ error:Error) {
            switch error {
            case let e as AgentFailure:self = .agent(e)
            case let e as DesktopInputFailure.AtLine:self = .input(e.reason)
            case let e as DesktopInputFailure:self = .input(e)
            case let e as WindowWorkspace.Failure:self = .workspace(e)
            case let e as WindowPlanError:self = .planner(e)
            default:return nil
            }
        }
        var tip:String? {
            switch self {
            case .agent(let e):e.errorDescription
            case .input(let e):e.errorDescription
            case .workspace(let e):e.errorDescription
            case .planner(let e):e.errorDescription
            case .browser:"Check the browser’s tab bar before trying again. You can also name a browser."
            }
        }
    }
    struct Entry: Identifiable {
        let id: UUID
        let path: Path
        fileprivate(set) var action: RecentAction? = nil
        var quickTitle: String { action?.rawValue ?? path.rawValue }
        let start: ContinuousClock.Instant
        let date: Date
        var state: State
        var issue: Issue?
        var totalMS: Int?
        var firstActionMS: Int?
        var captureMS: Int?
        var steps = 0
        var calls = 0
        var waiting = false
    }
    private(set) var entries: [Entry] = []
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    init(now: @escaping () -> ContinuousClock.Instant = { .now }) { self.now = now }

    private func insert(_ entry: Entry) {
        entries.insert(entry, at: 0)
        // A long-running window must survive a busy conversation.
        if entries.count > 60, let old = entries.lastIndex(where: { $0.state != .running }) {
            entries.remove(at: old)
        }
    }

    func begin(_ id: UUID, _ path: Path, action: RecentAction? = nil) {
        guard !entries.contains(where: { $0.id == id }) else { return }
        let label = path == .shared || path == .voice ? nil : action
        insert(Entry(id: id, path: path, action: label, start: now(), date: Date(), state: .running))
    }

    func redirectWindow(_ id: UUID, action: RecentAction?) {
        guard let i = entries.firstIndex(where: { $0.id == id && $0.path == .window && $0.state == .running }) else { return }
        entries[i].action = action
    }

    func voiceMiss(_ state: State) {
        guard [.missed, .address, .nameRequired].contains(state) else { return }
        insert(Entry(id: UUID(), path: .voice, start: now(), date: Date(), state: state))
    }

    private func elapsed(_ start: ContinuousClock.Instant) -> Int {
        let value = start.duration(to: now()).components
        return max(0, Int(value.seconds) * 1000 + Int(value.attoseconds / 1_000_000_000_000_000))
    }

    func action(_ id: UUID, step: Int, captureMS: Int) {
        guard let i = entries.firstIndex(where: { $0.id == id && $0.state == .running }) else { return }
        if entries[i].firstActionMS == nil {
            let time = elapsed(entries[i].start)
            entries[i].firstActionMS = time
            entries[i].captureMS = max(0, captureMS)
        }
        entries[i].steps = max(entries[i].steps, step)
    }

    func pauseWindow(_ id: UUID, paused: Bool) {
        guard let i = entries.firstIndex(where: { $0.id == id && $0.state == .running }) else { return }
        entries[i].waiting = paused
    }

    func unavailableWindow() {
        insert(Entry(id: UUID(), path: .window, start: now(), date: Date(), state: .noWindow))
    }

    func finish(_ id: UUID, _ state: State, steps: Int = 0, calls: Int = 0, issue: Issue? = nil) {
        guard state != .running,
              let i = entries.firstIndex(where: { $0.id == id && $0.state == .running }) else { return }
        let time = elapsed(entries[i].start)
        entries[i].waiting = false
        entries[i].totalMS = time
        entries[i].state = state
        entries[i].issue = state.needsAttention ? issue : nil
        entries[i].steps = max(entries[i].steps, steps)
        entries[i].calls = max(0, calls)
    }

    // A shortcut that handed off before dispatch isn't a failed action.
    func handoff(_ id: UUID) { entries.removeAll { $0.id == id && $0.state == .running } }
    func clearFinished() { entries.removeAll { $0.state != .running } }
}

struct RecentWorkView: View {
    let work: RecentWork
    let session: ComposerSession
    @State private var requested: SavedTaskScope?
    @Environment(\.colorScheme) private var scheme
    @State private var attention = false
    private var colors: SurfaceColors { SurfaceColors(scheme) }

    var body: some View {
        let scope = SavedTaskScope.current(session)
        Group {
            if let requested, requested == scope {
                SavedTaskList(scope: requested, session: session) { self.requested = nil }
            } else {
                activity
            }
        }
        .frame(minWidth: 470, minHeight: 320)
        .background(colors.canvas)
        .onChange(of: scope) { _, _ in requested = nil }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in requested = nil }
        .onDisappear { requested = nil }
    }

    private var activity: some View {
        let rows = attention ? work.entries.filter { $0.state.needsAttention || $0.waiting } : work.entries
        return VStack(spacing: 0) {
            HStack {
                Picker("Show", selection: $attention) {
                    Text("All activity").tag(false)
                    Text("Needs attention").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Button("Clear finished") { work.clearFinished() }
                    .buttonStyle(SoftButton())
                    .disabled(!work.entries.contains { $0.state != .running })
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            if rows.isEmpty {
                ContentUnavailableView(
                    attention ? "Nothing needs attention" : "No recent activity",
                    systemImage: attention ? "checkmark.circle" : "clock",
                    description: Text(attention ? "Missed requests and paused tasks will appear here." :
                        "Ask Cloudy to do something, then come back here to see how it went.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 9) {
                        ForEach(rows) { item in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: item.path.icon)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(colors.accent)
                                    .frame(width: 34, height: 34)
                                    .background(colors.accent.opacity(0.10), in: Circle())
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(item.quickTitle).font(.headline)
                                        Spacer()
                                        Text(item.date, format: .dateTime.hour().minute().second())
                                            .font(.caption).monospacedDigit().foregroundStyle(colors.footnote)
                                    }
                                    let state = item.waiting ? RecentWork.State.paused.rawValue : item.state.rawValue
                                    Text(item.action == nil ? state : item.path.rawValue + " · " + state)
                                        .font(.callout.weight(.medium))
                                    if let hint = item.issue?.tip ?? item.state.tip {
                                        Text(hint).font(.callout).foregroundStyle(colors.footnote)
                                    }
                                    let timing = timings(item)
                                    if !timing.isEmpty {
                                        Text(timing).font(.caption).monospacedDigit().foregroundStyle(colors.footnote)
                                    }
                                }
                            }
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(14)
                            .background(colors.panel, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .accessibilityElement(children: .combine)
                        }
                    }.padding(16)
                }
            }
            Divider()
            HStack(spacing: 12) {
                Text("Since launch · Timings start when work begins. No request text, audio or screenshots appear here.")
                    .font(.caption).foregroundStyle(colors.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Saved tasks") { requested = SavedTaskScope.current(session) }
                    .buttonStyle(SoftButton()).fixedSize()
                    .accessibilityHint("Read dates and status from the current on-device model’s encrypted journal.")
            }.padding(16)
        }
    }

    private func timings(_ item: RecentWork.Entry) -> String {
        var data: [String] = []
        if let t = item.totalMS { data.append(time(t) + " total") }
        if let t = item.firstActionMS { data.append(time(t) + " to first action") }
        if let t = item.captureMS { data.append(time(t) + " capture") }
        if item.steps > 0 { data.append("\(item.steps) " + (item.steps == 1 ? "step" : "steps")) }
        if item.calls > 0 { data.append("\(item.calls) " + (item.calls == 1 ? "model call" : "model calls")) }
        return data.joined(separator: "  ·  ")
    }

    private func time(_ ms: Int) -> String {
        if ms < 1_000 { return "\(ms) ms" }
        if ms < 60_000 { return String(format: "%.2f s", Double(ms) / 1_000) }
        return "\(ms / 60_000)m \(ms / 1_000 % 60)s"
    }
}

/// Legacy hosted journals can span accounts or model choices. A custom
/// loopback address alone cannot identify the upstream destination either.
private enum SavedTaskScope: Equatable {
    case unavailable
    case local(UUID, days: Int)

    @MainActor static func current(_ session: ComposerSession) -> Self {
        guard session.mayChangeDestination, !session.speaking, let hub = session.hub,
              hub.running == 0, hub.pinned == nil, hub.owner == hub.store.profile,
              hub.store.value("workMode") == "Foreground",
              let model = hub.profiles.selected, model.managedQwen,
              let days = Int(hub.store.value("retention")), (1...3650).contains(days) else { return .unavailable }
        let route = hub.route
        guard route.custom == model, route.context != hub.owner else { return .unavailable }
        return .local(route.context, days: days)
    }
}

private struct SavedTaskList: View {
    let scope: SavedTaskScope
    let session: ComposerSession
    let back: () -> Void
    @State private var rows: [AgentJournalStore.SavedTask]?
    @State private var failed = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: back) { Label("Activity", systemImage: "chevron.left") }
                    .buttonStyle(SoftButton()).keyboardShortcut(.cancelAction)
                Spacer()
                Text("Saved tasks").font(.headline).accessibilityAddTraits(.isHeader)
            }.padding(16)
            Divider()
            if scope == .unavailable {
                ContentUnavailableView("Saved tasks unavailable", systemImage: "lock",
                    description: Text("Choose a built-in on-device model in Foreground mode while Cloudy is idle. Other providers can share history across accounts or models."))
            } else if failed {
                ContentUnavailableView("Can’t read saved tasks", systemImage: "lock",
                    description: Text("Return to Activity and try again when the journal is available."))
            } else if let rows {
                if rows.isEmpty {
                    ContentUnavailableView("No eligible saved tasks", systemImage: "clock")
                } else {
                    List(Array(rows.enumerated()), id: \.offset) { index, item in
                        HStack {
                            Text("Task \(index + 1)").monospacedDigit()
                            Spacer()
                            Text(item.closed, format: .dateTime.year().month().day())
                            Spacer()
                            Text(item.finished ? "Finished" : "Incomplete")
                        }
                        .padding(.vertical, 5).accessibilityElement(children: .combine)
                    }.listStyle(.plain)
                }
            } else {
                ProgressView("Reading saved tasks…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if case .local = scope {
                Divider()
                Text("Latest 20 records for this built-in model. Voice tasks and entries outside your history limit are hidden.")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            }
        }
        .task {
            guard case .local(let profile, let days) = scope, scope == .current(session), !Task.isCancelled else { return }
            do {
                let result = try await AgentJournalStore.savedTasks(profile: profile, days: days)
                guard !Task.isCancelled, scope == .current(session) else { return }
                rows = result
                // Dismiss at the first expiry. Never poll or automatically reopen a journal.
                if let oldest = result.last {
                    let remaining = oldest.closed.addingTimeInterval(Double(days * 86400 + 1)).timeIntervalSinceNow
                    try await Task.sleep(for: .seconds(max(0, remaining)))
                    if !Task.isCancelled { back() }
                }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
