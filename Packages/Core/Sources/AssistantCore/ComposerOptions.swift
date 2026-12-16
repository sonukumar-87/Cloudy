import Foundation

/// The launcher is a borderless panel. Reserve the entire menu's bounds in
/// that panel before laying out any of the menu's hit targets.
public enum ComposerOption: String, CaseIterable, Sendable, Identifiable {
    case standard = "Standard", fast = "Fast", ultra = "Ultrafast"
    case screen = "Screen access…", agents = "Agents & windows…", settings = "Settings"
    public var id: String { rawValue }
    public var speed: Bool { self == .standard || self == .fast || self == .ultra }
    public var symbol: String {
        switch self {
        case .standard: "circle.lefthalf.filled"
        case .fast: "bolt.fill"
        case .ultra: "bolt.circle.fill"
        case .settings: "gearshape"
        case .agents: "rectangle.stack"
        case .screen: "photo"
        }
    }
    @MainActor public func enabled(_ store: SettingsStore) -> Bool {
        !speed || store.allowed(rawValue, for:"speed")
    }

    @MainActor public static func next(after current: Self?, direction: Int, in store: SettingsStore) -> Self {
        let valid = allCases
        guard let current, let index = valid.firstIndex(of: current) else {
            return direction < 0 ? .settings : .standard
        }
        return valid[(index + valid.count + (direction < 0 ? -1 : 1)) % valid.count]
    }
    public static let width: CGFloat = 268
    public static let rowHeight: CGFloat = 33
    public static let headerHeight: CGFloat = 32
    public static let dividerHeight: CGFloat = 13
    public static var height: CGFloat { CGFloat(allCases.count) * rowHeight + headerHeight + dividerHeight + 20 }
}

public enum ModelSpeed {
    public static func effort(_ model:String) -> String? {
        switch model {
        case "gpt-6.1-terra": return "none"
        case "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.3-astra": return "low"
        default: return nil
        }
    }
    public static func supported(_ tier:String, available:[String]) -> [String] {
        let models = ModelDefaults.current
        let pool = tier == "Ultrafast" ? models.ultraModels :
            (tier == "Fast" ? [models.agent] + models.fastModels : [])
        return pool.filter { available.contains($0) }
    }
}
