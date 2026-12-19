#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct WindowMoveRecoveryTests {
    private final class Surface: WindowSurface {
        typealias Window = WindowWorkspacePolicy.Window
        var frame = CGRect(x: 40, y: 60, width: 480, height: 320)
        var rows = WindowWorkspaceRows<Int>()
        var reads = 0
        var attempts = [Int]()
        var sent = [Int]()
        var moves = 1
        var currentID: UInt32 = 12
        var currentPID: pid_t = 34
        var replaceControl = false
        var revealSecondButton = false
        var fieldValue: String?
        var dispatchError: Error?
        var verificationError: Error?

        func readWindow() async throws -> WindowSample {
            reads += 1
            if !sent.isEmpty, let verificationError { throw verificationError }
            let previous = Window(id: 12, pid: 34, bounds: frame)
            if fieldValue != nil, reads == 2 { frame = frame.offsetBy(dx: -1920, dy: 120) }
            if let original = WindowWorkspace.movePreflight?.takeFieldWindow(previous) {
                try WindowWorkspace.checkActionFrame(original, current: Window(id: 12, pid: 34, bounds: frame))
            }
            let box = CGRect(x: frame.minX + 20, y: frame.minY + 40, width: 100, height: 30)
            let control: WindowWorkspacePolicy.Control
            if let fieldValue {
                control = .init(role: "AXTextField", title: "City", bounds: box, writable: true, value: fieldValue)
            } else {
                control = .init(role: "AXButton", title: "Increment", bounds: box,
                                enabled: sent.isEmpty, actions: ["AXPress"])
            }
            let identity = replaceControl && reads > 1 ? 43 : 42
            var entries = [WindowWorkspaceRows<Int>.Entry(identity: identity, control: control)]
            if revealSecondButton && reads > 1 {
                let other = WindowWorkspacePolicy.Control(role: "AXButton", title: "Decrement",
                    bounds: box.offsetBy(dx: 120, dy: 0), enabled: true, actions: ["AXPress"])
                entries.append(.init(identity: 44, control: other))
            }
            let text = try rows.publish(entries)
            var readback = rows.readback
            readback.windowBounds = frame
            return .init(image: Data([1]), text: text, size: frame.size, readback: readback)
        }

        func press(_ index: Int) async throws {
            attempts.append(index)
            let observed = Window(id: 12, pid: 34, bounds: frame)
            if attempts.count <= moves { frame = frame.offsetBy(dx: -1920, dy: 120) }
            try WindowWorkspace.checkActionFrame(observed, current: Window(id: currentID, pid: currentPID, bounds: frame))
            _ = try rows.lookup(index, .press)
            sent.append(index)
            if let dispatchError { throw dispatchError }
        }
        func set(_ index: Int, value: String) async throws {
            attempts.append(index)
            _ = try rows.lookup(index, .set(value))
            sent.append(index)
            fieldValue = value
        }
        func scroll(_ index: Int, down: Bool) async throws { throw WindowPlanError.unsupported }
        func close() {}
    }

    private func run(_ surface: Surface) async -> WindowAgent {
        let job = WindowAgent(target: .init(id: 12, pid: 34, name: "Fixture"), surface: surface,
                              provider: "Fixture", profileID: nil, external: false, smartBinding: true)
        let goal = surface.fieldValue == nil ? "Press Increment" : #"Set City to "River""#
        job.run(goal) { _, _, _ in
            Issue.record("The exact control should bind locally")
            throw WindowPlanError.invalid
        }
        await job.waitUntilDone()
        return job
    }

    @Test func movedWindowRequiresFreshRowsBeforeItsOnlyDelivery() async {
        let surface = Surface()
        let job = await run(surface)
        #expect(job.complete && job.steps == 1 && job.calls == 0)
        #expect(surface.attempts == [1, 2] && surface.sent == [2])
        #expect(surface.reads == 3)
    }

    @Test func secondMoveStopsEvenBeforeAnyDelivery() async {
        let surface = Surface()
        surface.moves = 2
        let job = await run(surface)
        #expect(!job.complete && surface.attempts == [1, 2])
        #expect(surface.sent.isEmpty && surface.reads == 2)
    }

    @Test(arguments: [false, true])
    func plannerReceivesOnlyFreshRowsAndCannotReuseThePreviousIndex(_ reuse: Bool) async {
        let surface = Surface()
        let job = WindowAgent(target: .init(id: 12, pid: 34, name: "Fixture"), surface: surface,
                              provider: "Fixture", profileID: nil, external: false)
        var calls = 0
        job.run("Press Increment") { input, _, _ in
            calls += 1
            if calls == 1 { return #"{"actions":[{"type":"press","index":1}]}"# }
            if calls == 2 {
                #expect(input.contains("[#2] AXButton") && !input.contains("[#1]"))
                if reuse { return #"{"actions":[{"type":"press","index":1}]}"# }
                return #"{"actions":[{"type":"press","index":2}]}"#
            }
            return #"{"finish":"done","message":"Done."}"#
        }
        await job.waitUntilDone()
        if reuse {
            #expect(!job.complete && calls == 2 && surface.attempts == [1] && surface.sent.isEmpty)
        } else {
            #expect(job.complete && calls == 3 && surface.attempts == [1, 2] && surface.sent == [2])
        }
    }

    @Test(arguments: [
        #"{"actions":[{"type":"press","index":3}]}"#,
        #"{"actions":[{"type":"press","index":2},{"type":"press","index":3}]}"#,
        #"{"finish":"done","message":"Done."}"#
    ])
    func movedWindowCannotRedirectExpandOrSkipTheRefusedPress(_ replacement: String) async {
        let surface = Surface()
        surface.revealSecondButton = true
        let job = WindowAgent(target: .init(id: 12, pid: 34, name: "Fixture"), surface: surface,
                              provider: "Fixture", profileID: nil, external: false)
        var calls = 0
        job.run("Press Increment") { input, _, _ in
            calls += 1
            if calls == 1 { return #"{"actions":[{"type":"press","index":1}]}"# }
            #expect(input.contains("[#2] AXButton") && input.contains("[#3] AXButton"))
            return replacement
        }
        await job.waitUntilDone()
        #expect(!job.complete && calls == 2 && surface.reads == 2)
        #expect(surface.attempts == [1] && surface.sent.isEmpty)
    }

    @Test func fieldMoveDuringTheExtraPreflightRequiresANewEmptyFieldCheck() async {
        let surface = Surface()
        surface.fieldValue = ""
        let job = await run(surface)
        #expect(job.complete && job.calls == 0 && surface.fieldValue == "River")
        #expect(surface.attempts == [2] && surface.sent == [2])
        #expect(surface.reads == 5)
    }

    @Test func replacementWindowProcessOrButtonCannotInheritTheAction() async {
        for change in ["window", "process", "button"] {
            let surface = Surface()
            if change == "window" { surface.currentID = 13 }
            if change == "process" { surface.currentPID = 35 }
            surface.replaceControl = change == "button"
            let job = await run(surface)
            #expect(!job.complete && surface.attempts == [1] && surface.sent.isEmpty)
            #expect(surface.reads == (change == "button" ? 2 : 1))
        }
    }

    @Test func dispatchAndReadbackFailuresNeverReplan() async {
        let failures: [Error] = [WindowWorkspace.Failure.uncertain, WindowWorkspace.Failure.stale,
                                 WindowPlanError.expired, CancellationError()]
        for failure in failures {
            for afterDispatch in [false, true] {
                let surface = Surface()
                surface.moves = 0
                if afterDispatch { surface.verificationError = failure }
                else { surface.dispatchError = failure }
                let job = await run(surface)
                #expect(!job.complete && surface.attempts == [1] && surface.sent == [1])
                #expect(surface.reads == (afterDispatch ? 2 : 1))
            }
        }
    }
}
#endif
