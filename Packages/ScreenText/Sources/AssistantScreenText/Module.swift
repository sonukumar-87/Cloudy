import Foundation
import Vision

/// A transient view of the display. Text and pixels are never persisted.
public struct VisibleText: Sendable {
    public struct Line: Sendable, Equatable {
        public let text: String
        /// Top-left origin, normalized display coordinates.
        public let rect: CGRect
        public init(text:String, rect:CGRect) {
            self.text = text
            self.rect = rect
        }
    }
    public let lines:[Line]
    public init(_ lines:[Line]) { self.lines = lines }

    public func matches(_ query:String) -> [Line] {
        func key(_ s:String) -> String {
            s.precomposedStringWithCanonicalMapping.lowercased()
              .split(whereSeparator:\.isWhitespace).joined(separator:" ")
        }
        let expected = key(query)
        return expected.isEmpty ? [] : lines.filter { key($0.text) == expected }
    }

    public static func scan(_ data:Data) async throws -> VisibleText {
        try Task.checkCancellation()
        let worker = Task.detached(priority:.userInitiated) { () throws -> VisibleText in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            request.minimumTextHeight = 0.009
            let handler = VNImageRequestHandler(data:data,options:[:])
            try Task.checkCancellation()
            try handler.perform([request])
            try Task.checkCancellation()
            let observations = request.results ?? []
            let lines = observations.compactMap { observation -> Line? in
                guard let candidate = observation.topCandidates(1).first, candidate.confidence >= 0.65 else { return nil }
                let box = observation.boundingBox
                guard box.width > 0, box.height > 0 else { return nil }
                return Line(text:candidate.string,rect:CGRect(x:box.minX,y:1-box.maxY,width:box.width,height:box.height))
            }
            return VisibleText(lines)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel:{ worker.cancel() }
    }
}
