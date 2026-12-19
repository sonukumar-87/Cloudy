#if SWIFT_PACKAGE
import ApplicationServices
import Foundation
import Testing
@testable import DesktopAssistant

/// No AX elements, windows, wall-clock sleeps or input. Exercise the same
/// budget used by prepare/publish and the rescan/final-recipient sequence.
struct WindowReadBudgetTests {
    typealias Budget = WindowWorkspaceAX.ReadBudget
    typealias Failure = WindowWorkspace.Failure

    @Test func earlierScanCannotConsumeALaterReadsTimeout() throws {
        for (first, late) in [(Budget.Phase.prepare, Budget.Phase.publish), (.rescan, .recipient)] {
            var budget = Budget()
            budget.phase = late
            #expect(throws: Failure.stale) { try budget.accepted(.cannotComplete) }
            budget.phase = first
            #expect(budget.seconds == 0.25)
            _ = try budget.accepted(.success)
            budget.completedScan()
            budget.phase = late
            #expect(budget.seconds == 0.8)
            _ = try budget.accepted(.success)
            budget.completedScan()
            #expect(budget.seconds == 0.25)
        }
    }

    @MainActor @Test func slowPublicationRecoversOnlyWithACompleteNewPair() async throws {
        var time = ContinuousClock.now
        var budget = Budget()
        var timeouts = [Float]()
        var attempts = 0
        let value = try await WindowWorkspace.stableRead(now: { time }, wait: { delay in
            time = time.advanced(by: delay)
        }) { () -> Int in
            attempts += 1
            budget.phase = .prepare
            timeouts.append(budget.seconds)
            time = time.advanced(by: .milliseconds(12))
            budget.completedScan()
            budget.phase = .publish
            timeouts.append(budget.seconds)
            let slow = budget.seconds < 0.32
            time = time.advanced(by: .milliseconds(slow ? 250 : 320))
            _ = try budget.accepted(slow ? .cannotComplete : .success)
            budget.completedScan()
            return attempts
        }
        #expect(value == 2)
        #expect(timeouts == [0.25, 0.25, 0.25, 0.8])
        #expect(budget.seconds == 0.25)
    }

    @MainActor @Test func aForegroundChangeDuringRecoveryIsTerminal() async {
        var time = ContinuousClock.now
        var attempts = 0
        var budget = Budget()
        do {
            try await WindowWorkspace.stableRead(now: { time }, wait: { delay in
                time = time.advanced(by: delay)
            }) { () -> Void in
                attempts += 1
                if attempts == 1 { _ = try budget.accepted(.cannotComplete) }
                throw Failure.foreground
            }
            Issue.record("A foreground change must stop the read.")
        } catch {
            #expect(error as? Failure == .foreground)
            #expect(attempts == 2)
        }
    }

    @MainActor @Test func existingRetryStartCutoffRemainsStrict() async {
        for elapsed in [607, 608] {
            var time = ContinuousClock.now
            var calls = 0
            do {
                try await WindowWorkspace.stableRead(now: { time }, wait: { delay in
                    time = time.advanced(by: delay)
                }) { () -> Void in
                    calls += 1
                    if calls == 1 {
                        time = time.advanced(by: .milliseconds(elapsed))
                        throw Failure.stale
                    }
                }
                #expect(elapsed == 607 && calls == 2)
            } catch {
                #expect(error as? Failure == .stale)
                #expect(elapsed == 608 && calls == 1)
            }
        }
    }

    @Test func invalidHandlesAndPermissionErrorsNeverExtendTheBudget() {
        var budget = Budget()
        budget.phase = .recipient
        #expect(throws: Failure.stale) { try budget.accepted(.invalidUIElement) }
        #expect(throws: Failure.permissions) { try budget.accepted(.apiDisabled) }
        #expect(budget.seconds == 0.25)
    }

    @MainActor @Test func coldAXCanRecoverOnceAfterTheTransitionWindow() async throws {
        var time=ContinuousClock.now
        var tries=0
        var budget=Budget()
        let result=try await WindowWorkspace.stableRead(now:{time},wait:{_ in
            Issue.record("Slow reads should not add a sleep")
        },axTimeout:{budget.timedOut}) { () -> Int in
            tries+=1
            budget.phase = .prepare
            budget.completedScan()
            budget.phase = .publish
            if tries == 1 {
                time=time.advanced(by:.milliseconds(1990))
                _=try budget.accepted(.cannotComplete)
            }
            #expect(budget.seconds == 0.8)
            budget.completedScan()
            return 3
        }
        #expect(tries == 2 && result == 3 && !budget.timedOut)
    }

    @MainActor @Test func lastScanMayRecoverButCannotLoopOrExtendUnrelatedReads() async throws {
        for reason in ["last","persistent","moved","expired","capture","switch"] {
            var time=ContinuousClock.now
            var tries=0
            do {
                try await WindowWorkspace.stableRead(now:{time},wait:{time=time.advanced(by:$0)},
                    axTimeout:{reason != "moved"}) { () -> Void in
                    tries+=1
                    if reason == "last",tries < 3 {throw WindowWorkspace.Failure.stale}
                    time=time.advanced(by:.milliseconds(reason == "expired" ? 3250:1700))
                    if reason == "capture" {throw WindowWorkspace.Failure.capture}
                    if reason == "switch" {throw WindowWorkspace.Failure.foreground}
                    throw WindowWorkspace.Failure.stale
                }
                Issue.record("Expected the exhausted read to fail")
            } catch let failure as WindowWorkspace.Failure {
                #expect(tries == (reason == "last" ? 4 : reason == "persistent" ? 2 : 1))
                #expect(failure == (reason == "switch" ? .foreground : reason == "capture" ? .capture : .stale))
            }
        }
    }
}
#endif
