import Foundation

public enum GuideStage: String, Codable, CaseIterable, Sendable {
    case pane, pickerAuthentication, picker, selection, authentication, unknown, recentlyRequested,
         scope, warning, scopedList, nestedSheet, scopeAuthentication, removeApp, removalAuthentication,
         checkAppList, restart, openFullDiskAccess, editHelper, addTarget, pickTarget, targetSelection,
         addTargetAuthentication, configureTarget, configureTargetAuthentication, confirmTarget

    public var authentication: Bool {
        switch self {
        case .pickerAuthentication, .authentication, .scopeAuthentication, .removalAuthentication,
                .addTargetAuthentication, .configureTargetAuthentication: true
        default: false
        }
    }

    public var instructions: String {
        switch self {
        case .pane: "Find Cloudy in the requested pane. Choose whether to allow access, then return here."
        case .pickerAuthentication, .authentication, .scopeAuthentication, .removalAuthentication,
                .addTargetAuthentication, .configureTargetAuthentication:
            "Complete the system prompt yourself. The guide will wait."
        case .picker: "Choose the copy of Cloudy that you just opened."
        case .selection: "Verify the name and location of the selected copy before continuing."
        case .unknown: "Check the privacy pane manually. No control could be identified reliably."
        case .recentlyRequested: "Look for the new request from Cloudy."
        case .scope: "Choose only the access required for your task."
        case .warning: "Review the macOS warning and decide whether to proceed."
        case .scopedList: "Use the switch beside Cloudy, then return to check the result."
        case .nestedSheet: "Finish or cancel the current sheet to return to the permission list."
        case .removeApp: "Review the existing entry. If it belongs to an older copy, replace it in System Settings."
        case .checkAppList: "Check whether the current app appears in the list. A different copy may have a different grant."
        case .restart: "If macOS asked for a restart, quit and reopen Cloudy. This step has been saved."
        case .openFullDiskAccess: "Use a specific folder for recordings. Full Disk Access is unnecessary."
        case .editHelper: "Check the background helper in the main window, then return to permissions."
        case .addTarget: "If a plus button is available, choose it and select this application. Some panes list only recent requests."
        case .pickTarget: "Select only the application or folder requested by the current operation."
        case .targetSelection: "Check that the selected folder is the intended destination."
        case .configureTarget: "Change the switch for this app only, then return to check access."
        case .confirmTarget: "Recheck access before starting work. You can change this permission in System Settings."
        }
    }
}

public enum SettingsFront: Sendable { case settings, authentication, other }
public enum GuideRecovery: Sendable { case chooser, existing }

public struct GuideDecision: Equatable, Sendable {
    public let stage: GuideStage
    public let arrow: Bool
    public let visible: Bool
    public static func decide(_ stage: GuideStage, front: SettingsFront, trusted: Bool,
                              paneMatches: Bool, targetMatches: Bool) -> Self {
        guard front == .settings && !stage.authentication else {
            return Self(stage: stage, arrow: false, visible: false)
        }
        guard trusted && paneMatches else {
            return Self(stage: .unknown, arrow: false, visible: false)
        }
        switch stage {
        case .nestedSheet, .warning, .picker, .scope, .pickTarget, .selection:
            return Self(stage: stage, arrow: false, visible: false)
        default:
            let track = [GuideStage.scopedList, .configureTarget, .recentlyRequested, .pane].contains(stage)
            return Self(stage: stage, arrow: track && targetMatches, visible: track && targetMatches)
        }
    }

    public static func recovery(_ branch: GuideRecovery) -> GuideStage {
        branch == .chooser ? .addTarget : .removeApp
    }
}

public struct GuidePlacement: Equatable, Sendable {
    public let frame: CGRect
    public let leadingArrow: Bool
    public let arrowY: CGFloat

    public static func position(near target: CGRect, in area: CGRect, height: CGFloat) -> Self? {
        let width: CGFloat = 300
        let gap: CGFloat = 8
        guard height >= 48, area.height >= height, !target.isEmpty, area.contains(target) else { return nil }
        let right = target.maxX + gap
        let left = target.minX - width - gap
        let leading = right + width <= area.maxX
        guard leading || left >= area.minX else { return nil }
        let y = min(max(area.minY, target.midY - height / 2), area.maxY - height)
        let pointer = target.midY - y
        guard pointer >= 14, pointer <= height - 14 else { return nil }
        return Self(frame: CGRect(x: leading ? right : left, y: y, width: width, height: height),
                    leadingArrow: leading, arrowY: height - pointer)
    }
}

/// One stop per distinct macOS pane. Opening a pane never authorizes it.
/// The microphone prompt always requires its own explicit action.
public struct AccessTour: Equatable, Sendable {
    public private(set) var pending: [Capability]
    public let total: Int
    public var current: Capability? { pending.first }
    public var index: Int { total - pending.count + 1 }

    // Accessibility and event posting share a pane, but either preflight can fail independently.
    private static func target(for capability: Capability, states: [Capability:AccessState]) -> Capability? {
        func needsSetup(_ c: Capability) -> Bool {
            states[c] != .authorized && states[c] != .restricted
        }
        if needsSetup(capability) { return capability }
        return Capability.allCases.first {
            $0.paneID == capability.paneID && states[$0] != nil && needsSetup($0)
        }
    }

    public init(start: Capability, states: [Capability:AccessState]) {
        var panes = Set<String>()
        let route = [start, .accessibility, .screen, .monitoring]
        pending = route.compactMap { Self.target(for: $0, states: states) }.filter {
            $0.showsAppForDragging && panes.insert($0.paneID).inserted
        }
        total = pending.count
    }

    @discardableResult public mutating func advance(states: [Capability:AccessState], skip: Bool = false) -> Bool {
        guard let current, skip || states[current] == .authorized else { return false }
        // Only an explicit skip dismisses the entire pane. A grant can leave its other check pending.
        if skip { pending.removeFirst() }
        pending = pending.compactMap { Self.target(for: $0, states: states) }
        return true
    }

    /// AppKit coordinates. Only cover the upper part of the left sidebar,
    /// leaving the permission controls and the title bar available.
    public static func position(window: CGRect?, area: CGRect) -> CGRect {
        let bounds = window ?? CGRect(x:area.midX-350,y:area.midY-315,width:700,height:630)
        let width:CGFloat = 202, height:CGFloat = 354
        let x = min(max(bounds.minX + 9,area.minX+5),area.maxX-width-5)
        let y = min(max(bounds.maxY-height-52,area.minY+5),area.maxY-height-5)
        return CGRect(x:round(x),y:round(y),width:width,height:height)
    }
}
