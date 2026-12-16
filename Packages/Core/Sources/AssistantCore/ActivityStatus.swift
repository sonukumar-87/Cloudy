import Foundation

/// Local 50 ms meter ticks. Ignore the start chime and brief transients.
/// The gate runs only during a hands-free turn the user started.
public struct SpeechPause: Sendable {
    private var warmup: Int
    private var voiced = 0
    private var pause = 0
    private var finished = false
    private let requiredPause:Int
    private var floor = 0.006
    public var heardSpeech:Bool { voiced >= 4 }
    public init(pauseTicks:Int = 18,warmup:Int = 6) {
        self.warmup = max(0,warmup)
        requiredPause = min(40,max(10,pauseTicks))
    }
    public mutating func advance(level: Double) -> Bool {
        guard !finished, level.isFinite else { return false }
        if warmup > 0 {
            if level < 0.12 { floor = min(0.065,max(0.004,level)) }
            warmup -= 1
            return false
        }
        let start = max(0.025, floor * 2.25)
        if level >= start {
            voiced += 1
            pause = 0
        } else if heardSpeech {
            if level < max(0.018,floor * 1.6) { pause += 1 } else { pause = 0 }
        } else {
            voiced = max(0,voiced-1)
            floor = min(0.12,max(0.004,0.9*floor+0.1*level))
        }
        if pause >= requiredPause { finished = true; return true }
        return false
    }
}

public enum ReplyFormatting {
    public static func render(_ answer:String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax:.inlineOnlyPreservingWhitespace)
        guard var value = try? AttributedString(markdown:answer,options:options) else { return AttributedString(answer) }
        for run in value.runs {
            if let url = run.link, LocalRequest.safeLink(url.absoluteString) != url { value[run.range].link = nil }
        }
        return value
    }
}

/// Locally derived progress copy. No user text is echoed into the floating
/// status label or saved as a task title.
public enum ActivityStatus {
    public static func reply(for input:String) -> String {
        let words = input.prefix(120).lowercased().split { !$0.isLetter }
        if words.contains(where:{ ["summarize","summarise","summary"].contains($0) }) { return "Summarizing" }
        if words.contains("translate") { return "Translating" }
        if words.contains(where:{ ["draft","write","rewrite"].contains($0) }) { return "Drafting text" }
        return "Writing a reply"
    }

    public static func connection(_ failure:Error) -> String? {
        if let error = failure as? URLError {
            switch error.code {
            case .notConnectedToInternet: return "You’re offline"
            case .networkConnectionLost: return "Connection lost"
            case .timedOut: return "Request timed out"
            case .cannotConnectToHost,.cannotFindHost,.dnsLookupFailed: return "Can’t reach OpenAI"
            case .cancelled: return nil
            default: return "Connection issue"
            }
        }
        if let problem = failure as? ComposerFailure, case .network = problem { return "Service unavailable" }
        return nil
    }
}
