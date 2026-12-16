#if SWIFT_PACKAGE
import AppKit
import ApplicationServices
import AssistantControl
import AssistantScreenText
import Testing
@testable import DesktopAssistant

struct WindowPlacementTests {
    private let area = CGRect(x: -1440, y: 25, width: 1440, height: 850)
    private let start = CGRect(x: -1390, y: 25, width: 1000, height: 650)

    @Test func vocabularyAndTargets() throws {
        let expected: [(String, CGRect)] = [
            ("left", CGRect(x: -1440, y: 25, width: 720, height: 850)),
            ("right", CGRect(x: -720, y: 25, width: 720, height: 850)),
            ("top", CGRect(x: -1440, y: 25, width: 1440, height: 425)),
            ("bottom", CGRect(x: -1440, y: 450, width: 1440, height: 425)),
            ("top-left", CGRect(x: -1440, y: 25, width: 720, height: 425)),
            ("top-right", CGRect(x: -720, y: 25, width: 720, height: 425)),
            ("bottom-left", CGRect(x: -1440, y: 450, width: 720, height: 425)),
            ("bottom-right", CGRect(x: -720, y: 450, width: 720, height: 425)),
            ("fill", area),
            ("center", CGRect(x: -1220, y: 125, width: 1000, height: 650))
        ]
        #expect(WindowPlacement.allCases.map(\.rawValue) == expected.map { $0.0 })
        for (name, box) in expected {
            let placement = try #require(WindowPlacement(rawValue: name))
            #expect(WindowPlacement.target(placement, in: area, current: start) == box)
            #expect(WindowPlacement.target(placement, in: area, current: box) == box)
        }
    }

    @Test func menuAndDockInsetsUseEachDisplaysOwnOrigin() {
        let left = CGRect(x: -1440, y: -100, width: 1440, height: 900)
        let screen = CGRect(x: -1440, y: 180, width: 1440, height: 900)
        let visible = CGRect(x: -1377, y: 188, width: 1377, height: 862)
        #expect(WindowPlacement.visibleArea(display: left, screen: screen, visible: visible)
                == CGRect(x: -1377, y: -70, width: 1377, height: 862))
        let above = CGRect(x: 210, y: -1080, width: 1920, height: 1080)
        let upper = CGRect(x: 210, y: 900, width: 1920, height: 1080)
        let usable = CGRect(x: 210, y: 971, width: 1860, height: 984)
        #expect(WindowPlacement.visibleArea(display: above, screen: upper, visible: usable)
                == CGRect(x: 210, y: -1055, width: 1860, height: 984))
    }

    @Test func oddSizesTileAndCenterClampsOversizedWindow() throws {
        let work = CGRect(x: -1499, y: -827, width: 1499, height: 827)
        func target(_ placement: WindowPlacement) throws -> CGRect {
            try #require(WindowPlacement.target(placement, in: work, current: start))
        }
        let tl = try target(.topLeft), tr = try target(.topRight)
        let bl = try target(.bottomLeft), br = try target(.bottomRight)
        #expect(tl.maxX == tr.minX && tl.maxY == bl.minY)
        #expect(br.maxX == work.maxX && br.maxY == work.maxY)
        #expect(tl.union(tr) == (try target(.top)))
        #expect(bl.union(br) == (try target(.bottom)))
        #expect(tl.union(bl) == (try target(.left)))
        #expect(tr.union(br) == (try target(.right)))
        let big = CGRect(x: 10, y: 10, width: 2000, height: 301)
        #expect(WindowPlacement.target(.center, in: work, current: big)
                == CGRect(x: -1499, y: -564, width: 1499, height: 301))
    }

    @Test func validationRejectsInvalidGeometryAndChecksAllFourEdges() {
        for invalid in [CGRect.zero, .null, .infinite, CGRect(x: 0, y: 0, width: -4, height: 100),
                        CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10)] {
            #expect(WindowPlacement.target(.fill, in: invalid, current: start) == nil)
            #expect(WindowPlacement.target(.center, in: area, current: invalid) == nil)
            #expect(WindowPlacement.visibleArea(display: area, screen: area, visible: invalid) == nil)
            #expect(!WindowPlacement.matches(invalid, target: invalid))
        }
        #expect(WindowPlacement.visibleArea(display: area, screen: area, visible: area.offsetBy(dx: 1, dy: 0)) == nil)
        #expect(WindowPlacement.matches(area.offsetBy(dx: 1, dy: -1), target: area))
        #expect(!WindowPlacement.matches(area.offsetBy(dx: 2, dy: 0), target: area))
        #expect(!WindowPlacement.matches(area.insetBy(dx: 0, dy: 5), target: area))
        var wider = area.offsetBy(dx: 1, dy: 0)
        wider.size.width += 1
        #expect(!WindowPlacement.matches(wider, target: area))
    }

    @Test func leaseAllowsOnlyExpectedGeometryToChange() {
        let original = FocusLease(pid: 22, window: 17, bounds: start, focus: 4)
        let resized = FocusLease(pid: 22, window: 17, bounds: area, focus: 4)
        #expect(WindowPlacement.verifiedBounds(resized, for: original, expected: start) == nil)
        #expect(WindowPlacement.verifiedBounds(resized, for: original) == area)
        #expect(WindowPlacement.verifiedBounds(resized, for: original, expected: area) == area)
        for changed in [
            FocusLease(pid: 23, window: 17, bounds: area, focus: 4),
            FocusLease(pid: 22, window: 18, bounds: area, focus: 4),
            FocusLease(pid: 22, window: 17, bounds: area, focus: 9),
            FocusLease(pid: 22, window: 17, bounds: nil, focus: 4)
        ] {
            #expect(WindowPlacement.verifiedBounds(changed, for: original) == nil)
        }
    }

    @MainActor @Test func everyPlacementConvergesWithoutReplayingWrites() async throws {
        for placement in WindowPlacement.allCases {
            var box = CGRect(x: -1090, y: 225, width: 1000, height: 610)
            var changes: [WindowPlacement.Change] = []
            let requested = try #require(WindowPlacement.target(placement, in: area, current: box))
            let result = try await placement.place(in: area, current: box, write: { change, previous in
                #expect(previous == box)
                #expect(!change.observed(in: box))
                #expect(!changes.contains(change))
                changes.append(change)
                switch change {
                case .resize(let size): box.size = size
                case .move(let point): box.origin = point
                }
                #expect(area.contains(box))
                return .success
            }, read: { box })
            #expect(box == requested)
            #expect(changes.count <= 3)
            #expect(result.contains("verified"))
            let repeated = try await placement.place(in: area, current: box, write: { _, _ in
                Issue.record("An already placed window should not change")
                return .failure
            }, read: { box })
            #expect(repeated == result)
        }
    }

    @MainActor @Test func minimumSizeStaysAnchoredAndCannotClaimSuccess() async throws {
        var box = start
        var changes: [WindowPlacement.Change] = []
        let result = try await WindowPlacement.bottomRight.place(in: area, current: box, write: { change, _ in
            changes.append(change)
            switch change {
            case .resize: box.size = CGSize(width: 820, height: 500)
            case .move(let origin): box.origin = origin
            }
            return .success
        }, read: { box }, wait: { _ in })
        #expect(changes == [.resize(CGSize(width: 720, height: 425)), .move(CGPoint(x: -820, y: 375))])
        #expect(box.maxX == area.maxX && box.maxY == area.maxY)
        #expect(result.contains("did not fit"))
        #expect(result.contains("Actual 820×500 at (-820,375)"))
        #expect(result.contains("Target 720×425 at (-720,450)"))
    }

    @MainActor @Test func onePointAlignmentDoesNotBlockDeferredGrowthOrRepeatTheMove() async throws {
        var box = CGRect(x: -620, y: 225, width: 500, height: 400)
        var changes: [WindowPlacement.Change] = []
        let result = try await WindowPlacement.fill.place(in: area, current: box, write: { change, _ in
            changes.append(change)
            switch change {
            case .resize(let size): box.size = size
            case .move(let point): box.origin = CGPoint(x: point.x, y: point.y + 1)
            }
            return .success
        }, read: { box }, wait: { _ in })
        #expect(changes == [.move(area.origin), .resize(area.size)])
        #expect(result.contains("verified. Actual 1440×850 at (-1440,26)"))
    }

    @MainActor @Test func delayedReadAfterTimeoutCanConfirmButNeverReplays() async throws {
        var box = start
        var changes: [WindowPlacement.Change] = []
        var waits = 0
        let result = try await WindowPlacement.right.place(in: area, current: box, write: { change, _ in
            changes.append(change)
            switch change {
            case .resize: return .cannotComplete
            case .move(let point): box.origin = point
            }
            return .success
        }, read: { box }, wait: { _ in
            waits += 1
            if waits == 3 { box.size = CGSize(width: 720, height: 850) }
        })
        #expect(changes == [.resize(CGSize(width: 720, height: 850)), .move(CGPoint(x: -720, y: 25))])
        #expect(waits == 3)
        #expect(result.contains("verified. Actual 720×850 at (-720,25)"))
    }

    @MainActor @Test func unsupportedAndUnconfirmedWritesStopAtObservedBounds() async throws {
        for status in [AXError.attributeUnsupported, .cannotComplete] {
            var writes = 0, reads = 0, waits = 0
            let result = try await WindowPlacement.left.place(in: area, current: start, write: { _, _ in
                writes += 1
                return status
            }, read: { reads += 1; return start }, wait: { _ in waits += 1 })
            #expect(writes == 1)
            #expect(reads == waits + 1)
            #expect(waits == (status == .cannotComplete ? 5 : 0))
            #expect(result.contains("did not fit. Actual 1000×650 at (-1390,25)"))
        }
    }

    @MainActor @Test func inputTakeoverDuringAWaitStopsBeforeNextReadOrWrite() async throws {
        var interrupted = false, writes = 0, reads = 0
        do {
            _ = try await WindowPlacement.left.place(in: area, current: start, write: { _, _ in
                writes += 1
                return .success
            }, read: { reads += 1; return start }, checkActivity: {
                if interrupted { throw AgentFailure.interrupted }
            }, wait: { _ in interrupted = true })
            Issue.record("Expected an interruption")
        } catch AgentFailure.interrupted {}
        #expect(writes == 1 && reads == 1)
    }

    @MainActor @Test func cancellationAfterResizePreventsPositioning() async throws {
        var writes = 0
        let operation = Task { @MainActor in
            try await WindowPlacement.right.place(in: area, current: start, write: { _, _ in
                writes += 1
                return .success
            }, read: {
                withUnsafeCurrentTask { $0?.cancel() }
                return CGRect(origin: start.origin, size: CGSize(width: 720, height: 850))
            })
        }
        do {
            _ = try await operation.value
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(writes == 1)
    }

    @MainActor @Test func staleObservationStopsBeforeAnySystemLookup() async throws {
        let lease = FocusLease(pid: 0, window: 0, bounds: nil, focus: 0)
        let frame = AgentFrame(space: PictureSpace(displayID: 0, bounds: area, size: area.size),
                               time: 0, image: Data(), ax: WindowText(lease: lease, nodes: [], partial: false),
                               app: "Fixture", pointer: .zero)
        var validations = 0
        do {
            _ = try await WindowPlacement.left.apply(to: frame, validate: {
                validations += 1
                throw AgentFailure.stale
            })
            Issue.record("Expected validation to fail")
        } catch AgentFailure.stale {}
        #expect(validations == 1)
    }
}
#endif
