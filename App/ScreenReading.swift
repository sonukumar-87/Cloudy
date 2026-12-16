import AppKit
import AssistantScreenText
import AssistantCore

enum ScreenReading: Equatable {
    case check
    case locate(String)
    case preview
    case stop

    static func parse(_ request:String) -> Self? {
        let query = request.trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
        guard query.count < 400, !query.contains(where:\.isNewline) else { return nil }
        let text = query.replacingOccurrences(of:#"(?i)^(?:(?:hey|cloudy|please|can you|could you|would you)[, ]+)+"#,with:"",options:.regularExpression)
        if text.range(of:#"(?i)^(?:stop sharing(?: (?:my |the )?screen)?|stop screen sharing|stop looking at (?:my |the )?screen)$"#,options:.regularExpression) != nil { return .stop }
        if text.range(of:#"(?i)^(?:(?:are you able to |do you |are you |can you )?(?:see|seeing|view|access) (?:what['’]s on )?(?:my |the )?(?:screen|display|desktop)(?: right now| now| yet)?)$"#,options:.regularExpression) != nil {
            return .check
        }
        if let match = text.firstMatch(of:/^(?i)(?:find|locate|point to|show me|where is|where['’]s|highlight) (?:the )?(.{1,80}?) (?:on|in) (?:my |the |this )?(?:screen|display|desktop|window)$/) {
            let label = String(match.1).trimmingCharacters(in:CharacterSet(charactersIn:" \"“”"))
            if !label.isEmpty { return .locate(label) }
        }
        if text.range(of:#"(?i)\b(?:(?:my|the|this) (?:screen|display|window|desktop)|on screen|on-screen|what (?:do|can) you see|what am i looking at|what['’]s visible|what is visible|what (?:is|['’]s) this|what about this|look at this|read this|what does this (?:say|mean)|what should i click|where (?:do|should) i click|which (?:one|button) (?:do|should) i (?:select|click|choose))\b"#,options:.regularExpression) != nil {
            return .preview
        }
        return nil
    }

    enum Output {
        case text(String)
        case highlight(InkScene)
    }
    func result(from scan:VisibleText) -> Output {
        switch self {
        case .check:
            guard !scan.lines.isEmpty else {
                return .text("I captured this screen, but couldn’t read any clear text.")
            }
            return .text("I can see this display. I read \(scan.lines.count) \(scan.lines.count == 1 ? "line" : "lines") locally. Say “Look at my screen” to share a view with the AI.")
        case let .locate(label):
            let matches = scan.matches(label)
            guard !matches.isEmpty else { return .text("I couldn’t find that exact label on this display.") }
            let marks = matches.prefix(12).map { line -> InkMark in
                let r = line.rect
                let rect = CGRect(x:r.minX*1000,y:r.minY*1000,width:r.width*1000,height:r.height*1000)
                return .ellipse(rect.insetBy(dx:-6,dy:-8),"#FFCE52",3)
            }
            return .highlight(InkScene(marks:marks,summary:matches.count == 1 ? "Found it on screen" : "Several matches on screen"))
        default: return .text("Review this display before sharing.")
        }
    }
}

struct ScreenShare:Equatable {
    let display:CGDirectDisplayID
    let until:ContinuousClock.Instant
    func active(_ current:CGDirectDisplayID?, now:ContinuousClock.Instant = .now) -> Bool {
        current == display && now < until
    }
}
