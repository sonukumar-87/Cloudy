import Foundation
import CoreGraphics

/// Both original sprite atlases use the same row-major arrangement.
public enum CompanionReaction: Int, CaseIterable, Sendable {
    case smile, bright, wink, delight, surprise, sleepy, love, thinking, laugh, shy, kiss, stars
    public static func at(_ step:Int) -> Self {
        Self.allCases[max(0,step) % Self.allCases.count]
    }
    public var title: String {
        switch self {
        case .smile: "Smile"
        case .bright: "Bright eyes"
        case .wink: "Wink"
        case .delight: "Delighted"
        case .surprise: "Surprised"
        case .sleepy: "Sleepy"
        case .love: "Heart eyes"
        case .thinking: "Thinking"
        case .laugh: "Laughing"
        case .shy: "Shy"
        case .kiss: "Blowing a kiss"
        case .stars: "Star eyes"
        }
    }
    public var tilt: Double { [-3,2,-8,6,0,4,-5,9,-7,4,-8,5][rawValue] }
    public var lift: Double { [-3,-4,-4,-7,-6,2,-5,-1,-6,2,-3,-7][rawValue] }
    public func rect(width:Int,height:Int) -> CGRect? {
        guard width >= 4, height >= 3, width % 4 == 0, height % 3 == 0,
              width/4 == height/3 else { return nil }
        let d = CGFloat(width / 4)
        let x = CGFloat(rawValue % 4) * d
        let y = CGFloat(rawValue / 4) * d
        return CGRect(x:x,y:y,width:d,height:d)
    }
}
