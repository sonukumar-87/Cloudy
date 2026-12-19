import AppKit
import AssistantCore
import ApplicationServices
import Foundation
import QuartzCore

/// A menu belongs to the process, not to a particular text field. Attach
/// commands only to a confirmed main window, and never post keys into the
/// user's current application to make an inactive one work.
@MainActor final class WindowMenuSurface:WindowSurface {
    private let target:WindowWorkspace.Choice
    private let driver:WindowWorkspace
    private var offered:[LiveMenu.Item]=[]
    private(set) var verifiedMenu:Int?
    private var preparedMenu:(goal:String,plan:String)?
    func menuPlan(for request:String)->String? {
        guard !windowOnly,!playing,preparedMenu?.goal==request else {return nil}
        return preparedMenu?.plan
    }

    // Reuse the foreground vocabulary but resolve the *observed* menu path
    // for this window. Never synthesize foreground input in this driver.
    static func menuPlan(goal:String,target:WindowWorkspace.Choice,
                         catalog:[LiveMenu.Item],offered:[LiveMenu.Item])->String? {
        guard let request=WindowDispatch.shortcut(goal),
              let action=request.plan(for:target.shortcutHost),!action.needsObservation,
              let match=LiveMenu.index(of:action,in:catalog,pid:target.pid),
              catalog[match].backgroundEligible,!catalog[match].checked,
              action != .newTab || LiveMenu.isNewTabCommand(catalog[match],pid:target.pid),
              let slot=offered.firstIndex(of:catalog[match]) else {return nil}
        return #"{"actions":[{"type":"press","index":\#(menuStart+slot)}]}"#
    }
    private var goal=""
    static let menuStart=4001
    init(_ target:WindowWorkspace.Choice) {
        self.target=target
        self.driver=WindowWorkspace(target,gesture:WindowGesture())
    }
    private var firstRead=true
    private var nextButton:String?
    private(set) var usedNativeLookup=false
    var isNewTab:Bool {WindowDispatch.shortcut(goal)?.action == .newTab}
    func focusSearch(_ request:String) {
        if request != goal {offered=[];preparedMenu=nil}
        goal=request
        nextButton=nil
    }
    func lookForButton(_ title:String?) {nextButton=title}
    func computerThinking() async throws ->Bool {try await driver.computerThinking()}
    var usesCompactPictures:Bool {driver.compactPicture}
    func compactPictures() {driver.compactPicture=true}
    private var playing=false
    private var windowOnly=false
    func excludeApplicationMenus() {windowOnly=true;offered=[]}
    #if DEBUG
    var onAcknowledged:(()->Void)?
    #endif
    func startLocalMatch() {playing=true;driver.startLocalMatch()}
    static func options(_ items:[LiveMenu.Item],pid:pid_t,goal:String)->[LiveMenu.Item] {
        let valid=items.filter { $0.pid==pid && $0.backgroundEligible }
        let best=LiveMenu.choices(valid,pid:pid,goal:goal,includeBindings:true)
        guard goal.isEmpty else {return best}
        return Array(valid.filter{$0.binding != nil}.prefix(16))
    }
    func readWindow() async throws -> WindowSample {
        try await readWindow(using: read(terms:purpose:))
    }

    // Each read pairs the window rows with menus from that same recipient.
    func readWindow(using fetch: @MainActor (String, WindowWorkspace.ReadPurpose) async throws
                    -> (WindowSample, [LiveMenu.Item])) async throws -> WindowSample {
        @MainActor func observe(_ purpose:WindowWorkspace.ReadPurpose) async throws -> WindowSample {
            let terms=goal
            let (snapshot,menu)=try await fetch(terms,purpose)
            try Task.checkCancellation()
            if purpose == .observation && snapshot.image.isEmpty {throw WindowWorkspace.Failure.capture}
            guard purpose.needsMenuRecipient else {return snapshot}
            return attach(menu,to:snapshot,terms:terms)
        }
        offered=[]
        preparedMenu=nil
        verifiedMenu=nil
        usedNativeLookup=false
        let title=nextButton
        nextButton=nil
        let terms=goal
        if isNewTab {
            firstRead=false
            guard !playing,!windowOnly,WindowDispatch.shortcut(terms)?.plan(for:target.shortcutHost) == .newTab else {
                ShortcutTrace.mark(.noMenu)
                throw WindowWorkspace.Failure.unsupported
            }
            let (snapshot,menu)=try await fetch(terms,.newTabLookup)
            try Task.checkCancellation()
            guard goal==terms,!windowOnly,!playing else {throw WindowPlanError.revised}
            // Publish only the browser's own File menu command, even if a
            // page supplies a control with the same name. Never fall through
            // to a page observation on a subsequent read or a failed lookup.
            guard snapshot.readback.complete,snapshot.squares.isEmpty,snapshot.chessTurn==nil,
                  let item=LiveMenu.directTab(.newTab,items:menu,pid:target.pid),
                  let plan=Self.menuPlan(goal:terms,target:target,catalog:menu,offered:[item]) else {
                ShortcutTrace.mark(.noMenu)
                throw WindowWorkspace.Failure.unsupported
            }
            let row=Self.menuStart
            offered=[item]
            preparedMenu=(terms,plan)
            let evidence=WindowReadback(complete:true,menus:[row:item.route],newTabMenu:row)
            let label="[#\(row)] Menu "+WindowWorkspacePolicy.quoted(item.route)+" (press)"
            return WindowSample(image:Data(),text:label,size:snapshot.size,readback:evidence)
        }
        if playing || windowOnly {return try await observe(.windowOnly)}
        let lookupGoal=title.map {"Press "+$0} ?? terms
        let button = !target.appleChess && (title != nil ||
            (firstRead && driver.compactPicture && LocalWindowPlanner.canLookUpButton(terms)))
        firstRead=false
        if button {
            var lookup=try await observe(.buttonLookup)
            guard goal==terms else {throw WindowPlanError.revised}
            if lookup.squares.isEmpty,
               lookup.readback.complete,lookup.chessTurn==nil,
               lookup.confirmButton(lookupGoal) {
                usedNativeLookup=true
                return lookup
            }
            offered=[]
            preparedMenu=nil
        }
        return try await observe(.observation)
    }

    func readPressEvidence() async throws -> WindowSample? {
        guard !firstRead,!playing,!windowOnly,!target.appleChess,!isNewTab else {return nil}
        offered=[]
        preparedMenu=nil
        return try await driver.readWindow(.pressVerification)
    }

    // Compare handles on the main actor while the menu scan overlaps the
    // snapshot. Both ends of the scan must agree with the selected window.
    @MainActor final class MenuInventory<Recipient: Equatable> {
        private let owner: Recipient?
        private let catalog: LiveMenu.Catalog?

        private static func checkedRecipient(_ read: @MainActor () async throws -> Recipient?) async throws -> Recipient? {
            try Task.checkCancellation()
            let recipient = try await read()
            try Task.checkCancellation()
            return recipient
        }

        // A nil inventory means a definitive failure, including a document
        // switch. A nil catalog inside a valid inventory means a timed-out
        // owner check. Keep the first handle if one was already observed.
        init?(recipient: @MainActor () async throws -> Recipient?,
              read: @MainActor () async -> LiveMenu.Catalog) async {
            var initial: Recipient?
            do {
                guard let before = try await Self.checkedRecipient(recipient) else { return nil }
                initial = before
                let result = await read()
                guard try await Self.checkedRecipient(recipient) == before else { return nil }
                owner = before
                catalog = result
            } catch is WindowWorkspaceAX.MenuReadTimeout {
                guard !Task.isCancelled else { return nil }
                owner = initial
                catalog = nil
            } catch { return nil }
        }

        func menu(for observed: Recipient?, matches: ([LiveMenu.Item]) -> Bool,
                  recipient: @MainActor () async throws -> Recipient?,
                  read: @MainActor () async -> LiveMenu.Catalog) async -> [LiveMenu.Item] {
            guard !Task.isCancelled, let observed, owner == nil || owner == observed else { return [] }
            if let catalog {
                guard !catalog.complete, catalog.timedOut, !matches(catalog.items) else { return catalog.items }
            }
            // Discovery overlapped the native snapshot. Retry once after it
            // settles and bracket the entire replacement with the pinned
            // recipient. Never combine rows from two different observations.
            guard (try? await Self.checkedRecipient(recipient)) == observed else { return [] }
            let fresh = await read()
            guard (try? await Self.checkedRecipient(recipient)) == observed else { return [] }
            return fresh.items
        }
    }

    private func read(terms:String,purpose:WindowWorkspace.ReadPurpose) async throws -> (WindowSample,[LiveMenu.Item]) {
        guard purpose.needsMenuRecipient else {return (try await driver.readWindow(purpose),[])}
        let pid=target.pid
        if purpose == .newTabLookup {
            let snapshot=try await driver.readWindow(purpose)
            guard let owner=driver.menuRecipient else {throw WindowWorkspace.Failure.stale}
            // Narrow discovery requires a complete File menu. Bracket the
            // scan with the same inactive main window.
            ShortcutTrace.mark(.menu)
            let before=try await WindowWorkspaceAX.probeMenuRecipient(pid:pid,recovering:true)
            try WindowWorkspaceAX.requireRecipient(before,expected:owner)
            let item=await LiveMenu.tabCommand(.newTab,pid:pid)
            let after=try await WindowWorkspaceAX.probeMenuRecipient(pid:pid,recovering:true)
            try WindowWorkspaceAX.requireRecipient(after,expected:owner)
            return (snapshot,item.map{[$0]} ?? [])
        }
        async let inventory = MenuInventory<WindowWorkspaceAX.Handle>(recipient: {
            try await WindowWorkspaceAX.probeMenuRecipient(pid: pid)
        }, read: {
            await LiveMenu.scan(pid: pid, goal: terms)
        })
        let snapshot=try await driver.readWindow(purpose)
        let lookup = await inventory
        try Task.checkCancellation()
        let menu = await lookup?.menu(for: driver.menuRecipient, matches: { items in
            if let request = WindowDispatch.shortcut(terms), let action = request.plan(for: target.shortcutHost) {
                return LiveMenu.index(of: action, in: items, pid: pid) != nil
            }
            if terms.isEmpty { return !items.isEmpty }
            return !LiveMenu.choices(items.filter(\.backgroundEligible), pid: pid, goal: terms).isEmpty
        }, recipient: {
            try await WindowWorkspaceAX.probeMenuRecipient(pid: pid, recovering: true)
        }, read: {
            await LiveMenu.scan(pid: pid, budget: .milliseconds(240), goal: terms)
        }) ?? []
        return (snapshot,menu)
    }
    private func attach(_ menu:[LiveMenu.Item],to snapshot:WindowSample,terms:String)->WindowSample {
        guard !menu.isEmpty, terms == goal else {return snapshot}
        offered=Self.options(menu,pid:target.pid,goal:goal)
        guard !offered.isEmpty else {return snapshot}
        if terms==goal,let plan=Self.menuPlan(goal:terms,target:target,catalog:menu,offered:offered) {
            preparedMenu=(terms,plan)
        }
        var evidence=snapshot.readback
        let labels=offered.enumerated().map { i,item in
            evidence.menus[Self.menuStart+i]=item.route
            if item.checked {evidence.checked.insert(item.route)}
            return "[#\(Self.menuStart+i)] Menu "+WindowWorkspacePolicy.quoted(item.route)+(item.checked ? " checked":"")+" (press)"
        }.joined(separator:"\n")
        let text = snapshot.squares.isEmpty ? labels+"\n"+snapshot.text : snapshot.text+"\n"+labels
        return .init(image:snapshot.image,text:text,size:snapshot.size,squares:snapshot.squares,chessTurn:snapshot.chessTurn,readback:evidence)
    }
    func press(_ index:Int) async throws {
        verifiedMenu=nil
        if isNewTab {
            guard !windowOnly,!playing,index==Self.menuStart,menuPlan(for:goal) != nil else {
                throw WindowPlanError.unsupported
            }
        }
        if index<Self.menuStart {
            try await driver.press(index)
            #if DEBUG
            onAcknowledged?()
            #endif
            return
        }
        let num=index-Self.menuStart
        guard offered.indices.contains(num) else {throw WindowPlanError.expired}
        let item=offered[num]
        // A planner may choose a different menu. Only verify a shortcut
        // against the exact offered action that was actually delivered.
        let exact=preparedMenu.flatMap {try? WindowPlan.parse($0.plan)}?.actions == [.press(index)]
        let action=exact ? preparedMenu.flatMap {WindowDispatch.shortcut($0.goal)?.action} : nil
        if isNewTab && action != .newTab {throw WindowPlanError.unsupported}
        offered=[]
        preparedMenu=nil
        let verified=try await driver.performMainWindowMenu(shortcut:action) { expected in
            try LiveMenu.pressBehind(item,for:self.target,expected:expected)
        }
        if action == .newTab && !verified {throw WindowWorkspace.Failure.uncertain}
        if verified {verifiedMenu=index}
    }
    func set(_ index:Int,value:String) async throws {
        guard !isNewTab,index<Self.menuStart else {throw WindowPlanError.invalid}
        try await driver.set(index,value:value)
    }
    func scroll(_ index:Int,down:Bool) async throws {
        guard !isNewTab,index<Self.menuStart else {throw WindowPlanError.invalid}
        try await driver.scroll(index,down:down)
    }
    func close() {offered=[];preparedMenu=nil;verifiedMenu=nil;goal="";driver.close()}
}

/// Presentation only. A job owns its mark until WindowBatch.close(), including
/// the time spent planning, waiting for a board change or reading another view.
@MainActor final class WindowGesture {
    typealias Window = WindowWorkspacePolicy.Window
    struct Layer:Sendable {
        let id:CGWindowID
        let pid:pid_t
        let level:Int
        let bounds:CGRect
    }

    // WindowServer lists front to back. A sibling, sheet, menu or floating
    // utility can cover the point even when most of the document is visible.
    nonisolated static func occluders(for target:Window,in stack:[Layer],excluding marks:Set<CGWindowID>) -> [CGRect]? {
        var covers=[CGRect]()
        for item in stack {
            if item.id == target.id {
                guard item.pid == target.pid,item.level == 0,item.bounds == target.bounds else {return nil}
                return covers
            }
            if !marks.contains(item.id),item.bounds.intersects(target.bounds) {covers.append(item.bounds)}
        }
        return nil
    }

    /// Keep the exact AX hotspot, including fractional points, on mixed-scale
    /// displays. The JPEG sent to the planner has an unrelated resolution.
    nonisolated static func appKit(_ p:CGPoint,display:CGRect,screen:CGRect) -> CGPoint {
        CGPoint(x:screen.minX+p.x-display.minX,y:screen.maxY-(p.y-display.minY))
    }

    private static let live=NSHashTable<WindowGesture>.weakObjects()
    private static var watcher:Task<Void,Never>?
    private var number=0
    var allowWatchingMatch=false
    private var window:Window?
    private var owner:NSRunningApplication?
    private var panel:WindowGesturePanel?
    private var covers:[CGRect]?
    private var edge:CGPoint?
    private var destination:CGPoint?
    private var point:CGPoint?
    private var flight:Task<Void,Never>?
    private var closed=false

    func observe(_ target:Window,centers:[Int:CGPoint],owner:NSRunningApplication) {
        guard !closed else {return}
        if window != target {reset()}
        if number == 0 {
            let used=Set(Self.live.allObjects.map(\.number))
            number=(1...(used.count+1)).first{!used.contains($0)} ?? used.count+1
            Self.live.add(self)
        }
        self.owner=owner
        window=target
        // Row numbers can retire between consecutive Chess observations.
        // Retain the location only while the new view still has that center.
        if let destination,!centers.values.contains(destination) {park()}
        Self.watch()
    }

    nonisolated static func travelSeconds(from start:CGPoint,to target:CGPoint,reduced:Bool) -> Double {
        let length=hypot(target.x-start.x,target.y-start.y)
        guard !reduced,length>2 else {return 0}
        return min(0.120,0.065+length/7500)
    }

    func approach(_ center:CGPoint?) {
        guard !closed,let window else {return}
        guard let target=center,window.bounds.contains(target) else {park();return}
        flight?.cancel()
        let start=edge ?? point ?? target
        destination=target
        let seconds=Self.travelSeconds(from:start,to:target,reduced:NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        guard seconds>0 else {land();return}
        let began=CACurrentMediaTime()
        flight=Task { [weak self] in
            while let self,!Task.isCancelled {
                let t=(CACurrentMediaTime()-began)/seconds
                if t>=1 || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {point=target;present();break}
                point=CursorFlight.returning(from:start,to:target,fraction:t)
                present()
                do {try await Task.sleep(for:.milliseconds(8))} catch {return}
            }
        }
    }

    func land() {
        flight?.cancel()
        flight=nil
        guard let destination else {return}
        point=destination
        present()
    }

    func acknowledge() {
        guard !closed,destination != nil else {return}
        present(pulse:true)
    }

    // One metadata read for all jobs. No window titles, image capture or AX
    // requests. Never wait on WindowServer from a control's dispatch path.
    @concurrent nonisolated private static func stack() async -> [Layer] {
        guard let rows=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
                                                  kCGNullWindowID) as? [[String:Any]] else {return []}
        let cursorLevel=Int(CGWindowLevelForKey(.cursorWindow))
        return rows.compactMap { row in
            guard let id=row[kCGWindowNumber as String] as? CGWindowID,
                  let pid=row[kCGWindowOwnerPID as String] as? pid_t,
                  let level=row[kCGWindowLayer as String] as? Int,level>=0,level<cursorLevel,
                  row[kCGWindowIsOnscreen as String] as? Bool == true,
                  (row[kCGWindowAlpha as String] as? Double ?? 1)>0,
                  let box=row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds=CGRect(dictionaryRepresentation:box),!bounds.isEmpty else {return nil}
            return Layer(id:id,pid:pid,level:level,bounds:bounds)
        }
    }

    private static func watch() {
        guard watcher == nil else {return}
        watcher=Task {
            while !Task.isCancelled {
                let layers=await stack()
                guard !Task.isCancelled else {return}
                let jobs=live.allObjects
                if jobs.isEmpty {watcher=nil;return}
                // Cloudy's annotations can have a transparent, display-sized
                // backing. Exempt our decorative panels, not our actual UI.
                let marks=Set((NSApp?.windows ?? []).compactMap { panel -> CGWindowID? in
                    guard panel.ignoresMouseEvents,!panel.isOpaque,
                          panel.level.rawValue>NSWindow.Level.normal.rawValue else {return nil}
                    return CGWindowID(exactly:panel.windowNumber)
                })
                for job in jobs {job.refresh(layers,marks:marks)}
                do {try await Task.sleep(for:.milliseconds(90))} catch {return}
            }
        }
    }

    private func refresh(_ layers:[Layer],marks:Set<CGWindowID>) {
        guard let window,let owner,!owner.isTerminated,!owner.isHidden,allowWatchingMatch || !owner.isActive,
              let visible=Self.occluders(for:window,in:layers,excluding:marks) else {
            covers=nil
            edge=nil
            panel?.conceal()
            return
        }
        covers=visible
        present()
    }

    nonisolated static let badgeRadius:CGFloat=10
    nonisolated static let badgeOffset:CGFloat=22
    // Reserve the shadow as well as the visible circle, even when docked.
    private nonisolated static let clearance:CGFloat=badgeRadius+6

    struct Placement {
        let anchor:CGPoint
        let direction:CGPoint?  // A docked number has no pointer or press feedback.
        let allowsPulse:Bool
    }

    private nonisolated static func fits(_ rect:CGRect,in bounds:CGRect,avoiding covers:[CGRect],
                                         displays:[CGRect]) -> Bool {
        bounds.contains(rect) && displays.contains(where:{$0.contains(rect)})
            && !covers.contains(where:{$0.intersects(rect)})
    }

    nonisolated static func placement(at point:CGPoint?,destination:CGPoint?,in bounds:CGRect,
                                      avoiding covers:[CGRect],displays:[CGRect]) -> Placement? {
        func exposed(_ p:CGPoint) -> Bool {
            bounds.contains(p) && displays.contains(where:{$0.contains(p)}) && !covers.contains(where:{$0.contains(p)})
        }
        if let point,exposed(point),destination.map(exposed) ?? true {
            // The arrow tip overhangs the hotspot. Reserve both sides of it
            // and extend the chosen quadrant through the badge's far rim.
            let reach=badgeOffset+clearance
            let tip:CGFloat=16
            // (20 pt ring radius + 1.2 pt half stroke) × 1.1 peak scale.
            let pulse=CGRect(x:point.x-24,y:point.y-24,width:48,height:48)
            let signs:[CGFloat]=[1,-1]
            for dy in signs {
                for dx in signs {
                    let rect=CGRect(x:point.x-dx*tip,y:point.y-dy*tip,
                                    width:dx*(reach+tip),height:dy*(reach+tip)).standardized
                    guard fits(rect,in:bounds,avoiding:covers,displays:displays) else {continue}
                    // The ring expands in all directions. Recheck on every
                    // refresh so an old pulse cannot outlive a new occluder.
                    return Placement(anchor:point,direction:CGPoint(x:dx,y:dy),
                                     allowsPulse:fits(pulse,in:bounds,avoiding:covers,displays:displays))
                }
            }
        }
        guard let edge=dock(in:bounds,avoiding:covers,displays:displays) else {return nil}
        return Placement(anchor:edge,direction:nil,allowsPulse:false)
    }

    // A covered click gets only a small numbered tab on an exposed edge.
    // Never draw that tab on the covering app, or guess an alternate hit.
    nonisolated static func dock(in bounds:CGRect,avoiding covers:[CGRect],displays:[CGRect]) -> CGPoint? {
        let radius=clearance
        guard bounds.width>=2*radius,bounds.height>=2*radius else {return nil}
        let r=bounds.insetBy(dx:radius,dy:radius)
        let offsets:[CGFloat]=[0.12,0.5,0.85,0,1,0.3,0.7]
        for t in offsets {
            let x=r.maxX-r.width*t,y=r.minY+r.height*t
            for p in [CGPoint(x:x,y:r.minY),CGPoint(x:r.maxX,y:y),CGPoint(x:r.minX,y:y),CGPoint(x:x,y:r.maxY)] {
                let badge=CGRect(x:p.x-radius,y:p.y-radius,width:2*radius,height:2*radius)
                if fits(badge,in:bounds,avoiding:covers,displays:displays) {return p}
            }
        }
        return nil
    }

    private func present(pulse:Bool=false) {
        guard let covers,let window else {panel?.conceal();return}
        let screens=NSScreen.screens.compactMap {screen -> (NSScreen,CGRect)? in
            guard let id=AgentCapture.displayID(screen) else {return nil}
            return (screen,CGDisplayBounds(id))
        }
        guard let placement=Self.placement(at:point,destination:destination,in:window.bounds,
                                            avoiding:covers,displays:screens.map{$0.1}),
              let (screen,display)=screens.first(where:{$0.1.contains(placement.anchor)}) else {
            edge=nil
            panel?.conceal()
            return
        }
        // Only the decoration can dock. Keep point and destination in AX coordinates.
        edge=placement.direction == nil ? placement.anchor : nil
        let anchor=Self.appKit(placement.anchor,display:display,screen:screen.frame)
        let mark=panel ?? WindowGesturePanel(number:number)
        panel=mark
        mark.show(at:anchor,screen:screen,placement:placement,pulse:pulse)
    }

    func park() {
        flight?.cancel()
        flight=nil
        destination=nil
        point=nil
        panel?.conceal()
    }
    func reset() {
        park()
        window=nil
        owner=nil
        covers=nil
        edge=nil
    }
    func close() {
        guard !closed else {return}
        closed=true
        reset()
        panel?.close()
        panel=nil
        Self.live.remove(self)
        if Self.live.allObjects.isEmpty {Self.watcher?.cancel();Self.watcher=nil}
    }
    isolated deinit {close()}
}

/// The same hotspot and morph paths as the foreground Cloudy cursor. This
/// panel is purely decorative and has no connection to the input driver.
@MainActor private final class WindowGesturePanel:NSPanel {
    override var canBecomeKey:Bool {false}
    override var canBecomeMain:Bool {false}
    override func constrainFrameRect(_ frameRect:NSRect,to screen:NSScreen?) -> NSRect {frameRect}

    private let body=CALayer()
    private let arrow=CAShapeLayer()
    private let ring=CAShapeLayer()
    private let hit=CAShapeLayer()
    private let badge=CALayer()
    private let digit=CATextLayer()
    private let rest=CursorFlight.outline(contact:false)
    private let contact=CursorFlight.outline(contact:true)

    init(number:Int) {
        let frame=CGRect(x:0,y:0,width:96,height:96)
        super.init(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        ignoresMouseEvents=true
        hidesOnDeactivate=false
        isReleasedWhenClosed=false
        isOpaque=false
        hasShadow=false
        backgroundColor = .clear
        animationBehavior = .none
        level = .floating
        collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary,.transient,.ignoresCycle]
        let host=NSView(frame:frame)
        host.wantsLayer=true
        host.setAccessibilityElement(false)
        contentView=host
        let palette=[
            NSColor(srgbRed:0.29,green:0.27,blue:0.91,alpha:1),
            NSColor(srgbRed:0.00,green:0.48,blue:0.45,alpha:1),
            NSColor(srgbRed:0.84,green:0.22,blue:0.17,alpha:1),
            NSColor(srgbRed:0.69,green:0.16,blue:0.56,alpha:1)
        ]
        let tint=palette[(number-1)%palette.count].cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {CATransaction.commit()}
        body.bounds=CGRect(x:-48,y:-48,width:96,height:96)
        host.layer?.addSublayer(body)
        for layer in [hit,ring,arrow] {
            layer.bounds=body.bounds
            layer.position = .zero
            body.addSublayer(layer)
        }
        hit.path=CGPath(ellipseIn:CGRect(x:-16,y:-16,width:32,height:32),transform:nil)
        hit.fillColor=NSColor.white.withAlphaComponent(0.08).cgColor
        hit.strokeColor=NSColor.white.withAlphaComponent(0.88).cgColor
        hit.lineWidth=1.35
        hit.shadowOpacity=0.5
        hit.shadowRadius=1.5
        hit.shadowOffset=CGSize(width:0,height:-1)
        hit.opacity=0
        ring.path=CGPath(ellipseIn:CGRect(x:-20,y:-20,width:40,height:40),transform:nil)
        ring.lineWidth=2.4
        ring.fillColor=nil
        ring.strokeColor=tint
        ring.opacity=0
        arrow.path=rest
        arrow.fillColor=tint
        arrow.strokeColor=NSColor.white.cgColor
        arrow.lineWidth=1.35
        arrow.lineJoin = .round
        arrow.lineCap = .round
        let radius=WindowGesture.badgeRadius
        badge.bounds=CGRect(x:0,y:0,width:2*radius,height:2*radius)
        badge.cornerRadius=radius
        badge.borderWidth=1.5
        badge.borderColor=NSColor.white.cgColor
        badge.backgroundColor=tint
        body.addSublayer(badge)
        let raised:[CALayer]=[arrow,badge]
        for layer in raised {
            layer.shadowColor=NSColor.black.cgColor
            layer.shadowOpacity=0.32
            layer.shadowRadius=2
            layer.shadowOffset=CGSize(width:0,height:-1)
        }
        let font=NSFont.monospacedDigitSystemFont(ofSize:11.5,weight:.bold)
        digit.string=NSAttributedString(string:String(number),attributes:[.font:font,.foregroundColor:NSColor.white])
        digit.alignmentMode = .center
        digit.frame=CGRect(x:0,y:3,width:badge.bounds.width,height:14)
        badge.addSublayer(digit)
    }

    func show(at p:CGPoint,screen:NSScreen,placement:WindowGesture.Placement,pulse:Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {CATransaction.commit()}
        // Compensate for AppKit rounding the panel origin on a Retina grid.
        let origin=CGPoint(x:floor(p.x)-48,y:floor(p.y)-48)
        if frame.origin != origin {setFrameOrigin(origin)}
        body.position=CGPoint(x:p.x-frame.minX,y:p.y-frame.minY)
        let layers:[CALayer]=[arrow,ring,hit,badge,digit]
        for layer in layers {layer.contentsScale=screen.backingScaleFactor}
        arrow.isHidden=placement.direction == nil
        if let direction=placement.direction {
            let offset=WindowGesture.badgeOffset
            arrow.setAffineTransform(CGAffineTransform(scaleX:1.42*direction.x,y:1.42*direction.y))
            badge.position=CGPoint(x:offset*direction.x,y:-offset*direction.y)
        } else {
            badge.position = .zero
        }
        ring.isHidden = !placement.allowsPulse
        hit.isHidden = !placement.allowsPulse
        let reduced=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !placement.allowsPulse {clearPulse()}
        else {
            if reduced {
                arrow.removeAnimation(forKey:"press")
                ring.removeAnimation(forKey:"bloom")
            }
            if pulse {press(reduced:reduced)}
        }
        if !isVisible {orderFrontRegardless()}
    }

    private func press(reduced:Bool) {
        if !reduced {
            let morph=CABasicAnimation(keyPath:"path")
            morph.fromValue=rest
            morph.toValue=contact
            morph.duration=0.105
            morph.autoreverses=true
            morph.timingFunction=CAMediaTimingFunction(name:.easeInEaseOut)
            arrow.add(morph,forKey:"press")
            let bloom=CABasicAnimation(keyPath:"transform.scale")
            bloom.fromValue=0.26
            bloom.toValue=1.1
            bloom.duration=0.23
            bloom.timingFunction=CAMediaTimingFunction(name:.easeOut)
            ring.add(bloom,forKey:"bloom")
        }
        let pulse=CAKeyframeAnimation(keyPath:"opacity")
        pulse.values=[0.98,0.9,0]
        pulse.keyTimes=[0,0.34,1]
        pulse.duration=0.23
        ring.add(pulse,forKey:"pulse")
        let linger=CAKeyframeAnimation(keyPath:"opacity")
        linger.values=[1,1,0]
        linger.keyTimes=[0,0.5,1]
        linger.duration=0.76
        hit.add(linger,forKey:"landing")
    }

    private func clearPulse() {
        arrow.removeAllAnimations()
        ring.removeAllAnimations()
        hit.removeAllAnimations()
    }
    func conceal() {
        clearPulse()
        if isVisible {orderOut(nil)}
    }
}
