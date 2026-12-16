import Foundation
import CoreGraphics

public struct SkyLayout: Sendable {
    public let scale: CGFloat
    public let mascot: CGFloat
    public let sidebarSize: CGFloat
    public let padding: CGFloat
    public let columns: Int
    public let sideInset: CGFloat

    public init(size:CGSize) {
        let width = max(600,size.width)
        let height = max(440,size.height)
        let room = min(width / 728,height / 662)
        scale = min(1.36,max(0.94,0.54 + 0.46 * room))
        mascot = min(1.95,max(1.09,0.56 + 0.72 * room))
        sidebarSize = min(57,max(32, min(44 * scale, (height - 106) / 10.6)))
        padding = min(58,max(14,width * 0.024))
        columns = width >= 1390 ? 2 : 1
        sideInset = padding + max(0,width - 1800) * 0.37
    }

    public static func night(at date:Date, calendar:Calendar = .autoupdatingCurrent) -> Bool {
        !(6..<18).contains(calendar.component(.hour,from:date))
    }
}
