@testable import AssistantShortcutKit
import Carbon.HIToolbox
import Foundation
import Testing

@MainActor struct ShortcutTests {
    let open = Chord(code: 5, modifiers: UInt32(controlKey | optionKey | shiftKey), label: "G")
    let other = Chord(code: 2, modifiers: UInt32(cmdKey | shiftKey), label: "D")

    @Test func validatesLabelsCodesAndModifiers() {
        #expect(open.valid)
        #expect(open.display == "⌃⌥⇧G")
        #expect(!Chord(code: 5, modifiers: 0, label: "G").valid)
        #expect(!Chord(code: 5, modifiers: UInt32(shiftKey), label: "G").valid)
        #expect(!Chord(code: 999, modifiers: UInt32(cmdKey), label: "G").valid)
        #expect(!ShortcutPlan(open: open, stop: Chord(code: open.code, modifiers: open.modifiers, label: "Other")).valid)
        #expect(!ShortcutPlan(retain: true).valid)
        let spotlight = Chord(code: UInt32(kVK_Space), modifiers: UInt32(cmdKey), label: "Space")
        let input = Chord(code: UInt32(kVK_Space), modifiers: UInt32(controlKey), label: "Space")
        #expect(spotlight.conflictHint.contains("Spotlight"))
        #expect(input.conflictHint.contains("Input Sources"))
    }

    @Test func failedSecondRegistrationRollsBackTheFirst() {
        var registered = Set<UInt32>()
        let denied = Chord(code: 49, modifiers: UInt32(cmdKey), label: "Space")
        let bank = ShortcutBank(add: { chord, id in
            guard !chord.matches(denied) else { return false }
            registered.insert(id)
            return true
        }, remove: { registered.remove($0) })
        let original = ShortcutPlan(open: open, revision: 1)
        #expect(bank.install(original) == .applied)
        let before = registered
        #expect(bank.install(.init(open: other, stop: denied, revision: 2)) == .conflict)
        #expect(registered == before)
        #expect(bank.plan == original)
        #expect(bank.press(1, down: true) == .reveal)
        bank.releaseAll()
        #expect(registered.isEmpty)
    }

    @Test func heldChordFiresOnceUntilRelease() {
        let bank = ShortcutBank(add: { _, _ in true }, remove: { _ in })
        #expect(bank.install(.init(open: open, revision: 1)) == .applied)
        let held = (0..<120).compactMap { _ in bank.press(1, down: true) }
        #expect(held == [.reveal])
        #expect(bank.press(1, down: false) == nil)
        #expect(bank.press(1, down: true) == .reveal)
        #expect(bank.press(2, down: true) == .stop)
        #expect(bank.press(500, down: true) == nil)
    }

    @Test func busyControlSpaceLeavesAlternateAndStopUsable() {
        var keys: [String: UInt32] = [:]
        let bank = ShortcutBank(add: { key, id in
            guard !key.matches(.controlSpace) else { return false }
            keys[key.display] = id
            return true
        }, remove: { id in keys = keys.filter { $0.value != id } })
        #expect(bank.install(.init(open: .controlSpace, revision: 1)) == .conflict)
        #expect(bank.install(.init(open: .alternateSpace, revision: 1)) == .applied)
        #expect(bank.install(.init(open: .controlSpace, revision: 2)) == .conflict)
        #expect(bank.press(keys["⌃⇧Space"] ?? 0, down: true) == .reveal)
        #expect(bank.press(keys[Chord.defaultStop.display] ?? 0, down: true) == .stop)
        bank.releaseAll()
        #expect(keys.isEmpty)
    }

    @Test func disconnectRetainsOnlyExplicitOpener() {
        for keep in [false, true] {
            var registered = Set<UInt32>()
            let bank = ShortcutBank(add: { _, id in registered.insert(id).inserted }, remove: { registered.remove($0) })
            let start = ShortcutPlan(open: open, retain: keep, revision: 8)
            #expect(bank.install(start) == .applied)
            bank.disconnect()
            #expect(registered == (keep ? [1] : []))
            #expect(bank.press(2, down: true) == nil)
            #expect(bank.press(1, down: true) == (keep ? .reveal : nil))
            #expect(bank.install(.init(open: other, revision: 7)) == .stale)
            #expect(bank.plan == start.disconnected)
        }
    }

    @Test func newerRevisionRequiredForAnyChange() {
        var count = 0
        let bank = ShortcutBank(add: { _, _ in count += 1; return true }, remove: { _ in count -= 1 })
        let current = ShortcutPlan(open: open, revision: 3)
        #expect(bank.install(current) == .applied)
        #expect(bank.install(current) == .applied)
        #expect(bank.install(.init(open: other, revision: 3)) == .stale)
        #expect(count == 2)
        bank.disconnect()
        #expect(bank.install(current) == .stale)
        #expect(count == 0)
        #expect(bank.install(.init(open: other, revision: 4)) == .applied)
        #expect(count == 2)
    }

    @Test func pendingLaunchIsConsumedOnceAndOldTimersDoNotCancelNewPresses() throws {
        let plan = ShortcutPlan(open: open, retain: true, revision: 1)
        var launch = ShortcutLaunch()
        func consume(_ candidate: ShortcutPlan) -> Bool { launch.take(candidate) }
        func begin(_ candidate: ShortcutPlan) -> UUID? { launch.begin(candidate) }
        #expect(!consume(plan))
        #expect(begin(.init(open: open)) == nil)
        let first = try #require(begin(plan.disconnected))
        #expect(begin(plan.disconnected) == nil)
        #expect(consume(plan))
        #expect(!consume(plan))
        let second = try #require(begin(plan.disconnected))
        launch.cancel(first)
        #expect(consume(plan))
        launch.cancel(second)
        let timedOut = try #require(begin(plan.disconnected))
        launch.cancel(timedOut)
        #expect(!consume(plan))
        #expect(begin(plan.disconnected) != nil)
        #expect(!consume(.init(open: other, retain: true, revision: 2)))
        #expect(!consume(plan))
    }

    @Test func clearingOpenerRetiresItAndRemovesRetention() {
        var removed: [UInt32] = []
        let bank = ShortcutBank(add: { _, _ in true }, remove: { removed.append($0) })
        var plan = ShortcutPlan(open: open, retain: true, revision: 1)
        #expect(bank.install(plan) == .applied)
        plan[.reveal] = nil
        plan.revision += 1
        #expect(!plan.retain)
        #expect(bank.install(plan) == .applied)
        #expect(removed == [1])
        #expect(bank.press(1, down: true) == nil)
        #expect(bank.press(2, down: true) == .stop)
    }
}

/// Exercises the real two-way XPC interface without touching the user's shortcuts.
private final class ShortcutFixture: NSObject, NSXPCListenerDelegate, RegistrationChannel {
    #if DEBUG
    func testReopen(_ revision: Int, reply: @escaping (Bool) -> Void) { reply(false) }
    #endif
    let stale: Bool
    init(stale: Bool) { self.stale = stale }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection peer: NSXPCConnection) -> Bool {
        peer.exportedInterface = NSXPCInterface(with: RegistrationChannel.self)
        peer.exportedObject = self
        peer.remoteObjectInterface = NSXPCInterface(with: ShortcutReceiver.self)
        peer.resume()
        return true
    }

    func ping(_ token: String, version: Int, reply: @escaping (String, Int) -> Void) {
        reply(token, HelperChannel.version)
    }

    func apply(_ bytes: Data, parentBookmark: Data, version: Int, reply: @escaping (Int, Int) -> Void) {
        #expect(parentBookmark.isEmpty)
        guard version == HelperChannel.version,
              let plan = try? JSONDecoder().decode(ShortcutPlan.self, from: bytes), plan.valid,
              let receiver = NSXPCConnection.current()?.remoteObjectProxy as? ShortcutReceiver else {
            reply(BindingResult.invalid.rawValue, -1)
            return
        }
        reply(BindingResult.applied.rawValue, stale ? plan.revision - 1 : plan.revision)
        if !stale {
            receiver.receive(-1, revision: plan.revision, sent: 123)
            receiver.receive(ShortcutIntent.reveal.rawValue, revision: plan.revision, sent: 123)
            receiver.receive(ShortcutIntent.stop.rawValue, revision: plan.revision, sent: 123)
        }
    }
}

extension ShortcutTests {
    @Test func roundTripRejectsStaleRepliesAndIgnoresUnknownIntents() async throws {
        for stale in [false, true] {
            let fixture = ShortcutFixture(stale: stale)
            let listener = NSXPCListener.anonymous()
            listener.delegate = fixture
            listener.resume()
            var events: [ShortcutIntent] = []
            let client = ShortcutClient(connection: NSXPCConnection(listenerEndpoint: listener.endpoint), receive: {
                intent, revision, sent in
                #expect(sent == 123)
                #expect(revision == 42)
                events.append(intent)
            }, lost: { Issue.record("Fixture disconnected before cleanup") })
            defer {
                client.invalidate()
                listener.invalidate()
                withExtendedLifetime(fixture) {}
            }
            let result = await client.apply(ShortcutPlan(open: open, revision: 42))
            #expect(result == (stale ? .stale : .applied))
            if !stale {
                for _ in 0..<100 where events.count < 2 {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            #expect(events == (stale ? [] : [.reveal, .stop]))
        }
    }
}

@Test func onlyTheExactContainingAppMatches() {
    let parent = URL(fileURLWithPath: "/test/Parent.app")
    let helper = parent.appendingPathComponent("Contents/SharedSupport/DesktopAssistantHelper.app")
    #expect(HelperChannel.isContainingApp(parent, helper: helper))
    #expect(!HelperChannel.isContainingApp(URL(fileURLWithPath: "/other/Parent.app"), helper: helper))
    #expect(!HelperChannel.isContainingApp(parent, helper: parent.appendingPathComponent("Contents/SharedSupport/Other.app")))
    #expect(!HelperChannel.isContainingApp(URL(fileURLWithPath: "/test"), helper: helper))
}

extension ShortcutTests {
    @Test func controlSpaceConflictAndLocalHandoverPreserveOwnership() {
        var registered = Set<UInt32>()
        let bank = ShortcutBank(add:{ chord,id in
            guard !chord.matches(.controlSpace) else { return false }
            registered.insert(id)
            return true
        },remove:{ registered.remove($0) })
        #expect(Chord.controlSpace.display == "⌃Space")
        #expect(Chord.alternateSpace.display == "⌃⇧Space")
        #expect(bank.install(.init(open:.controlSpace,revision:1)) == .conflict)
        #expect(registered.isEmpty)
        #expect(bank.install(.init(open:.alternateSpace,revision:1)) == .applied)
        #expect(registered.count == 2)
        #expect(bank.install(.init(open:.controlSpace,revision:2)) == .conflict)
        #expect(bank.plan.open == .alternateSpace)
        bank.releaseAll()
        #expect(registered.isEmpty)
        #expect(bank.install(.init(open:.alternateSpace,revision:1)) == .applied)
        #expect(registered.count == 2)
    }
}
