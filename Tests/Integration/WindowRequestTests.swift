#if SWIFT_PACKAGE
import AppKit
import AssistantControl
import AssistantCore
import AssistantScreenText
import Testing
@testable import DesktopAssistant

@MainActor struct WindowRequestTests {
    typealias Display = WindowScreens.Display
    let main = Display(id: 42, bounds: CGRect(x: 0, y: 0, width: 3440, height: 1440),
                       area: CGRect(x: 0, y: 30, width: 3440, height: 1410))
    let mac = Display(id: 7, bounds: CGRect(x: -1728, y: 0, width: 1728, height: 1117),
                      area: CGRect(x: -1728, y: 33, width: 1728, height: 1084))
    let above = Display(id: 88, bounds: CGRect(x: 520, y: -1080, width: 1920, height: 1080),
                        area: CGRect(x: 570, y: -1055, width: 1870, height: 1002))
    var pair: WindowScreens { WindowScreens(main: main.id, displays: [mac,main], locked: false) }
    var triple: WindowScreens { WindowScreens(main: main.id, displays: [mac,main,above], locked: false) }

    private func rightScreen(_ id: CGDirectDisplayID, y: CGFloat, height: CGFloat, gap: CGFloat = 0) -> Display {
        let bounds = CGRect(x: main.bounds.maxX + gap, y: y, width: 1000, height: height)
        return Display(id: id, bounds: bounds, area: bounds)
    }

    func observation(_ screen: Display, _ rect: CGRect, screens: WindowScreens? = nil,
                     pid: pid_t = 32, window: Int = 10, focus: Int = 8) -> AgentFrame {
        let lease = FocusLease(pid: pid, window: window, bounds: rect, focus: focus)
        return AgentFrame(space: PictureSpace(displayID: screen.id, bounds: screen.bounds, size: screen.bounds.size),
                          time: 1, image: Data([255,216,0,255,217]),
                          ax: WindowText(lease: lease, nodes: [], partial: false), app: "Fixture", pointer: .zero,
                          workArea: screen.area, windowScreens: screens ?? pair)
    }

    @Test func explicitRequestsAndOrdinaryTilingAreDistinct() throws {
        let cases: [(String, WindowPlacement)] = [
            ("Move this window to the other display", .otherDisplay),
            ("Hey Cloudy, can you move the current window onto my other screen?", .otherDisplay),
            ("Put the active window on another monitor", .otherDisplay),
            ("Move this window back to the main display", .mainDisplay),
            ("Please move the frontmost window to the primary monitor", .mainDisplay),
            ("Make this window smaller", .shrink),
            ("Shrink the active window", .shrink),
            ("Could you make my current window a little smaller?", .shrink),
            ("Move this window to the left half of the display", .left),
            ("Move the Fixture window to the left half of this monitor", .left),
            ("Move the window to the right half", .right),
            ("Snap left", .left), ("Maximize this window", .fill)
        ]
        for (goal, expected) in cases {
            let words = try #require(NativeShortcut.words(goal))
            #expect(AgentEvidence.placement(words, app: "Fixture", direct: true) == expected)
            #expect(AgentEvidence.matchesPlacement(expected.rawValue, goal: goal, app: "Fixture"))
            let checked = AgentLoop.checkedProposal("window " + expected.rawValue, goal: goal,
                                                     frame: observation(main, main.area))
            #expect(checked == "window " + expected.rawValue + "\nfinish [verify]\n")
        }
    }

    @Test func directionalRequestsRequireTheWindowAndTheMonitor() throws {
        let cases: [(String, WindowPlacement, Display)] = [
            ("Move this window to the left display", .leftDisplay, main),
            ("Move this window to the right monitor", .rightDisplay, mac),
            ("Send the active window to the screen on the left", .leftDisplay, main),
            ("Put my window on the monitor to my right", .rightDisplay, mac),
            ("Place the frontmost window on the upper display", .aboveDisplay, main),
            ("Move this window to the display above", .aboveDisplay, main),
            ("Move the window to the lower screen", .belowDisplay, above),
            ("Move this window to the monitor below", .belowDisplay, above)
        ]
        for (goal, action, source) in cases {
            let frame = observation(source, source.area, screens: triple)
            let words = try #require(NativeShortcut.words(goal))
            #expect(AgentEvidence.explicitPlacement(words) == action)
            #expect(AgentEvidence.placement(words, app: frame.app, direct: true) == action)
            let command = "window " + action.rawValue
            #expect(AgentLoop.checkedProposal(command, goal: goal, frame: frame) == command + "\nfinish [verify]\n")
        }
        let frame = observation(main, main.area, screens: triple)
        let half = "Move this window to the left half of the display"
        #expect(AgentLoop.checkedProposal("window left-display", goal: half, frame: frame) == nil)
        #expect(AgentLoop.checkedProposal("window left", goal: "Move this window to the left monitor", frame: frame) == nil)
    }

    @Test func noInferredSubjectDestinationOrPercentage() throws {
        let frame = observation(main, main.area)
        for goal in ["Make it smaller", "Make this smaller", "Make the text smaller", "Shrink",
                     "Shrink this tab", "Shrink the Safari window", "Make this window 50% smaller",
                     "Don't shrink this window", "Shrink this window and close it", "Window shrink",
                     "Move this to the left display", "Move this tab to the right monitor",
                     "Move the Fixture window to the left screen", "Move the Safari window to the left half of the display",
                     "Move this window to the left-display", "Move this window to the top left monitor",
                     "Move this window to the display above then shrink it",
                     "Move this window to the left monitor or right monitor",
                     "Move this to the other display", "Move the other window to the main display",
                     "Move this tab to the other display", "Move the Fixture window to the other display",
                     "Move this window to the other display then maximize it",
                     "Move this window to the main display or the other display",
                     "Move this window to the main display's left half", "Move this window to display 2",
                     "Move this window to the main-display", "Move the window to the other-display"] {
            let words = try #require(NativeShortcut.words(goal))
            #expect(AgentEvidence.placement(words, app: frame.app, direct: true) == nil, Comment(rawValue: goal))
            for action in WindowPlacement.allCases where action.requiresExplicitWindow {
                #expect(AgentLoop.checkedProposal("window " + action.rawValue, goal: goal, frame: frame) == nil)
            }
        }
        for raw in ["window other-display right", "window shrink 50", "window next-display",
                    "window main-display\nclick", "window shrink\nwindow shrink"] {
            #expect(AgentLoop.checkedProposal(raw, goal: "Shrink this window", frame: frame) == nil)
        }
        for action in WindowPlacement.allCases where action.requiresExplicitWindow {
            #expect(!frame.layoutDescription.contains(action.rawValue))
        }
    }

    @Test func transferPreservesPointSizeOrClampsToVisibleArea() throws {
        let original = CGRect(x: 500, y: 111, width: 901, height: 441)
        let moved = try WindowPlacement.otherDisplay.plan(in: observation(main, original))
        #expect(moved.destination == mac)
        #expect(moved.target == CGRect(x: -1315, y: 354, width: 901, height: 441))
        let back = try WindowPlacement.mainDisplay.plan(in: observation(mac, moved.target, screens: triple))
        #expect(back.destination == main)
        #expect(back.target == CGRect(x: 1269, y: 514, width: 901, height: 441))
        let already = try WindowPlacement.mainDisplay.plan(in: observation(main, original, screens: triple))
        #expect(already.target == original)
        let large = try WindowPlacement.otherDisplay.plan(in: observation(main, main.area))
        #expect(large.target == mac.area)
        let vertical = WindowScreens(main: main.id, displays: [above,main], locked: false)
        let up = try WindowPlacement.otherDisplay.plan(in: observation(main, original, screens: vertical))
        #expect(up.target == CGRect(x: 1054, y: -775, width: 901, height: 441))
        #expect(above.area.contains(up.target))
    }

    @Test func neighborsRankByEdgeGapThenOverlapThenCenterRegardlessOfOrder() throws {
        let cases: [(Display, Display)] = [
            // A smaller gap wins even if very little of the edge is shared.
            (rightScreen(90, y: -499, height: 500), rightScreen(1, y: 1, height: 1400, gap: 50)),
            // More overlap beats closer center alignment at the same gap.
            (rightScreen(90, y: 0, height: 600), rightScreen(1, y: 600, height: 500)),
            // Both share 400 points of edge. Only the centers distinguish them.
            (rightScreen(90, y: 1000, height: 400), rightScreen(1, y: -600, height: 1000))
        ]
        for (best, other) in cases {
            for order in [[main, best, other], [other, main, best]] {
                let screens = WindowScreens(main: main.id, displays: order, locked: false)
                let frame = observation(main, main.area, screens: screens)
                let plan = try WindowPlacement.rightDisplay.plan(in: frame)
                #expect(plan.destination == best && plan.target == best.area)
                #expect(throws: WindowPlacement.Unavailable.ambiguous) { try WindowPlacement.otherDisplay.plan(in: frame) }
            }
        }
    }

    @Test func directionalTransfersRejectTiesCornersMirrorsAndMissingNeighbors() throws {
        let upper = rightScreen(2, y: 0, height: 720)
        let lower = rightScreen(3, y: 720, height: 720)
        let cases: [([Display], WindowPlacement.Unavailable)] = [
            ([], .single), ([mac, above], .noNeighbor),
            ([upper, lower], .ambiguous), ([lower, upper], .ambiguous),
            ([rightScreen(2, y: 1440, height: 800)], .noNeighbor),
            ([rightScreen(2, y: 1460, height: 800, gap: 20)], .noNeighbor),
            ([rightScreen(2, y: 0, height: 720, gap: -10), lower], .screens),
            ([upper, rightScreen(3, y: 0, height: 720)], .screens),
            ([upper, rightScreen(3, y: 710, height: 720)], .screens)
        ]
        for (others, issue) in cases {
            let screens = WindowScreens(main: main.id, displays: [main] + others, locked: false)
            let frame = observation(main, main.area, screens: screens)
            #expect(throws: issue) { try WindowPlacement.rightDisplay.plan(in: frame) }
        }
        let edge = observation(mac, mac.area, screens: triple)
        #expect(throws: WindowPlacement.Unavailable.noNeighbor) { try WindowPlacement.aboveDisplay.plan(in: edge) }
        #expect(throws: WindowPlacement.Unavailable.noNeighbor) { try WindowPlacement.leftDisplay.plan(in: edge) }
    }

    @Test func invalidAmbiguousOrLockedScreensCannotBeGuessed() throws {
        let initial = observation(main, main.area)
        let other = WindowPlacement.otherDisplay
        var missing = initial
        missing.windowScreens = nil
        #expect(throws: WindowPlacement.Unavailable.screens) { try other.plan(in: missing) }
        for (screens, issue) in [
            (WindowScreens(main: 42, displays: [main], locked: false), WindowPlacement.Unavailable.single),
            (triple, .ambiguous),
            (WindowScreens(main: 42, displays: [mac,main], locked: true), .locked),
            (WindowScreens(main: 42, displays: [mac,mac,main], locked: false), .screens),
            (WindowScreens(main: 0, displays: [mac,main], locked: false), .screens),
            (WindowScreens(main: 7, displays: [mac,above], locked: false), .screens)
        ] {
            let frame = observation(main, main.area, screens: screens)
            #expect(throws: issue) { try other.plan(in: frame) }
        }
        let split = CGRect(x: -250, y: 100, width: 500, height: 300)
        #expect(throws: WindowPlacement.Unavailable.window) { try other.plan(in: observation(main, split)) }
        #expect(throws: WindowPlacement.Unavailable.window) { try other.plan(in: observation(main, mac.area)) }
        #expect(throws: WindowPlacement.Unavailable.window) { try other.plan(in: observation(main, main.area, window: 0)) }
    }

    @Test func shrinkKeepsLocalCenterClampsEdgesAndUsesFreshStartingSize() throws {
        let original = CGRect(x: -1500, y: 200, width: 1000, height: 600)
        let first = try WindowPlacement.shrink.plan(in: observation(mac, original))
        #expect(first.target == CGRect(x: -1400, y: 260, width: 800, height: 480))
        let second = try WindowPlacement.shrink.plan(in: observation(mac, first.target))
        #expect(second.target == CGRect(x: -1320, y: 308, width: 640, height: 384))
        let outside = CGRect(x: -1800, y: 5, width: 300, height: 200)
        let edge = try WindowPlacement.shrink.plan(in: observation(mac, outside))
        #expect(edge.target == CGRect(x: -1728, y: 33, width: 240, height: 160))
        let tiny = CGRect(x: 20, y: 35, width: 8, height: 8)
        #expect(throws: WindowPlacement.Unavailable.size) {
            try WindowPlacement.shrink.plan(in: observation(main, tiny))
        }
    }

    @Test func writesUseTheAcceptedGeometryAndStopAtMinimumSize() async throws {
        let cases: [(WindowPlacement, CGRect, CGRect, Int)] = [
            (.shrink, main.area, main.area, 2), (.otherDisplay, main.area, mac.area, 2),
            (.mainDisplay, mac.area, main.area, 1), (.leftDisplay, main.area, mac.area, 2),
            (.rightDisplay, mac.area, main.area, 1), (.aboveDisplay, main.area, above.area, 2),
            (.belowDisplay, above.area, main.area, 1)
        ]
        for (placement, start, area, count) in cases {
            let target = try #require(WindowPlacement.target(placement, in: area, current: start))
            var rect = start
            var writes = [WindowPlacement.Change]()
            let result = try await placement.place(in: area, current: start, write: { change, before in
                #expect(rect == before)
                writes.append(change)
                switch change {
                case .resize(let size): rect.size = size
                case .move(let point): rect.origin = point
                }
                return .success
            }, read: { rect }, wait: { _ in })
            #expect(rect == target && area.contains(rect) && result.contains("verified"))
            #expect(writes.last == .move(target.origin))
            #expect(writes.count == count)
        }
        for action in [WindowPlacement.shrink,.otherDisplay,.leftDisplay] {
            var writes = 0
            let source = main.area
            let result = try await action.place(in: mac.area, current: source, write: { change, _ in
                writes += 1
                if case .move = change { Issue.record("Must not move after a refused resize") }
                return .success
            }, read: { source }, wait: { _ in })
            #expect(writes == 1 && result.contains("did not fit"))
        }
    }

    @Test func evidencePinsWindowDisplayAndOriginalGeometry() throws {
        let initial = observation(main, main.area)
        let cmd = try #require(CommandParser.parse("window other-display", size: main.bounds.size, pointer: .zero).first)
        let evidence = try #require(AgentEvidence(command: cmd, frame: initial))
        let arrived = observation(mac, mac.area)
        #expect(evidence.compare(to: arrived) == .placementVerified)
        #expect(evidence.confirmedResult(in: arrived) == "Window positioned")
        var changed = arrived
        changed.workArea = mac.area.insetBy(dx: 30, dy: 0)
        for bad in [initial, changed, observation(main, mac.area), observation(mac, mac.area, screens: triple),
                    observation(mac, mac.area, pid: 44), observation(mac, mac.area, window: 15),
                    observation(mac, mac.area, focus: 9), observation(mac, mac.area.offsetBy(dx: 2, dy: 0))] {
            #expect(evidence.compare(to: bad).contradictsLayout)
            #expect(evidence.confirmedResult(in: bad) == nil)
        }
        let shrink = try #require(CommandParser.parse("window shrink", size: main.bounds.size, pointer: .zero).first)
        let reduced = try #require(AgentEvidence(command: shrink, frame: initial))
        #expect(reduced.confirmedResult(in: initial) == nil)
        let expected = CGRect(x: 344, y: 171, width: 2752, height: 1128)
        #expect(reduced.confirmedResult(in: observation(main, expected)) != nil)
        #expect(reduced.confirmedResult(in: observation(main, expected.insetBy(dx: 4, dy: 4))) == nil)
    }

    private struct NoCredentials: AgentCredentialStore {
        func load(_ id: AgentCredentialID) throws -> String { throw AgentFailure.blocked }
        func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
            throw AgentFailure.blocked
        }
        func remove(_ id: AgentCredentialID) throws { throw AgentFailure.blocked }
    }

    private func loop(_ world: SimulatedDesktop) -> AgentLoop {
        let memory = PlannerMemoryDefaults()
        let store = SettingsStore(defaults: memory)
        let profiles = AgentProfiles(owner: store.profile, defaults: memory, credentials: NoCredentials())
        let route = AgentRoute(store: store, profiles: profiles, custom: .codex)
        return AgentLoop(world: world, store: store, limit: 1, maxCalls: 0, route: route) { _,_,_ in
            Issue.record("Unexpected planner dispatch")
            throw AgentFailure.blocked
        }
    }

    private func checkSteps(_ steps: [(String, WindowPlacement, Display, CGRect)], in world: SimulatedDesktop) async throws {
        for (goal, action, display, rect) in steps {
            let count = world.performed.count
            let frames = world.frames
            world.afterCommand = { command, desktop in
                #expect(command.options["window"] == action.rawValue)
                desktop.displayID = display.id
                desktop.windowBounds = rect
            }
            let result = try await loop(world).run(goal, spoken: true, previous: "Select this text")
            #expect(result.completed && result.calls == 0 && result.steps == 1)
            #expect(world.performed.count == count + 1 && world.frames == frames + 2)
        }
    }

    @Test func directTransferBackAndShrinkEachNeedOneCommandAndFreshEvidence() async throws {
        let world = SimulatedDesktop()
        world.windowScreens = pair
        world.windowBounds = main.area
        let steps: [(String, WindowPlacement, Display, CGRect)] = [
            ("Move this window to the other display", .otherDisplay, mac, mac.area),
            ("Move this window back to the main display", .mainDisplay, main, CGRect(x: 856,y: 193,width: 1728,height: 1084)),
            ("Make this window smaller", .shrink, main, CGRect(x: 1029,y: 301,width: 1382,height: 867))
        ]
        try await checkSteps(steps, in: world)
        let done = try await loop(world).run("Move this window to the main display", spoken: false)
        #expect(done.outcome == .already && done.calls == 0)
        #expect(world.performed.count == steps.count && world.frames == 7)
    }

    @Test func threeScreensMoveTheWholeWindowInAllFourDirectionsOncePerRequest() async throws {
        let world = SimulatedDesktop()
        world.windowScreens = triple
        world.windowBounds = CGRect(x: 500, y: 111, width: 901, height: 441)
        let centered = CGRect(x: 1269, y: 514, width: 901, height: 441)
        let steps: [(String, WindowPlacement, Display, CGRect)] = [
            ("Move this window to the left monitor", .leftDisplay, mac, CGRect(x: -1315, y: 354, width: 901, height: 441)),
            ("Move this window to the right display", .rightDisplay, main, centered),
            ("Move this window to the screen above", .aboveDisplay, above, CGRect(x: 1054, y: -775, width: 901, height: 441)),
            ("Move this window to the display below", .belowDisplay, main, centered)
        ]
        try await checkSteps(steps, in: world)
    }

    @Test func movingRightStopsAtTheFirstOfTwoNeighborsAndNeverRetries() async throws {
        let near = rightScreen(8, y: 0, height: 1440)
        let far = rightScreen(1, y: 0, height: 1440, gap: 1000)
        let row = WindowScreens(main: main.id, displays: [far, near, main], locked: false)
        for arrival in [near, far] {
            let world = SimulatedDesktop()
            world.windowScreens = row
            world.windowBounds = main.area
            world.afterCommand = { command, desktop in
                #expect(command.options["window"] == "right-display")
                desktop.displayID = arrival.id
                desktop.windowBounds = CGRect(x: arrival.bounds.minX, y: 15, width: 1000, height: 1410)
            }
            let result = try await loop(world).run("Move this window to the right display", spoken: false)
            if arrival == near { #expect(result.completed) }
            else { #expect(result.outcome == .blocked) }
            #expect(world.performed.count == 1 && result.calls == 0 && world.frames == 2)
        }
    }

    @Test func directionalRefusalsStopBeforeInputOrPlannerDispatch() async throws {
        let locked = WindowScreens(main: main.id, displays: triple.displays, locked: true)
        let tie = WindowScreens(main: main.id, displays: [main, rightScreen(2, y: 0, height: 720),
                                                         rightScreen(3, y: 720, height: 720)], locked: false)
        let right = "Move this window to the right display"
        let cases: [(WindowScreens?, String)] = [
            (nil, right), (triple, right), (locked, "Move this window to the left display"), (tie, right)
        ]
        for (screens, goal) in cases {
            let world = SimulatedDesktop()
            world.windowScreens = screens
            if screens == nil { world.workArea = CGRect(x: -1000, y: 24, width: 999, height: 741) }
            else { world.windowBounds = main.area }
            let result = try await loop(world).run(goal, spoken: false)
            #expect(result.outcome == (screens == tie ? .ask : .blocked))
            #expect(result.calls == 0 && world.performed.isEmpty && world.frames == 1)
        }
    }

    @Test func unavailableOrAmbiguousDisplayStopsWithoutModelOrInput() async throws {
        let one = WindowScreens(main: main.id, displays: [main], locked: false)
        let locked = WindowScreens(main: main.id, displays: pair.displays, locked: true)
        for screens in [one, locked, triple] {
            let world = SimulatedDesktop()
            world.windowScreens = screens
            world.windowBounds = main.area
            let result = try await loop(world).run("Move this window to the other display", spoken: false)
            #expect(result.outcome == (screens == triple ? .ask : .blocked))
            #expect(result.calls == 0 && world.performed.isEmpty && world.frames == 1)
        }
        let missing = SimulatedDesktop()
        missing.windowScreens = pair
        missing.windowBounds = main.area
        missing.windowID = 0
        let result = try await loop(missing).run("Make this window smaller", spoken: false)
        #expect(result.outcome == .blocked && result.calls == 0 && missing.performed.isEmpty)
    }

    @Test func retriesAndStaleFirstObservationCannotRetarget() async throws {
        let world = SimulatedDesktop()
        world.windowScreens = pair
        world.windowBounds = main.area
        let goal = "Move this window to the other display"
        let repeatLoop = loop(world)
        let original = try await world.observe().ax.lease
        await #expect(throws: AgentFailure.blocked) {
            try await repeatLoop.run(goal, spoken: false, repeatingTarget: original)
        }
        let staleLoop = loop(world)
        world.failedObservations = [.stale]
        await #expect(throws: AgentFailure.stale) { try await staleLoop.run(goal, spoken: false) }
        #expect(world.performed.isEmpty && world.frames == 3 && staleLoop.callCount == 0 && repeatLoop.callCount == 0)
    }

    @Test func noReplayOnWrongWindowMissedTargetOrStaleDelivery() async throws {
        for failure in ["window", "size", "display", "topology", "stale"] {
            let world = SimulatedDesktop()
            world.windowScreens = pair
            world.windowBounds = main.area
            world.afterCommand = { _, desktop in
                desktop.displayID = failure == "display" ? main.id : mac.id
                desktop.windowBounds = failure == "size" ? mac.area.insetBy(dx: 5, dy: 6) : mac.area
                if failure == "window" {desktop.windowID += 1}
                if failure == "topology" {desktop.windowScreens = triple}
            }
            world.staleAfterDelivery = failure == "stale"
            let task = loop(world)
            do {
                let result = try await task.run("Move this window to the other display", spoken: false)
                #expect(result.outcome == .blocked && failure != "stale")
            } catch AgentFailure.stale {
                #expect(failure == "stale")
            }
            #expect(world.performed.count == 1 && task.callCount == 0)
        }
    }

    @Test func aPlannerCannotInventARelativeAction() async throws {
        for (goal, reply) in [("Make it smaller", "shrink"), ("Move the tab to the other screen", "other-display"),
                              ("Move the tab to the left monitor", "left-display"),
                              ("Move to main", "main-display")] {
            let world = SimulatedDesktop()
            world.windowScreens = pair
            world.windowBounds = main.area
            let task = AgentLoop(world: world, store: SettingsStore(defaults: PlannerMemoryDefaults())) { _,_,emit in
                emit("window " + reply + "\nfinish [verify]\n", 0)
                return nil
            }
            await #expect(throws: AgentFailure.blocked) { try await task.run(goal, spoken: false) }
            #expect(world.performed.isEmpty)
        }
    }
}
#endif
