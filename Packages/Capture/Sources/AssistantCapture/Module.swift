import AppKit
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

@MainActor
public enum ScreenAttachment {
    private enum Failure: LocalizedError {
        case access, display, exclusion, capture, encoding

        var errorDescription: String? {
            switch self {
            case .access: String(localized: "Screen recording access is required.")
            case .display: String(localized: "The display under the pointer is unavailable.")
            case .exclusion: String(localized: "Couldn’t exclude this app from the screenshot.")
            case .capture: String(localized: "Couldn’t capture the screen.")
            case .encoding: String(localized: "Couldn’t create a compact JPEG preview.")
            }
        }
    }

    public struct Frame:Sendable {
        public let jpeg:Data
        public let size:CGSize
        public let id:CGDirectDisplayID
        public let bounds:CGRect
        public let time:Double
    }
    public static func jpeg(on selected:NSScreen? = nil) async throws -> Data {
        try await frame(on:selected).jpeg
    }
    public static func frame(on selected:NSScreen? = nil, longest:Int = 1536, quality:Double = 0.82,
                             cursor:Bool = false) async throws -> Frame {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw Failure.access }
        let pointer = NSEvent.mouseLocation
        guard let screen = selected ?? NSScreen.screens.first(where: { $0.frame.contains(pointer) }),
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { throw Failure.display }
        let displayID = number.uint32Value
        let bounds = CGDisplayBounds(displayID)
        guard !bounds.isEmpty else { throw Failure.display }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            try Task.checkCancellation()
            throw Failure.capture
        }
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == displayID }),
              display.width > 0, display.height > 0 else { throw Failure.display }
        let pid = ProcessInfo.processInfo.processIdentifier
        let bundle=Bundle.main.bundleIdentifier
        func isOurs(_ app:SCRunningApplication)->Bool {
            app.processID==pid || (bundle != nil && app.bundleIdentifier==bundle)
        }
        let filter:SCContentFilter
        let excluded=content.applications.filter {isOurs($0)}
        if excluded.contains(where:{$0.processID==pid}) {
            filter=SCContentFilter(display:display,excludingApplications:excluded,exceptingWindows:[])
        } else {
            // A hidden composer (or the headless fixture) can have no entry
            // among on-screen applications. Include only enumerated peers.
            // A Cloudy panel appearing during the capture stays excluded.
            let others=content.applications.filter {!isOurs($0)}
            guard !others.isEmpty else {throw Failure.exclusion}
            filter=SCContentFilter(display:display,including:others,exceptingWindows:[])
        }
        let config = SCStreamConfiguration()
        let limit = min(4096,max(320,longest))
        let scale = min(1.0, Double(limit) / Double(max(display.width, display.height)))
        config.width = max(1, Int(Double(display.width) * scale))
        config.height = max(1, Int(Double(display.height) * scale))
        config.showsCursor = cursor

        guard CGPreflightScreenCaptureAccess() else { throw Failure.access }
        let image: CGImage
        let timestamp = ProcessInfo.processInfo.systemUptime
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            try Task.checkCancellation()
            throw Failure.capture
        }
        let jpeg = try await encodeJPEG(image, limit: limit, quality: quality)
        try Task.checkCancellation()
        guard CGDisplayIsActive(displayID) != 0, CGDisplayBounds(displayID) == bounds,
              CGPreflightScreenCaptureAccess() else { throw Failure.display }
        return Frame(jpeg:jpeg,size:CGSize(width:image.width,height:image.height),
                     id:displayID,bounds:bounds,time:timestamp)
    }

    // Keep the ImageIO destination and its mutable storage on the worker.
    // ImageIO is synchronous, so observe cancellation at its boundaries.
    @concurrent nonisolated static func encodeJPEG(_ image: CGImage, limit: Int, quality: Double) async throws -> Data {
        try Task.checkCancellation()
        guard image.width > 0, image.height > 0, max(image.width, image.height) <= limit
        else { throw Failure.encoding }

        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.encoding }
        let options = [kCGImageDestinationLossyCompressionQuality: min(1,max(0,quality))] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        try Task.checkCancellation()
        let finalized = CGImageDestinationFinalize(destination)
        try Task.checkCancellation()
        guard finalized, bytes.length > 0, bytes.length <= 4 * 1024 * 1024 else { throw Failure.encoding }
        return bytes as Data
    }
}
