#if SWIFT_PACKAGE
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
import os
import AssistantScreenText
@testable import AssistantControl
@testable import DesktopAssistant

@MainActor struct DesktopInputTests {
    /// No Quartz objects, TIS queries, real clocks, permissions or displays.
    @MainActor private final class Fixture: DesktopInputDevice {
        let space = PictureSpace(displayID: 42, bounds: CGRect(x: -800, y: 100, width: 800, height: 600),
                                 size: CGSize(width: 1600, height: 900))
        var now = 10.0
        var doubleClickInterval = 0.5
        var interrupted = false
        var events: [DesktopEvent] = []
        var points: [CGPoint] = []
        var flags: [CGEventFlags] = []
        var times: [Double] = []
        var cursor: [(CGPoint, Double, Bool)] = []
        var sleeps: [Double] = []
        var stops = 0
        var checks = 0
        var shortcuts = 0
        var secure = false
        var emptyWindow = false
        var selectedText:String?
        var canInsert = false
        var stale = false
        var validTarget = true
        var failPreparing: DesktopEvent?
        var focusProbe: ((Bool, Bool, Bool) throws -> Void)?
        var beforePrepare: ((DesktopEvent, CGPoint) throws -> Void)?
        var postFailure: DesktopInputFailure?
        var onSleep: (() async throws -> Void)?
        var onInterrupt: (@MainActor @Sendable () -> Void)?

        func session(motion: String = "Instant", delay: Double = 0, press: Double = 0,
                     symbolic: Bool = true, guardButtonDown: @escaping @MainActor () throws -> Void = {}) throws -> DesktopInput {
            let input = DesktopInput(space: space, pointer: .zero, motion: motion,
                                     keyDelay: delay, pressMS: press, symbolic: symbolic, guardTarget: {
                self.checks += 1
                if !self.validTarget { throw DesktopInputFailure.focus }
            }, guardButtonDown: guardButtonDown, cursor: { self.cursor.append(($0, $1, $2)) }, device: self)
            try input.start()
            return input
        }

        func start(_ interrupt: @escaping @MainActor @Sendable () -> Void) throws { onInterrupt = interrupt }
        func stop() { stops += 1; onInterrupt = nil }
        func interrupt() { interrupted = true; onInterrupt?() }
        func validate(_ space: PictureSpace, keyboard: Bool, literal: Bool,commandChord:Bool) throws {
            if self.space != space || stale { throw DesktopInputFailure.display }
            if keyboard && secure { throw DesktopInputFailure.focus }
            if keyboard && emptyWindow && (!commandChord || literal) {throw DesktopInputFailure.focus}
            try focusProbe?(keyboard, literal, commandChord)
        }
        func insertSelectionIfSupported(_ text:String) throws -> Bool {
            guard canInsert else { return false }
            selectedText = text
            return true
        }
        func endText() {}
        func prepare(_ event: DesktopEvent, at point: CGPoint) throws -> DesktopPost {
            try beforePrepare?(event, point)
            if failPreparing == event { throw DesktopInputFailure.event }
            return { point, flags in
                self.events.append(event)
                self.points.append(point)
                self.flags.append(flags)
                self.times.append(self.now)
                if let error = self.postFailure { throw error }
            }
        }
        func key(_ name: String) throws -> DesktopKey {
            switch name {
            case "command", "cmd": DesktopKey(code: 55, flags: .maskCommand)
            case "shift": DesktopKey(code: 56, flags: .maskShift)
            case "left": DesktopKey(code: 123)
            case "a": DesktopKey(code: 0)
            case "t": DesktopKey(code: 17)
            case "+": DesktopKey(code: 24, flags: .maskShift)
            case "å": DesktopKey(code: 0, flags: .maskAlternate)
            case "right_bracket": DesktopKey(code: 30, flags: .maskAlternate)
            default: throw DesktopInputFailure.key
            }
        }
        func shortcut(_ name: String) throws -> DesktopKey {
            shortcuts += 1
            guard name == "spotlight" else { throw DesktopInputFailure.shortcut }
            return DesktopKey(code: 12, flags: [.maskCommand, .maskAlternate])
        }
        func sleep(_ seconds: Double) async throws {
            sleeps.append(seconds)
            now += seconds
            try await onSleep?()
        }
    }

    @Test func commandLayerMayUseOtherPositionsAndMustNotAddOptionToBrackets() async throws {
        let mapped=try MacInputDevice.findKey("t",commandLayer:true) {code,mods in
            (code==17 && mods==0) || (code==23 && mods==UInt32(cmdKey >> 8)) ? "t":nil
        }
        #expect(mapped==DesktopKey(code:23))
        let device=Fixture(),input=try device.session()
        defer {input.stop()}
        #expect(!input.supportsMenuKey("right_bracket",virtualKey:nil,shift:true))
        try await input.execute(command(.hold,"command"))
        try await input.execute(command(.hold,"shift"))
        do {try await input.execute(command(.press,"right_bracket"));Issue.record("Unexpected Option chord")}
        catch let error as DesktopInputFailure.AtLine {#expect(error.reason == .key && error.line==7)}
        #expect(!device.events.contains(.key(30,down:true,literal:nil)))
    }
    @Test func aMenuKeyCannotAddAHiddenKeyboardLayoutModifier() throws {
        let device=Fixture()
        let input=try device.session()
        defer {input.stop()}
        #expect(input.supportsMenuKey("t",virtualKey:17))
        #expect(!input.supportsMenuKey("+",virtualKey:24))
        #expect(!input.supportsMenuKey("å",virtualKey:0))
        #expect(input.supportsMenuKey("+",virtualKey:24,shift:true))
        #expect(input.supportsMenuKey("å",virtualKey:nil,option:true))
        #expect(!input.supportsMenuKey("å",virtualKey:1,option:true))
        #expect(device.events.isEmpty)
    }
    private func command(_ kind: DesktopCommand.Kind, _ name: String = "", _ numbers: [Double] = [],
                         to: CGPoint? = nil, text: String = "") -> DesktopCommand {
        var c = DesktopCommand(kind, line: 7)
        c.name = name
        c.numbers = numbers
        if let to { c.points = [to] }
        c.text = text
        return c
    }

    private func reject(_ input: DesktopInput, _ command: DesktopCommand) async {
        do {
            try await input.execute(command)
            Issue.record("Unexpected success")
        } catch let error as DesktopInputFailure.AtLine {
            #expect(error.line == command.line)
        } catch is CancellationError {
            // Stop or cancellation during a wait.
        } catch {
            Issue.record("Unexpected error type")
        }
    }

    @Test func taggedDeliveryAndLostTap() throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let gate = DesktopEventGate { calls.withLock { $0 += 1 } }
        let tags = try (0..<100).map { _ in try gate.token(release: false) }
        for tag in tags.reversed() { gate.observe(tag) }
        #expect(!gate.interrupted)
        gate.observe(tags[0])
        gate.observe(0)
        #expect(gate.interrupted)
        #expect(throws: DesktopInputFailure.self) { try gate.token(release: false) }
        _ = try gate.token(release: true)
        #expect(calls.withLock { $0 } == 1)
        let lost = DesktopEventGate {}
        lost.observe(nil)
        #expect(lost.interrupted)
        #expect(throws: DesktopInputFailure.self) { try lost.token(release: false) }
    }

    @Test func batchBoundaryReleasesKeysAndStillMonitorsInput() async throws {
        let f = Fixture()
        let input = try f.session()
        try await input.execute(command(.hold,"shift"))
        try input.releaseHeldInput()
        #expect(f.events.count == 2 && f.stops == 0)
        f.interrupt()
        #expect(input.interrupted && f.stops == 1)
        await reject(input,command(.click))
        #expect(f.events.count == 2)
    }
    @Test func passiveMotionLeavesIndependentPointerAloneButPhysicalActionsTakeOver() {
        let events=DesktopInputMonitor.takeoverEvents
        #expect(!events.contains(.mouseMoved))
        let expected:[CGEventType]=[.keyDown,.keyUp,.flagsChanged,.scrollWheel,.leftMouseDown,.leftMouseUp,
            .leftMouseDragged,.rightMouseDown,.rightMouseUp,.rightMouseDragged,.otherMouseDragged,.tabletPointer]
        for kind in expected {#expect(events.contains(kind))}
    }

    @Test func interruptionWhileAwaitingModelAndBetweenCommands() async throws {
        for hold in [false, true] {
            let f = Fixture()
            let input = try f.session()
            if hold { try await input.execute(command(.hold, "left")) }
            f.interrupt()
            #expect(input.interrupted)
            #expect(f.stops == 1)
            await reject(input, command(.click))
            input.stop()
            #expect(f.stops == 1)
            #expect(f.events.count == (hold ? 2 : 0))
        }
    }

    @Test func calibratedMovementAndExactDestination() async throws {
        let target = CGPoint(x: 1200, y: 0)
        for (motion, speed, expected) in [("Instant", [], 0.0), ("Balanced", [], 600.0 / 5200),
                                           ("Deliberate", [], 600.0 / 2600), ("Instant", [5200.0], 600.0 / 5200),
                                           ("Balanced", [5201.0], 0.0), ("Instant", [1200.0], 0.5)] {
            let f = Fixture()
            let input = try f.session(motion: motion)
            try await input.execute(command(.move, "", speed, to: target))
            #expect(abs(f.now - 10 - expected) < 0.000001)
            #expect(f.points.last == CGPoint(x: -200, y: 100))
            #expect(input.pointer == target)
            #expect(f.cursor.last?.0 == target)
            #expect(f.events.count == f.checks - 1)
            #expect((f.events.count == 1) == (expected == 0))
        }
    }

    @Test func windowShortcutsNeedNoTextFieldAndBareKeysStayBoundToFocus() async throws {
        let f = Fixture()
        f.emptyWindow = true
        let input = try f.session(press:50)
        defer {input.stop()}
        try await input.execute(command(.hold,"command"))
        try await input.execute(command(.press,"a"))
        try await input.execute(command(.release))
        #expect(f.events.count == 4 && f.cursor.isEmpty)
        for (action,secure) in [(command(.press,"a"),false),(command(.text,text:"draft"),false),(command(.hold,"command"),true)] {
            let other = Fixture()
            other.emptyWindow = true
            other.secure = secure
            let blocked = try other.session()
            do {try await blocked.execute(action); Issue.record("Command forwarded without the right focus")}
            catch let e as DesktopInputFailure.AtLine { #expect(e.reason == .focus) }
            #expect(other.events.isEmpty)
        }
    }
    @Test func activeBrowserWindowAllowsMoveClickAndCommandT() async throws {
        for (status, role) in [(AXError.noValue, "AXWindow"), (.attributeUnsupported, "AXWindow"),
                               (.success, "AXWindow"), (.success, "AXGroup")] {
            let f = Fixture()
            f.focusProbe = { keyboard, literal, chord in
                let source = try MacInputDevice.focusSource(status, keyboard: keyboard, literal: literal, commandChord: chord)
                if source != .pointer {
                    try MacInputDevice.checkFocus(window: source == .window, role: role, subrole: nil, protected: false)
                }
            }
            let input = try f.session()
            defer { input.stop() }
            try await input.execute(command(.move, to: CGPoint(x: 120, y: 150)))
            try await input.execute(command(.click))
            try await input.execute(command(.hold, "command"))
            try await input.execute(command(.press, "t"))
            try await input.execute(command(.release))
            #expect(f.events == [.move(nil), .button(.left, down: true, count: 1), .button(.left, down: false, count: 1),
                                 .key(55, down: true, literal: nil), .key(17, down: true, literal: nil),
                                 .key(17, down: false, literal: nil), .key(55, down: false, literal: nil)])
            #expect(f.flags[4].contains(.maskCommand))
            #expect(f.sleeps.isEmpty)
        }
    }

    @Test func onlyAbsentChildrenAllowWindowFallback() throws {
        for status in [AXError.noValue, .attributeUnsupported] {
            #expect(try MacInputDevice.focusSource(status, keyboard: true, literal: false, commandChord: true) == .window)
            for literal in [true, false] {
                #expect(throws: DesktopInputFailure.focusUnavailable) {
                    _ = try MacInputDevice.focusSource(status, keyboard: true, literal: literal, commandChord: false)
                }
            }
        }
        #expect(throws: DesktopInputFailure.focusUnavailable) {
            try MacInputDevice.checkFocus(window: true, role: "AXGroup", subrole: nil, protected: false)
        }
        #expect(throws: DesktopInputFailure.focusUnknown) {
            try MacInputDevice.checkFocus(window: false, role: "AXUnknown", subrole: nil, protected: nil)
        }
        func timedOut() throws -> Bool { throw DesktopInputFailure.focusBusy }
        #expect(throws: DesktopInputFailure.protectedFocus) {
            try MacInputDevice.checkFocus(window: false, role: "AXTextField", subrole: "AXSecureTextField", protected: timedOut())
        }
        #expect(throws: DesktopInputFailure.focusUnavailable) {
            _ = try MacInputDevice.focusSource(.apiDisabled, keyboard: false, literal: false, commandChord: false)
        }
    }

    @Test func commandWaitsForKnownRoleAndReleasesModifierOnFailure() async throws {
        for recovers in [false, true] {
            let f = Fixture()
            let input = try f.session()
            defer { input.stop() }
            try await input.execute(command(.hold, "command"))
            var attempts = 0
            f.focusProbe = { _, _, chord in
                #expect(chord)
                attempts += 1
                let role = recovers && attempts == 2 ? "AXGroup" : "AXUnknown"
                try MacInputDevice.checkFocus(window: false, role: role, subrole: nil, protected: false)
            }
            if recovers {
                try await input.execute(command(.press, "t"))
                try await input.execute(command(.release))
                #expect(f.events.count == 4 && f.flags[1].contains(.maskCommand))
            } else {
                await reject(input, command(.press, "t"))
                #expect(f.events.count == 2)
            }
            #expect(f.events.last == .key(55, down: false, literal: nil))
            #expect(attempts == 2 && f.sleeps == [0.020])
        }
    }

    @Test func hoverCanInvalidateFocusOrWindowOnceBeforeDown() async throws {
        for failWindow in [false, true] {
            let f = Fixture()
            let input = try f.session()
            defer { input.stop() }
            let target = CGPoint(x: 400, y: 300)
            try await input.execute(command(.move, to: target))
            var attempts = 0
            if failWindow {
                let global = f.space.global(target)
                f.beforePrepare = { event, point in
                    guard case .button(_, down: true, count: _) = event else { return }
                    #expect(point == global)
                    attempts += 1
                    if attempts == 1 { throw DesktopInputFailure.pointerWindow }
                }
            } else {
                f.focusProbe = { keyboard, literal, chord in
                    attempts += 1
                    _ = try MacInputDevice.focusSource(attempts == 1 ? .invalidUIElement : .success,
                                                       keyboard: keyboard, literal: literal, commandChord: chord)
                }
            }
            try await input.execute(command(.click))
            #expect(attempts == 2 && f.sleeps == [0.020])
            #expect(f.events == [.move(nil), .button(.left, down: true, count: 1), .button(.left, down: false, count: 1)])
        }
    }

    @Test func retryIsBoundedAndRechecksForegroundAndTakeover() async throws {
        for failure in [DesktopInputFailure.focusBusy, .interrupted, .focus, .protectedFocus] {
            let f = Fixture()
            let input = try f.session()
            f.focusProbe = { keyboard, literal, chord in
                _ = try MacInputDevice.focusSource(.cannotComplete, keyboard: keyboard, literal: literal, commandChord: chord)
            }
            f.onSleep = {
                if failure == .interrupted { f.interrupt() }
                if failure == .focus { f.validTarget = false }
                if failure == .protectedFocus {
                    f.focusProbe = { _, _, _ in
                        try MacInputDevice.checkFocus(window: false, role: "AXTextField", subrole: "AXSecureTextField", protected: nil)
                    }
                }
            }
            defer { f.onSleep = nil; input.stop() }
            do { try await input.execute(command(.click)); Issue.record("Unexpected click") }
            catch let error as DesktopInputFailure.AtLine { #expect(error.reason == failure) }
            #expect(f.events.isEmpty && f.sleeps == [0.020])
        }
    }

    @Test func uncertainPostIsNeverRetriedAndLateReleaseDoesNotRevalidate() async throws {
        let uncertain = Fixture()
        let first = try uncertain.session()
        uncertain.postFailure = .pointerWindow
        await reject(first, command(.click))
        #expect(uncertain.events == [.button(.left, down: true, count: 1)])
        #expect(uncertain.sleeps.isEmpty)

        let f = Fixture()
        let input = try f.session(press: 30)
        f.onSleep = { f.now += 0.050; f.validTarget = false }
        defer { f.onSleep = nil; input.stop() }
        try await input.execute(command(.click))
        await reject(input, command(.click))
        #expect(f.events == [.button(.left, down: true, count: 1), .button(.left, down: false, count: 1)])
    }

    @Test func visualFlightOnlySendsTheFinalHoverAndKeyboardNeverCreatesAPointer() async throws {
        let f = Fixture()
        let input = try f.session(motion:"Balanced",press:30)
        defer {input.stop()}
        input.useIndependentPointer(refreshHz:120)
        try await input.execute(command(.press,"a"))
        try await input.execute(command(.hotkey,"spotlight"))
        #expect(f.cursor.isEmpty)
        f.events.removeAll()
        let target = CGPoint(x:1234,y:580)
        try await input.execute(command(.move,to:target))
        #expect(f.events == [.move(nil)])
        #expect(f.cursor.count >= 4 && f.cursor.last?.0 == target)
        #expect(f.cursor.first?.0 == .zero && f.cursor.first?.2 == false)
        #expect(f.cursor.allSatisfy{!$0.2})
        #expect(f.points.last == f.space.global(target))
        try await input.execute(command(.drag,to:CGPoint(x:352,y:194)))
        #expect(f.events.filter{$0 == .move(.left)}.count>1)
        #expect(f.events.last == .button(.left,down:false,count:1))
        #expect(f.cursor.last?.2 == false)
    }
    @Test func livePaceChangesTravelWithoutChangingTheTarget() async throws {
        let f = Fixture()
        let input = try f.session(motion:"Balanced")
        defer {input.stop()}
        input.useIndependentPointer(refreshHz:120)
        let goal = CGPoint(x:1340,y:510)
        var elapsed:[Double] = []
        for (pace,p) in [(TaskPace.normal,goal),(.faster,.zero),(.slower,goal)] {
            input.pace = pace
            let started = f.now
            try await input.execute(command(.move,to:p))
            elapsed.append(f.now-started)
            #expect(input.pointer == p)
        }
        #expect(elapsed[1]<elapsed[0] && elapsed[0]<elapsed[2])
        #expect(f.events == [.move(nil),.move(nil),.move(nil)])
    }
    @Test func dragInterruptionAndDisplayLossBalanceExactlyOnce() async throws {
        for physical in [false, true] {
            let f = Fixture()
            let input = try f.session()
            f.onSleep = {
                if f.events.count >= 2 {
                    if physical { f.interrupt() } else { f.stale = true }
                }
            }
            await reject(input, command(.drag, "", [5201], to: CGPoint(x: 1200, y: 300)))
            f.onSleep = nil
            await reject(input, command(.click))
            #expect(f.events == [.button(.left, down: true, count: 1), .move(.left),
                                 .button(.left, down: false, count: 1)])
            #expect(f.points[1] == f.points[2])
            #expect(f.cursor.last?.2 == false)
            #expect(input.interrupted == physical)
            #expect(f.stops == 1)
        }
    }

    @Test func modifierFlagsAndReverseReleaseOnFailure() async throws {
        let f = Fixture()
        let input = try f.session()
        try await input.execute(command(.hold, "cmd"))
        try await input.execute(command(.hold, "shift"))
        try await input.execute(command(.hold, "middle"))
        await reject(input, command(.hold, "command"))
        input.stop()
        #expect(f.events == [.key(55, down: true, literal: nil), .key(56, down: true, literal: nil),
                             .button(.center, down: true, count: 1), .button(.center, down: false, count: 1),
                             .key(56, down: false, literal: nil), .key(55, down: false, literal: nil)])
        #expect(f.flags == [.maskCommand, [.maskCommand, .maskShift], [.maskCommand, .maskShift],
                            [.maskCommand, .maskShift], .maskCommand, []])
    }

    @Test func heldInputBlocksTextReviewAndShortcuts() async throws {
        for c in [command(.text, text: "x"), command(.hotkey, "spotlight"), command(.confirm, "", [30], to: .zero)] {
            let f = Fixture()
            let input = try f.session()
            try await input.execute(command(.hold, "shift"))
            await reject(input, c)
            #expect(f.events == [.key(56, down: true, literal: nil), .key(56, down: false, literal: nil)])
            #expect(f.shortcuts == 0)
        }
    }

    @Test func completedDragAndTargetLossDuringHold() async throws {
        let f = Fixture()
        let input = try f.session()
        try await input.execute(command(.drag, "", [1000], to: CGPoint(x: 1000, y: 0)))
        #expect(abs(f.now - 10.5) < 0.000001)
        #expect(f.events.first == .button(.left, down: true, count: 1))
        #expect(f.events.last == .button(.left, down: false, count: 1))
        #expect(f.points.last == CGPoint(x: -300, y: 100))
        try await input.execute(command(.hold, "cmd"))
        f.onSleep = { f.validTarget = false }
        await reject(input, command(.sleep, "", [5000]))
        f.onSleep = nil
        #expect(f.now < 10.56)
        #expect(f.events.last == .key(55, down: false, literal: nil))
    }

    @Test func clickScrollAngleAndExplicitArrowHold() async throws {
        let f = Fixture()
        let input = try f.session(press: 30)
        let commands = try CommandParser.parse("""
            angle -45
            move 120,150
            click right 2
            click right
            click
            scroll -12,7
            hold key left
            release
            """, size: f.space.size, pointer: .zero)
        for c in commands { try await input.execute(c) }
        #expect(f.events[1] == .button(.right, down: true, count: 1))
        #expect(f.events[4] == .button(.right, down: false, count: 2))
        #expect(f.events[5] == .button(.right, down: true, count: 3))
        #expect(f.events[7] == .button(.left, down: true, count: 1))
        #expect(f.events.suffix(3) == [.scroll(-12, 7), .key(123, down: true, literal: nil),
                                       .key(123, down: false, literal: nil)])
        #expect(f.points.allSatisfy { $0 == CGPoint(x: -740, y: 200) })
        #expect(f.cursor.last?.1 == -45)
        #expect(abs(f.now - 10.12) < 0.000001)
    }

    @Test func chordReleasesWithoutSendingNewInputToTheNextApp() async throws {
        let fixture = Fixture()
        let input = try fixture.session(press:30)
        try await input.execute(command(.hold,"command"))
        fixture.onSleep = {fixture.validTarget = false}
        try await input.execute(command(.press,"a"))
        try await input.execute(command(.release))
        #expect(fixture.events.suffix(2) == [.key(0,down:false,literal:nil),.key(55,down:false,literal:nil)])
        await reject(input,command(.text,text:"wrong target"))
        #expect(fixture.events.count == 4)
    }
    @Test func shortcutReleaseAcrossFocusChangeAndNativeSelection() async throws {
        let shortcut = Fixture()
        let first = try shortcut.session(press:30)
        shortcut.onSleep = { shortcut.validTarget = false }
        try await first.execute(command(.hotkey,"spotlight"))
        shortcut.onSleep = nil
        #expect(shortcut.events.count == 2)
        await reject(first,command(.text,text:"wrong target"))
        #expect(shortcut.events.count == 2)
        let field = Fixture()
        field.canInsert = true
        let second = try field.session()
        try await second.execute(command(.text,text:"a search"))
        #expect(field.selectedText == "a search" && field.events.isEmpty)
        field.secure = true
        await reject(second,command(.text,text:"restricted"))
        #expect(field.selectedText == "a search")
    }

    @Test func textDelayAndGraphemes() async throws {
        let literal = " a be\u{301}क🙂. Z"
        for delay in [0.0, 0.25] {
            let f = Fixture()
            let input = try f.session(delay: delay)
            try await input.execute(command(.text, text: literal))
            let chars = f.events.compactMap { event -> String? in
                if case .key(_, true, let value) = event { return value }
                return nil
            }
            #expect(chars == literal.map(String.init))
            #expect(f.events.count == literal.count * 2)
            #expect(f.sleeps.count == (delay == 0 ? 0 : literal.count * 2))
            #expect(abs(f.now - 10 - Double(literal.count) * delay / 500) < 0.000001)
        }
        let f = Fixture()
        let input = try f.session()
        try await input.execute(command(.text, text: "  "))
        #expect(f.events == [.key(0, down: true, literal: "  "), .key(0, down: false, literal: "  ")])
    }

    @Test func parsedUnicodeReachesSelectionOrWholeGraphemeEventsUnchanged() async throws {
        let suffix = " e\u{301} 👩🏽\u{200D}💻 می\u{200C}روم "
        for units in [80, 81] {
            let literal = String(repeating: "x", count: units - suffix.utf16.count) + suffix
            let quoted = String(decoding: try JSONEncoder().encode(literal), as: UTF8.self)
            for source in ["text \(literal)", "type #1 \(quoted)"] {
                let f = Fixture()
                f.canInsert = true
                let input = try f.session()
                defer { input.stop() }
                let commands = try CommandParser.parse(source, size: f.space.size, pointer: .zero)
                try await input.execute(commands[0])
                if units == 80 {
                    let inserted = try #require(f.selectedText)
                    #expect(Array(inserted.utf16) == Array(literal.utf16))
                    #expect(f.events.isEmpty)
                } else {
                    #expect(f.selectedText == nil)
                    let chunks = f.events.compactMap { event -> String? in
                        if case .key(_, true, let value) = event { return value }
                        return nil
                    }
                    #expect(chunks.map { Array($0.utf16) } == literal.map { Array($0.utf16) })
                }
            }
        }
    }

    @Test func directTextRejectsInvalidTailBeforeAnyInsertion() async throws {
        for prefix in ["x", String(repeating: "x", count: 81)] {
            for tail in ["\t", "\0", "\n", "\u{9F}", "\u{2029}", "\u{202E}", String(repeating: "\u{301}", count: 20)] {
                let f = Fixture()
                f.canInsert = true
                let input = try f.session()
                await reject(input, command(.text, text: prefix + tail))
                #expect(f.selectedText == nil && f.events.isEmpty)
            }
        }
    }

    @Test func protectionOrFocusChangeAfterFirstCharacter() async throws {
        for secure in [true, false] {
            let f = Fixture()
            let input = try f.session(delay: 0.25)
            f.onSleep = {
                if f.events.count == 2 {
                    f.secure = secure
                    f.validTarget = secure
                }
            }
            await reject(input, command(.text, text: "ab"))
            f.onSleep = nil
            #expect(f.events.count == 2)
            #expect(f.stops == 1)
        }
        #expect(!MacInputDevice.safeFocus(role: "AXTextField", subrole: "AXSecureTextField", protected: nil))
        #expect(!MacInputDevice.safeFocus(role: nil, subrole: nil, protected: false))
        #expect(!MacInputDevice.safeFocus(role: "AXTextArea", subrole: nil, protected: true))
        #expect(!MacInputDevice.safeFocus(role: "AXTextArea", subrole: nil, protected: "unknown"))
        #expect(MacInputDevice.safeFocus(role: "AXTextArea", subrole: nil, protected: false))
    }

    @Test func confirmationRejectsSiblingOrMovedWindowAfterCountdown() async throws {
        let bounds = CGRect(x:-780,y:120,width:750,height:560)
        let expected = FocusLease(pid:42,window:7,bounds:bounds,focus:3)
        for replacement in [FocusLease(pid:42,window:8,bounds:bounds,focus:3),
                            FocusLease(pid:42,window:7,bounds:bounds.offsetBy(dx:800,dy:-100),focus:3),
                            FocusLease(pid:42,window:7,bounds:nil,focus:3)] {
            let f = Fixture()
            var current = expected
            var checks = 0
            let input = try f.session(guardButtonDown:{
                checks += 1
                try AgentCapture.validateWindow(expected,current:current,focus:false)
            })
            defer { f.onSleep = nil; input.stop() }
            f.onSleep = { current = replacement }
            let confirm = command(.confirm,"",[200],to:CGPoint(x:400,y:300))
            await #expect(throws:AgentFailure.stale) { try await input.execute(confirm) }
            #expect(checks == 1 && f.stops == 1)
            #expect(f.events == [.move(nil)] && f.points == [CGPoint(x:-600,y:300)])
        }
    }

    @Test func childFocusChangeAllowsClickButSiblingBlocksSecondDownAfterPairedUp() async throws {
        let f = Fixture()
        let expected = FocusLease(pid:42,window:7,bounds:f.space.bounds,focus:3)
        var current = FocusLease(pid:42,window:7,bounds:f.space.bounds,focus:4)
        let input = try f.session(press:30,guardButtonDown:{
            try AgentCapture.validateWindow(expected,current:current,focus:false)
        })
        defer { f.onSleep = nil; input.stop() }
        f.onSleep = { current = FocusLease(pid:42,window:8,bounds:expected.bounds,focus:4) }
        var double = command(.click)
        double.options["count"] = "2"
        await #expect(throws:AgentFailure.stale) { try await input.execute(double) }
        #expect(f.events == [.button(.left,down:true,count:1),.button(.left,down:false,count:1)])
        #expect(f.stops == 1 && f.cursor.last?.2 == false)
    }

    @Test func staleWindowDuringPreflightRetryReleasesOnlyTheHeldModifier() async throws {
        let f = Fixture()
        var changed = false
        let input = try f.session(guardButtonDown:{ if changed {throw AgentFailure.stale} })
        defer { f.onSleep = nil; input.stop() }
        try await input.execute(command(.hold,"shift"))
        f.beforePrepare = { event,_ in
            if !changed,event == .button(.left,down:true,count:1) {throw DesktopInputFailure.pointerWindow}
        }
        f.onSleep = { changed = true }
        await #expect(throws:AgentFailure.stale) { try await input.execute(command(.click)) }
        #expect(f.sleeps == [0.020] && f.stops == 1)
        #expect(f.events == [.key(56,down:true,literal:nil),.key(56,down:false,literal:nil)])
    }

    @Test func confirmationCanStillBeCancelledDuringButtonPreflightRetry() async throws {
        let f = Fixture()
        let input = try f.session()
        defer { f.onSleep = nil; input.stop() }
        var retry = false
        f.beforePrepare = { event,_ in
            if !retry,event == .button(.left,down:true,count:1) {
                retry = true
                throw DesktopInputFailure.pointerWindow
            }
        }
        f.onSleep = { if retry {try await input.execute(command(.cancelConfirmation))} }
        let confirm = command(.confirm,"",[30],to:CGPoint(x:400,y:300))
        await #expect(throws:CancellationError.self) { try await input.execute(confirm) }
        #expect(retry && f.events == [.move(nil)] && f.stops == 1)
    }

    @Test func confirmCancelAndClock() async throws {
        let f = Fixture()
        let input = try f.session()
        try await input.execute(command(.sleep))
        try await input.execute(command(.wait, "", [10.25]))
        try await input.execute(command(.wait, "", [8]))
        try await input.execute(command(.confirm, "", [200], to: CGPoint(x: 40, y: 60)))
        #expect(abs(f.times[1] - 10.45) < 0.000001)
        #expect(f.events.last == .button(.left, down: false, count: 1))
        f.events.removeAll()
        f.onSleep = {
            if f.now >= 10.64 { try await input.execute(command(.cancelConfirmation)) }
        }
        await reject(input, command(.confirm, "", [200], to: .zero))
        f.onSleep = nil
        #expect(f.events == [.move(nil)])
    }

    @Test func stopAndCancellationDuringPress() async throws {
        for stop in [true, false] {
            let f = Fixture()
            let input = try f.session(press: 30)
            f.onSleep = {
                if stop { input.stop() } else { throw CancellationError() }
            }
            await reject(input, command(.press, "a"))
            f.onSleep = nil
            #expect(f.events == [.key(0, down: true, literal: nil), .key(0, down: false, literal: nil)])
            #expect(f.stops == 1)
        }
    }

    @Test func malformedOrUnsupportedCommandsNeverPost() async throws {
        for bad in [command(.move, "", [.nan], to: .zero), command(.drag, "", [0], to: .zero),
                    command(.scroll, "", [1.1]), command(.scroll, "", [.infinity]), command(.angle, "", [361]),
                    command(.move, to: CGPoint(x: 1600, y: 22)), command(.wait, "", [-1]),
                    command(.sleep, "", [.greatestFiniteMagnitude]), command(.release, "cmd"),
                    command(.finish), command(.press, "missing"), command(.confirm, "", [0], to: .zero)] {
            let f = Fixture()
            let input = try f.session()
            await reject(input, bad)
            #expect(f.events.isEmpty)
            #expect(f.stops == 1)
        }
        let f = Fixture()
        let input = try f.session()
        f.failPreparing = .button(.left, down: false, count: 1)
        await reject(input, command(.click))
        #expect(f.events.isEmpty)
    }

    @Test func spotlightRequiresAnActiveUnambiguousDefaultWhenOverridesAreMissing() throws {
        var stock:[String:Any] = [kHISymbolicHotKeyEnabled as String:true,
            kHISymbolicHotKeyCode as String:kVK_Space, kHISymbolicHotKeyModifiers as String:cmdKey]
        let key = try MacInputDevice.verifiedShortcut("spotlight",prefs:[:],active:[stock])
        #expect(key == DesktopKey(code:CGKeyCode(kVK_Space),flags:.maskCommand))
        for row:[String:Any] in [["enabled":false],["enabled":true],[:]] {
            #expect(throws:DesktopInputFailure.self) {
                try MacInputDevice.verifiedShortcut("spotlight",prefs:["64":row],active:[stock])
            }
        }
        #expect(throws:DesktopInputFailure.self) {
            try MacInputDevice.verifiedShortcut("spotlight",prefs:[:],active:[stock,stock])
        }
        stock[kHISymbolicHotKeyEnabled as String] = false
        #expect(throws:DesktopInputFailure.self) {
            try MacInputDevice.verifiedShortcut("spotlight",prefs:[:],active:[stock])
        }
    }

    @Test func layoutAndVerifiedSpotlightAssignment() async throws {
        let key = try MacInputDevice.findKey("é") { code, modifiers in
            code == 18 && modifiers == UInt32(optionKey >> 8) ? "é" : nil
        }
        #expect(key == DesktopKey(code: 18, flags: .maskAlternate))
        #expect(throws: DesktopInputFailure.self) { try MacInputDevice.findKey("é") { _, _ in nil } }
        #expect(MacInputDevice.symbolicIDs.count == 34)
        let flags: CGEventFlags = [.maskCommand, .maskAlternate]
        let record: [String: Any] = ["enabled": true, "value": ["type": "standard",
                                            "parameters": [65535, 12, Int(flags.rawValue)]] as [String: Any]]
        let active: [[String: Any]] = [["kHISymbolicHotKeyEnabled": true, "kHISymbolicHotKeyCode": 12,
                                         "kHISymbolicHotKeyModifiers": cmdKey | optionKey]]
        let mapped = try MacInputDevice.verifiedShortcut("spotlight", prefs: ["64": record], active: active)
        #expect(mapped == DesktopKey(code: 12, flags: flags))
        #expect(throws: DesktopInputFailure.self) {
            try MacInputDevice.verifiedShortcut("spotlight", prefs: ["64": record], active: [])
        }
        #expect(throws: DesktopInputFailure.self) {
            try MacInputDevice.verifiedShortcut("spotlight", prefs: ["65": record], active: active)
        }
        let f = Fixture()
        let input = try f.session()
        try await input.execute(command(.hotkey, "spotlight"))
        #expect(f.flags.first == flags)
        let off = Fixture()
        let disabled = try off.session(symbolic: false)
        await reject(disabled, command(.hotkey, "spotlight"))
        #expect(off.shortcuts == 0 && off.events.isEmpty)
    }
}
#endif
