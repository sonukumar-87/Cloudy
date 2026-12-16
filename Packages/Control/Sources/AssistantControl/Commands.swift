import Foundation
import CoreGraphics

/// Geometry uses the same top-left origin as a captured JPEG and global Quartz events.
/// The scale is computed from the actual encoded pixels, independently for each axis.
public struct PictureSpace: Equatable, Sendable {
    public let displayID: UInt32
    public let bounds: CGRect
    public let size: CGSize
    public init(displayID:UInt32, bounds:CGRect, size:CGSize) {
        self.displayID = displayID; self.bounds = bounds; self.size = size
    }
    public func picture(_ global:CGPoint) -> CGPoint {
        CGPoint(x:(global.x-bounds.minX)*size.width/bounds.width,y:(global.y-bounds.minY)*size.height/bounds.height)
    }
    public func global(_ pixel:CGPoint) -> CGPoint {
        CGPoint(x:bounds.minX+pixel.x*bounds.width/size.width,y:bounds.minY+pixel.y*bounds.height/size.height)
    }
    public func contains(_ pixel:CGPoint) -> Bool { CGRect(origin:.zero,size:size).contains(pixel) }
}

public struct DesktopCommand: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case move, click, drag, scroll, press, hold, hotkey, text, sleep, wait, stop, hangup, release, inspect
        case box, fill, rect, line, platter, circle, arc, polyline, label, canvas, ink, angle
        case confirm, cancelConfirmation, canvasList, clearAnnotations, activate, dismiss, finish
        case task, files, history
    }
    public let kind: Kind
    public let line: Int
    /// For move/drag/confirm, the resolved destination is points[0] in picture pixels.
    /// The parser projects relative moves from the incoming pointer and all prior moves.
    public var points: [CGPoint] = []
    /// move/drag: optional speed. scroll: dy,dx. sleep/confirm: ms. wait: seconds.
    /// angle: degrees. circle/arc: radius[,start,end]. ink: optional speed.
    public var numbers: [Double] = []
    /// Button/key/hotkey, ink tool, task subcommand or canvas operation.
    public var name = ""
    /// Literal text or final answer, never used as instructions.
    public var text = ""
    /// Lowercase style keys, plus "id", "color", "gesture", "emphasized", etc.
    public var options: [String:String] = [:]
    public init(_ kind:Kind, line:Int) { self.kind = kind; self.line = line }
    public var drawing:Bool {
        switch kind {
        case .box,.fill,.rect,.line,.platter,.circle,.arc,.polyline,.label,.canvas,.ink,.canvasList,.clearAnnotations: true
        default: false
        }
    }
}
