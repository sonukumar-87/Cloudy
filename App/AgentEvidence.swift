import Foundation
import AssistantControl
import AssistantScreenText

/// Short-lived evidence of the last action. No screenshot, caption or AX
/// label is persisted. A change is a reason to inspect, never proof by itself.
struct AgentEvidence:Sendable {
    /// Only unresolved attempts survive in the checkpoint. Use a window-relative
    /// AX path instead of the transient row number. Never store typed content.
    struct Attempt:Hashable,Sendable {
        private let pid:pid_t
        private let window:Int
        private let operation:Int

        init?(_ command:DesktopCommand,frame:AgentFrame,pointer:CGPoint,held:Set<String>) {
            guard [.click,.confirm,.drag,.press,.hotkey,.text,.scroll,.hold].contains(command.kind) else {return nil}
            pid=frame.ax.lease.pid
            window=frame.ax.lease.window
            var hash=Hasher()
            let node=AgentEvidence.target(command,frame:frame,pointer:pointer)
            let point=command.points.first ?? pointer
            if let id=command.options["menu"],
               let item=try? LiveMenu.select(id,in:frame.offeredMenus,pid:frame.ax.lease.pid) {
                hash.combine("menu")
                hash.combine(item.path)
            } else if command.kind == .text {
                hash.combine("text")
                // Explicit and unnumbered text may be the same retry.
                hash.combine(command.text)
            } else if command.options["operation"]=="press" || command.kind == .confirm ||
                        (command.kind == .click && command.name=="left") {
                hash.combine("activate")
                if let node {
                    hash.combine(node.path)
                    hash.combine(node.role)
                } else {
                    let hit=frame.space.global(point)
                    hash.combine(hit.x)
                    hash.combine(hit.y)
                }
            } else {
                hash.combine(command.kind.rawValue)
                hash.combine(command.name)
                hash.combine(command.options["operation"])
                hash.combine(command.options["openApp"]?.lowercased())
                hash.combine(command.options["window"])
                hash.combine(node?.path)
                hash.combine(held)
                if AgentPolicy.targetsPointer(command) || command.kind == .scroll {
                    let start=frame.space.global(pointer), end=frame.space.global(point)
                    hash.combine(start.x)
                    hash.combine(start.y)
                    hash.combine(end.x)
                    hash.combine(end.y)
                    if command.kind == .scroll {hash.combine(command.numbers)}
                }
            }
            operation=hash.finalize()
        }
    }

    private static func target(_ command:DesktopCommand,frame:AgentFrame,pointer:CGPoint)->WindowText.Node? {
        if let raw=command.options["element"],let n=Int(raw),n>0,n<=frame.ax.nodes.count {
            return frame.ax.nodes[n-1]
        }
        return AgentPolicy.target(command,frame:frame,pointer:pointer)
    }

    enum Finding:Equatable {
        case changed, unchanged, placementVerified, placementMissed, differentWindow
        var prompt:String {
            switch self {
            case .changed:"The screen changed. Check whether the requested outcome is visible."
            case .unchanged:"No change in the picture or AX state relevant to the target. Do not claim a visible effect. Repeat only if the user explicitly requested repetitions and the previous delivery is certain. Otherwise inspect the target."
            case .placementVerified:"The same window now matches the requested bounds. Do not resize again."
            case .placementMissed:"The same window has different bounds from the requested placement. Do not claim success. Check constraints or use a different method."
            case .differentWindow:"A different window is active. The placement of the original window is unverified."
            }
        }
        var contradictsLayout:Bool {self == .placementMissed || self == .differentWindow}
    }
    private let lease:FocusLease
    private let image:Int
    private let tree:Int
    private let targetPath:String?
    private let layout:WindowPlacement.Plan?
    var requiresPlacementReadback:Bool {layout?.placement.requiresExplicitWindow == true}
    private let menuID:Int?
    private let checked:Bool?
    private let menuPath:[String]?
    private let expectedApp:String?
    private let expectedDisplay:UInt32
    private let uncertain:Bool
    private var buttonGoal:Int?

    // Owned by one command batch. Binding the cache to its immutable frame
    // prevents an old digest from being paired with a replacement observation.
    struct Observation {
        fileprivate let frame:AgentFrame
        fileprivate(set) var untargeted:(image:Int,tree:Int)?
        init(_ frame:AgentFrame) {self.frame=frame}
    }

    init?(command:DesktopCommand,frame:AgentFrame,pointer:CGPoint?=nil,uncertain:Bool=false,endedGesture:Bool=false,goal:String?=nil) {
        var observation=Observation(frame)
        self.init(command:command,observation:&observation,pointer:pointer,uncertain:uncertain,endedGesture:endedGesture,goal:goal)
    }

    init?(command:DesktopCommand,observation:inout Observation,pointer:CGPoint?=nil,uncertain:Bool=false,endedGesture:Bool=false,goal:String?=nil) {
        let frame=observation.frame
        guard endedGesture || [.click,.confirm,.drag,.press,.hotkey,.text,.scroll].contains(command.kind) else {return nil}
        lease=frame.ax.lease
        expectedApp=command.options["openApp"].flatMap(InstalledApp.resolve).flatMap {Bundle(url:$0)?.bundleIdentifier}
        self.uncertain=uncertain
        let target=Self.target(command,frame:frame,pointer:pointer ?? frame.pointer)
        targetPath=target?.path
        let namedButton = !uncertain && command.options["operation"]=="press" &&
            !frame.ax.partial && frame.ax.lease.window != 0 &&
            Self.singleButton(goal, target:target)
        buttonGoal=namedButton ? goal?.hashValue : nil
        if target == nil,let hashes=observation.untargeted {
            image=hashes.image
            tree=hashes.tree
        } else {
            image=target == nil || namedButton ? Self.fingerprint(frame.image) : 0
            tree=Self.structure(frame.ax,target:target?.path)
            if target == nil {observation.untargeted=(image,tree)}
        }
        if let raw=command.options["window"],let placement=WindowPlacement(rawValue:raw) {
            layout=try? placement.plan(in:frame)
        } else {layout=nil}
        expectedDisplay=layout?.destination.id ?? frame.space.displayID
        let menu=command.options["menu"].flatMap { try? LiveMenu.select($0,in:frame.offeredMenus,pid:frame.ax.lease.pid) }
        menuID=menu?.identity
        menuPath=menu?.path
        checked=menu?.checked
    }

    // Require the complete request to name one button. Counts, continuations
    // and open-ended instructions stay with the planner.
    private static func singleButton(_ goal:String?,target:WindowText.Node?)->Bool {
        guard let goal,let target,target.role=="AXButton",!target.path.isEmpty,
              target.bounds?.isEmpty==false,target.state.split(separator:",").contains("AXPress"),
              var words=NativeShortcut.words(goal),let verb=words.first,
              ["open","close","show","hide","toggle","enable","disable","press","click","tap"].contains(verb),
              !hasMoreSteps(goal) else {return false}
        words.removeFirst()
        if words.first=="the" {words.removeFirst()}
        let label=target.label.lowercased().split(whereSeparator:\.isWhitespace).map(String.init)
        return !label.isEmpty && (words==label || words==label+["button"])
    }

    // A changed image cannot prove a targeted action succeeded, but it does
    // invalidate the stronger claim that the whole observation stayed still.
    mutating func observe(_ frame:AgentFrame)->Finding {
        let finding=compare(to:frame)
        if buttonGoal != nil && (finding != .unchanged || frame.ax.partial ||
            frame.space.displayID != expectedDisplay || image != Self.fingerprint(frame.image)) {
            buttonGoal=nil
        }
        return finding
    }

    func repeatsObservedButton(_ command:DesktopCommand,frame:AgentFrame,goal:String)->Bool {
        guard let buttonGoal,command.options["operation"]=="press",goal.hashValue==buttonGoal,
              let node=Self.target(command,frame:frame,pointer:frame.pointer) else {return false}
        return node.path==targetPath
    }
    /// A finish declaration is conditional. Accept only a single operation
    /// followed by this exact terminal line, never an arbitrary answer,
    /// a partly delivered stream, a compound batch or a later observation.
    static func requestsVerification(_ raw:String)->Bool {
        guard raw.utf8.count<=360 else {return false}
        let lines=raw.split(whereSeparator:\.isNewline).map{$0.trimmingCharacters(in:.whitespaces)}
        return lines.count==2 && lines.last=="finish [verify]"
    }

    static func hasMoreSteps(_ goal:String)->Bool {
        let connectors:Set<Substring> = ["and","then","also","after","before","afterwards"]
        return goal.lowercased().split(whereSeparator:{!$0.isLetter}).contains(where:connectors.contains)
    }

    /// Match the entire instruction. A correct intermediate action can still
    /// leave work outstanding. Unknown wording goes back to the planner.
    func coversGoal(_ goal:String,command:DesktopCommand,frame:AgentFrame,localMenu:Int?)->Bool {
        if let number=command.options["menu"],let id=Int(number) {
            if localMenu==id {return true}
            if LiveMenu.direct(goal,catalog:frame.menuItems,offered:frame.offeredMenus,
                               pid:lease.pid,app:frame.app)==id {return true}
            guard var words=NativeShortcut.words(goal),let label=menuPath?.last,
                  let before=checked,let verb=words.first else {return false}
            if words.starts(with:["turn",before ? "off":"on"]) {words.removeFirst(2)}
            else if verb=="toggle" || (before ? ["hide","disable"]:["show","enable"]).contains(verb) {words.removeFirst()}
            else {return false}
            if words.first=="the" {words.removeFirst()}
            return words.joined(separator:" ")==label.lowercased() &&
                frame.menuItems.filter{$0.offered && $0.label.lowercased()==label.lowercased()}.count==1
        }
        if expectedApp != nil {return matchesLaunch(goal)}
        guard let raw=command.options["window"],layout != nil else {return false}
        return Self.matchesPlacement(raw,goal:goal,app:frame.app)
    }

    private static func launchName(_ goal:String)->String? {
        guard var words=NativeShortcut.words(goal),
              let verb=words.first,["open","launch","start"].contains(verb) else {return nil}
        words.removeFirst()
        if words.first=="up" {words.removeFirst()}
        if words.first=="the" {words.removeFirst()}
        if words.last=="app" {words.removeLast()}
        let name=words.joined(separator:" ")
        return ["camera","webcam","web cam","photobooth"].contains(name) ? "Photo Booth":name
    }
    private func matchesLaunch(_ goal:String)->Bool {
        guard let expectedApp,let name=Self.launchName(goal),let app=InstalledApp.resolve(name) else {return false}
        return Bundle(url:app)?.bundleIdentifier==expectedApp
    }

    private static func launchParts(_ goal:String)->(first:String,remaining:String)? {
        guard let words=NativeShortcut.words(goal),
              let split=words.firstIndex(where:{$0=="and" || $0=="then"}) else {return nil}
        var tail=words[(split+1)...]
        if words[split]=="and",tail.first=="then" {tail=tail.dropFirst()}
        let remaining=tail.joined(separator:" ")
        guard !remaining.isEmpty,!hasMoreSteps(remaining) else {return nil}
        return (words[..<split].joined(separator:" "),remaining)
    }

    /// Only an independently requested operation can follow a change of app.
    /// Destructive, selection-dependent and relative actions stay with the planner.
    static func standalone(_ action:NativeShortcut)->Bool {
        [.newTab,.newDocument,.newNote,.find,.findPage,.findDocument,.location].contains(action)
    }
    struct Transfer {
        let host:NativeShortcut.Host
        let remaining:String

        @concurrent func installedName() async -> String? {
            for alias in host.names {
                guard !Task.isCancelled else {return nil}
                if let url=InstalledApp.resolve(alias),Bundle(url:url)?.bundleIdentifier==host.rawValue {
                    return url.deletingPathExtension().lastPathComponent
                }
            }
            return nil
        }
    }
    static func transfer(_ goal:String)->Transfer? {
        if let scoped=NativeShortcut.request(goal),let host=scoped.app,
           scoped.plan(for:host) != nil,standalone(scoped.action) {
            return Transfer(host:host,remaining:goal)
        }
        guard let parts=launchParts(goal),let name=launchName(parts.first),
              let target=NativeShortcut.Host.allCases.first(where:{$0.names.contains(name)}),
              let request=NativeShortcut.request(parts.remaining),
              let action=request.plan(for:target),standalone(action) else {return nil}
        return Transfer(host:target,remaining:parts.remaining)
    }

    /// Derive the remaining instruction from the user's words. No command,
    /// menu index or coordinates from the previous window can cross a launch.
    func afterLaunch(_ goal:String,in frame:AgentFrame)->String? {
        guard !uncertain,let expectedApp,frame.bundleID==expectedApp,frame.ax.lease.window != 0 else {return nil}
        if let transfer=Self.transfer(goal),transfer.host.rawValue==expectedApp {return transfer.remaining}
        guard let parts=Self.launchParts(goal),matchesLaunch(parts.first) else {return nil}
        return parts.remaining
    }

    static func matchesPlacement(_ raw:String,goal:String,app:String)->Bool {
        guard let words=NativeShortcut.words(goal) else {return false}
        return placement(words,app:app)?.rawValue==raw
    }

    // These are relative actions on the focused window. Require the whole
    // subject and destination. Never reinterpret a tab, selection, pronoun,
    // app name or additional instruction as a window.
    static func explicitPlacement(_ tokens:[String])->WindowPlacement? {
        guard let verb=tokens.first else {return nil}
        var words=tokens.dropFirst()
        func take(_ choices:String...)->Bool {
            guard let first=words.first,choices.contains(first) else {return false}
            words=words.dropFirst()
            return true
        }
        _=take("this","the","my")
        _=take("active","current","frontmost")
        guard take("window") else {return nil}
        if verb=="shrink" {return words.isEmpty ? .shrink:nil}
        if verb=="make" {
            if take("a"),!take("bit","little") {return nil}
            return words.elementsEqual(["smaller"]) ? .shrink:nil
        }
        guard ["move","put","place","send"].contains(verb) else {return nil}
        _=take("back")
        guard take("to","on","onto") else {return nil}
        let article=take("the","my")
        if take("display","screen","monitor") {
            if words.elementsEqual(["above"]) {return .aboveDisplay}
            if words.elementsEqual(["below"]) {return .belowDisplay}
            guard take("on","to") else {return nil}
            _=take("the","my")
            if words.elementsEqual(["left"]) {return .leftDisplay}
            if words.elementsEqual(["right"]) {return .rightDisplay}
            return nil
        }
        let placement:WindowPlacement
        if take("main","primary") {placement = .mainDisplay}
        else if take("other") || (!article && take("another")) {placement = .otherDisplay}
        else if take("left") {placement = .leftDisplay}
        else if take("right") {placement = .rightDisplay}
        else if take("above","upper","top") {placement = .aboveDisplay}
        else if take("below","lower","bottom") {placement = .belowDisplay}
        else {return nil}
        guard take("display","screen","monitor"),words.isEmpty else {return nil}
        return placement
    }

    /// A planner can resolve "move this" from context. Direct execution
    /// needs an explicit window or a self-contained tiling instruction.
    static func placement(_ tokens:[String],app:String,direct:Bool=false)->WindowPlacement? {
        if let adjustment=explicitPlacement(tokens) {return adjustment}
        guard let verb=tokens.first else {return nil}
        var words=tokens[...]
        let tiling=verb=="snap" || verb=="tile"
        let center=verb=="center" || verb=="centre"
        let fill=["fill","maximize","maximise"].contains(verb)
        if tiling || center || fill || ["move","put","place","position","fit","resize","make"].contains(verb) {
            words=words.dropFirst()
        } else if direct && verb != "window" {return nil}

        // Parse the subject before the destination. Removing "window"
        // anywhere in the sentence misreads "move this to the top left
        // corner of the window" as a request to move the window itself.
        func consume(_ options:String...)->Bool {
            guard let first=words.first,options.contains(first) else {return false}
            words=words.dropFirst()
            return true
        }
        let subject=words.first
        let article=consume("the","this","my","it")
        let modifier=consume("active","current")
        let appName=app.lowercased().split(separator:" ").map(String.init)
        let named:Bool
        if !appName.isEmpty && words.starts(with:appName) {
            words=words.dropFirst(appName.count)
            named=true
        } else {named=appName==["google","chrome"] && consume("chrome")}
        let tab=consume("tab")
        let window=tab || consume("window")
        if !window {
            guard !modifier,!named else {return nil}
            if fill && consume("screen","display") {return words.isEmpty ? .fill:nil}
            guard !direct || (tiling && !article) else {return nil}
            if article && subject != "it" && subject != "this" {return nil}
        } else if subject=="it" {return nil}
        if center || fill {
            guard words.isEmpty,!tab else {return nil}
            return center ? .center:.fill
        }

        if consume("take") {_=consume("up")}
        else {_=consume("to","on","in")}
        _=consume("the")
        // Match the whole destination. "Right display" means a monitor,
        // whereas "right half of the display" means a region on this one.
        let hasDisplay=words.last=="screen" || words.last=="display" || words.last=="monitor"
        if hasDisplay {
            words=words.dropLast()
            if words.last=="the" || words.last=="this" {words=words.dropLast()}
            if words.last=="of" || words.last=="on" {words=words.dropLast()}
            else if words.last != "half" && words.last != "quarter" {return nil}
        }
        let suffix=words.last ?? ""
        if tab && (!hasDisplay || !["half","quarter"].contains(suffix)) {return nil}
        if words.elementsEqual(["half"]) {return hasDisplay ? .left:nil}
        if ["half","side","corner","quarter"].contains(suffix) {words=words.dropLast()}
        let direction=words.joined(separator:"-")
        if ["centre","middle"].contains(direction) {return .center}
        guard let value=WindowPlacement(rawValue:direction),!value.requiresExplicitWindow else {return nil}
        switch value {
        case .center,.fill:return direction==suffix ? value:nil
        case .left,.right,.top,.bottom:return ["corner","quarter"].contains(suffix) ? nil:value
        default:return ["side","half"].contains(suffix) ? nil:value
        }
    }

    func awaitingMark(in frame:AgentFrame)->Bool {
        menuID != nil && frame.space.displayID==expectedDisplay && frame.ax.lease.pid==lease.pid &&
            frame.ax.lease.window==lease.window && confirmedResult(in:frame)==nil
    }
    func confirmedResult(in frame:AgentFrame)->String? {
        if let expectedApp {
            guard frame.bundleID==expectedApp,frame.ax.lease.window != 0 else {return nil}
            return "App opened"
        }
        guard frame.space.displayID==expectedDisplay,frame.ax.lease.pid==lease.pid,
              frame.ax.lease.window==lease.window,lease.window != 0 else {return nil}
        if layout != nil {return compare(to:frame) == .placementVerified ? "Window positioned":nil}
        if let menuID,let checked,
           let match=frame.menuItems.first(where:{$0.pid==lease.pid && $0.identity==menuID && $0.path==menuPath && $0.offered}),
           checked != match.checked {
            return match.checked ? "Turned on" : "Turned off"
        }
        return nil
    }
    private static func fingerprint(_ data:Data)->Int {
        var hash=Hasher()
        data.withUnsafeBytes { (buffer:UnsafeRawBufferPointer) in hash.combine(bytes:buffer) }
        return hash.finalize()
    }
    private static func structure(_ ax:WindowText,target:String?)->Int {
        var hash=Hasher()
        for row in ax.nodes {
            // A clock, spinner or caret elsewhere is not evidence for a
            // specific AX action. Keep changes to the target and new controls.
            if let target,row.path != target {
                if row.role != "AXStaticText" {
                    hash.combine(row.path)
                    hash.combine(row.role)
                }
                continue
            }
            hash.combine(row.path)
            hash.combine(row.role)
            hash.combine(row.label)
            hash.combine(row.state)
            hash.combine(row.bounds?.minX)
            hash.combine(row.bounds?.minY)
            hash.combine(row.bounds?.width)
            hash.combine(row.bounds?.height)
        }
        return hash.finalize()
    }
    func compare(to frame:AgentFrame)->Finding {
        if let layout {
            guard layout.accepts(frame),lease.pid==frame.ax.lease.pid,lease.window==frame.ax.lease.window,
                  !requiresPlacementReadback || lease.focus==frame.ax.lease.focus,
                  let current=frame.ax.lease.bounds else {return .differentWindow}
            return WindowPlacement.matches(current,target:layout.target) ? .placementVerified : .placementMissed
        }
        if lease != frame.ax.lease {return .changed}
        if menuID != nil,confirmedResult(in:frame) != nil {return .changed}
        let sameImage=targetPath != nil || image==Self.fingerprint(frame.image)
        return sameImage && tree==Self.structure(frame.ax,target:targetPath) ? .unchanged : .changed
    }
    func wouldRepeat(_ command:DesktopCommand,frame:AgentFrame)->Bool {
        guard let menuID,let number=command.options["menu"],
              let next=try? LiveMenu.select(number,in:frame.offeredMenus,pid:frame.ax.lease.pid),
              next.identity==menuID,lease.pid==frame.ax.lease.pid,lease.window==frame.ax.lease.window else {return false}
        return uncertain || compare(to:frame) == .unchanged
    }
}

struct AgentConclusion:Equatable,Sendable {
    enum Kind:String,Sendable {case done,already,answer,ask,blocked,legacy}
    let kind:Kind
    let message:String
    init(_ raw:String) {
        let line=raw.trimmingCharacters(in:.whitespacesAndNewlines)
        let head=line.prefix(while:{!$0.isWhitespace})
        if head.first=="[",head.last=="]",let typed=Kind(rawValue:String(head.dropFirst().dropLast()).lowercased()),typed != .legacy {
            kind=typed
            message=String(line.dropFirst(head.count)).trimmingCharacters(in:.whitespaces)
        } else {
            kind=line.hasSuffix("?") ? .ask : .legacy
            message=line
        }
    }
    func conflict(finding:AgentEvidence.Finding?,acted:Bool,partial:Bool=false,missingProof:Bool=false)->String? {
        if kind == .blocked || kind == .ask {return nil}
        if let finding,finding.contradictsLayout {
            return finding == .placementMissed ? "The window didn’t reach the requested size." : "I couldn’t verify that window’s position."
        }
        if partial {return "I couldn’t verify the whole request."}
        if missingProof {return "I couldn’t verify the last action."}
        if kind == .done && !acted {return "No action ran."}
        if finding == .unchanged && (kind == .done || kind == .legacy || kind == .already) {return "I couldn’t verify a change on screen."}
        return nil
    }
}

/// Keep both instructions and trailing limits when shortening recent context.
/// The current request and its last full voice turn remain intact.
enum AgentContext {
    static func excerpt(_ text:String,bytes:Int) -> String {
        guard text.utf8.count>bytes else {return text}
        guard bytes>12 else {return ""}
        let cut=" … "
        let count=(bytes-cut.utf8.count)/2
        var head=text.utf8.prefix(count),tail=text.utf8.suffix(count)
        while String(bytes:head,encoding:.utf8)==nil && !head.isEmpty {head=head.dropLast()}
        while String(bytes:tail,encoding:.utf8)==nil && !tail.isEmpty {tail=tail.dropFirst()}
        return String(decoding:head,as:UTF8.self)+cut+String(decoding:tail,as:UTF8.self)
    }
}
