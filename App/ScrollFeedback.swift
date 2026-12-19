import ApplicationServices
import AssistantScreenText
import Foundation

/// Only read the vertical scrollbar reached from the target point. A different
/// window, a different scroll area or an absent value is never proof of motion.
struct ScrollFeedback: Sendable, Equatable {
    enum Direction: Sendable { case up, down }
    enum Outcome: Equatable, Sendable { case moved, unchanged, unavailable, changedTarget }
    let pid: pid_t
    let window: Int
    let bar: Int
    let position: Double

    init?(pid:pid_t, window:Int, bar:Int, position:Double) {
        guard pid > 0, window != 0, bar != 0, position.isFinite else { return nil }
        self.pid = pid
        self.window = window
        self.bar = bar
        self.position = position
    }

    func outcome(after next:Self, direction:Direction) -> Outcome {
        guard next.pid == pid, next.window == window, next.bar == bar else {return .changedTarget}
        let delta = next.position - position
        guard abs(delta) > 0.0000001 else { return .unchanged }
        return (direction == .down ? delta > 0 : delta < 0) ? .moved : .changedTarget
    }

    @MainActor static func verify(_ first:Self?, direction:Direction,
                                  delays:[Duration] = [.zero, .milliseconds(25), .milliseconds(65)],
                                  check:() throws -> Void,
                                  read:() async throws -> Self?) async throws -> Outcome {
        try Task.checkCancellation()
        try check()
        guard let first else { return .unavailable }
        var last:Outcome = .unavailable
        for delay in delays {
            if delay > .zero { try await Task.sleep(for:delay) }
            try Task.checkCancellation()
            try check()
            let current = try await read()
            try Task.checkCancellation()
            try check()
            guard let current else { last = .unavailable; continue }
            last = first.outcome(after:current, direction:direction)
            if last != .unchanged { return last }
        }
        return last
    }

    @MainActor static func result(_ outcome:Outcome, lease:FocusLease?) -> MacActions.Result {
        switch outcome {
        case .moved: .init("Scrolled", deliveredTo:lease)
        case .unchanged: .init("The page didn’t move.", problem:true)
        case .changedTarget: .init("The scroll target changed.", problem:true)
        case .unavailable: .init("Scroll sent. I couldn’t verify movement.", problem:true)
        }
    }

    // AX objects stay on this executor. Never read AXValue on a text control
    // or copy any page text. Stop at the nearest vertical scrollbar.
    @concurrent static func read(pid:pid_t, point:CGPoint, expected:FocusLease?,
                                 budget:Duration = .milliseconds(40)) async throws -> Self? {
        try Task.checkCancellation()
        guard pid > 0, point.x.isFinite, point.y.isFinite, AXIsProcessTrusted() else {return nil}
        let deadline = ContinuousClock.now.advanced(by:budget)
        func ready(_ element:AXUIElement) -> Bool {
            !Task.isCancelled && ContinuousClock.now < deadline &&
                AXUIElementSetMessagingTimeout(element,0.018) == .success
        }
        func values(_ element:AXUIElement,_ keys:[String]) -> [Any]? {
            var raw:CFArray?
            guard ready(element),
                  AXUIElementCopyMultipleAttributeValues(element,keys as CFArray,[],&raw) == .success,
                  let fields = raw as? [Any], fields.count == keys.count else {return nil}
            return fields
        }
        func element(_ item:Any) -> AXUIElement? {
            guard CFGetTypeID(item as CFTypeRef) == AXUIElementGetTypeID() else {return nil}
            return (item as! AXUIElement)
        }
        let system = AXUIElementCreateSystemWide()
        var hit:AXUIElement?
        guard ready(system),
              AXUIElementCopyElementAtPosition(system,Float(point.x),Float(point.y),&hit) == .success,
              let hit else {return nil}
        var owner:pid_t = 0
        guard AXUIElementGetPid(hit,&owner) == .success else {return nil}
        guard pid == owner else {throw AgentFailure.stale}
        guard let raw = values(hit,[kAXWindowAttribute])?.first, let window = element(raw) else {return nil}
        let identity = Int(bitPattern:CFHash(window))
        if let expected, pid != expected.pid || identity != expected.window {throw AgentFailure.stale}
        var node = hit
        var seen = Set<CFHashCode>()
        for _ in 0..<18 {
            guard seen.insert(CFHash(node)).inserted,
                  let attributes = values(node,[kAXRoleAttribute,kAXVerticalScrollBarAttribute,kAXParentAttribute])
            else {return nil}
            let isBar = attributes[0] as? String == kAXScrollBarRole
            if let bar = isBar ? node : element(attributes[1]) {
                guard let role = values(bar,[kAXRoleAttribute,kAXOrientationAttribute]),
                      role[0] as? String == kAXScrollBarRole,
                      (role[1] as? String).map({$0 == kAXVerticalOrientationValue}) ?? !isBar,
                      let number = values(bar,[kAXValueAttribute])?.first as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID() else {return nil}
                return Self(pid:pid,window:identity,bar:Int(bitPattern:CFHash(bar)),position:number.doubleValue)
            }
            if CFEqual(node,window) {return nil}
            guard let parent = element(attributes[2]) else {return nil}
            node = parent
        }
        return nil
    }
}

extension InstantCommand {
    var scrollDirection:ScrollFeedback.Direction? {
        switch self {
        case .up: .up
        case .down: .down
        case .shortcut(.pageScroll(let page),_): page.direction == .up ? .up : .down
        default: nil
        }
    }
}
