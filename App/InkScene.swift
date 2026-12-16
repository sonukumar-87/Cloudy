import Foundation

/// Top-left 0...1000 coordinates. The drawing vocabulary cannot post input.
enum InkMark: Sendable {
    case line([CGPoint],String,CGFloat), ellipse(CGRect,String,CGFloat)
    case label(CGPoint,String,String), fill([CGPoint],String)
}
struct InkScene: Sendable {
    let marks:[InkMark]
    let summary:String
    var isotropic = false
}

@MainActor enum InkIntent:Equatable {
    case clear, cube, face, sketch, screen, solid(Bool), words(String), reset, basic(String,String)
    var needsPicture:Bool { self == .screen || self == .solid(true) }
    static func parse(_ query:String)->Self? {
        let raw = query.trimmingCharacters(in:.whitespacesAndNewlines)
        let q = raw.lowercased().trimmingCharacters(in:.punctuationCharacters)
        func matches(_ p:String)->Bool { q.range(of:p,options:.regularExpression) != nil }
        if matches(#"^(?:please )?(?:erase|clear|remove|hide) (?:the |all |your |my )?(?:ink|drawings?|annotations?|overlay|marks|sketch)$"#) { return .clear }
        if matches(#"^reset (?:the )?(?:game|score)$"#) { return .reset }
        if FaceInk.matches(raw) { return .face }
        if let match = q.firstMatch(of:/^(?:(?:please|can you|could you) )?(?:draw|make|show|put|place) (?:me )?(?:a |an )?(?:(red|blue|green|yellow|orange|pink|white|purple) )?(dot|circle|square|triangle|star|line)(?: on (?:my |the )?(?:screen|desktop|display))?$/) {
            return .basic(String(match.2),String(match.1 ?? "yellow"))
        }
        if let captured = raw.firstMatch(of:/^(?i)(?:please )?(?:write|put|display) (.{1,350}?) (?:on|onto) (?:my |the )?(?:desktop|screen|display)[.!]?$/) {
            return .words(String(captured.1).trimmingCharacters(in:CharacterSet(charactersIn:"\"“”")))
        }
        if matches(#"\b(?:draw|sketch|show|render|make|create|design) (?:me )?(?:an? )?(?:3d |wireframe )?cube$"#) { return .cube }
        let reference = matches(#"\b(?:this|these|here|my screen|screenshot|that video|the video|this window|visible|my window)\b"#)
        if matches(#"\b(?:3[ -]?d|wireframe|three.dimensional)\b"#) && matches(#"\b(?:make|model|draw|build|sketch|create|show|diagram|render|design|generate)\b"#) { return .solid(reference) }
        let draw = matches(#"\b(?:draw(?! conclusions?)|sketch|illustrate|annotate|highlight|underline|point (?:out|at|to)|mark up|add an arrow|make a drawing|(?:make|create|show|build|generate) .{0,60}diagram)\b"#)
        if reference && (draw || matches(#"\b(?:explain|circle|label|where|identify|which|find|describe|show|check|understand|walk me through)\b"#)) { return .screen }
        if draw || matches(#"\b(?:make|paint|create) .+ (?:on|onto) (?:the |my )?(?:screen|desktop|display)$"#) { return .sketch }
        return nil
    }
}
extension InkScene {
    static func basic(_ shape:String,_ color:String)->Self {
        let tint = ["red":"#FF5564","blue":"#48B4FF","green":"#62E5A6","orange":"#FF8B40",
                    "pink":"#FF82C5","white":"#FFFFFF","purple":"#BA9AFF"][color] ?? "#FFDB36"
        let mark:InkMark
        switch shape {
        case "line": mark = .line([.init(x:300,y:500),.init(x:700,y:500)],tint,4)
        case "circle": mark = .ellipse(.init(x:360,y:360,width:280,height:280),tint,4)
        case "dot": mark = .ellipse(.init(x:497,y:497,width:6,height:6),tint,10)
        default:
            let count = shape == "triangle" ? 3 : shape == "square" ? 4 : 10
            var points:[CGPoint] = []
            for index in 0...count {
                let angle = Double(index)*2*Double.pi/Double(count) - (count == 4 ? .pi/4 : .pi/2)
                let radius:Double = count == 10 && index%2 == 1 ? 69 : 156
                points.append(.init(x:500+radius*cos(angle),y:500+radius*sin(angle)))
            }
            mark = .line(points,tint,4)
        }
        return InkScene(marks:[mark],summary:color.capitalized + " " + shape,isotropic:true)
    }
}
enum InkDecodingError:LocalizedError {
    case malformed
    var errorDescription:String? { "I couldn’t draw that reliably. Try a simpler shape or a clearer view." }
}
struct InkDocument:Decodable {
    struct Stroke:Decodable {
        let kind:String
        let points:[[Double]]
        let color:String
        let text:String?
        let width:Double?
    }
    let summary:String
    let marks:[Stroke]?
    let vertices:[[Double]]?
    let edges:[[Int]]?

    static func decode(_ input:String,solid:Bool) throws -> InkScene {
        let invalid = InkDecodingError.malformed
        guard input.utf8.count <= 64000 else { throw invalid }
        var source = input.trimmingCharacters(in:.whitespacesAndNewlines)
        if source.hasPrefix("```"), source.hasSuffix("```") {
            source = source.components(separatedBy:"\n").dropFirst().dropLast().joined(separator:"\n")
        }
        guard let result = try? JSONDecoder().decode(Self.self,from:Data(source.utf8)),
              result.summary.count <= 240, !result.summary.isEmpty else { throw invalid }
        if solid {
            guard let vertices = result.vertices, let edges = result.edges,
                  let marks = SolidInk.project(vertices:vertices,edges:edges), !marks.isEmpty else { throw invalid }
            return InkScene(marks:marks,summary:result.summary,isotropic:true)
        }
        guard let marks = result.marks,(1...64).contains(marks.count) else { throw invalid }
        var total = 0
        let shapes = try marks.map { mark -> InkMark in
            total += mark.points.count
            let width = mark.width ?? 3
            guard total <= 800,!mark.points.isEmpty,
                  mark.color.range(of:#"^#[0-9a-fA-F]{6}$"#,options:.regularExpression) != nil,
                  (1...14).contains(width) else { throw invalid }
            let points = try mark.points.map { pair in
                guard pair.count == 2,pair.allSatisfy({ (0...1000).contains($0) }) else { throw invalid }
                return CGPoint(x:pair[0],y:pair[1])
            }
            let origin = points[0]
            switch mark.kind {
            case "line" where points.count >= 2: return .line(points,mark.color,width)
            case "fill" where points.count >= 3: return .fill(points,mark.color)
            case "ellipse" where points.count == 2:
                let frame = CGRect(x:origin.x,y:origin.y,width:points[1].x-origin.x,height:points[1].y-origin.y).standardized
                guard frame.width > 1,frame.height > 1 else { throw invalid }
                return .ellipse(frame,mark.color,width)
            case "label" where points.count == 1:
                guard let text = mark.text,(1...120).contains(text.count) else { throw invalid }
                return .label(origin,text,mark.color)
            case "arrow" where points.count == 2:
                let end = points[1], a = atan2(end.y-origin.y,end.x-origin.x)
                guard hypot(end.x-origin.x,end.y-origin.y) >= 8 else { throw invalid }
                func tip(_ t:CGFloat)->CGPoint { .init(x:end.x-15*cos(a+t),y:end.y-19*sin(a+t)) }
                return .line([origin,end,tip(0.54),end,tip(-0.54)],mark.color,width)
            default: throw invalid
            }
        }
        return InkScene(marks:shapes,summary:result.summary)
    }
}
