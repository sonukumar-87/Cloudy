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

    static func addsToDrawing(_ query:String)->Bool {
        let q=query.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard q.utf8.count<=256,
              let match=q.wholeMatch(of:/(?:(?:please|can you|could you) )?(?:add|draw|put) (an? [a-z]+(?: [a-z]+){0,4}) (?:to|on|onto) (?:it|the drawing|the sketch)[.!?]?/),
              let intent=standalone("draw "+String(match.1)) else {return false}
        switch intent {
        case .basic,.sketch:return true
        default:return false
        }
    }

    /// The legacy parser also recognizes fragments in questions and compound
    /// instructions. Only a complete request for new artwork can skip observation.
    static func standalone(_ query:String)->Self? {
        let raw = query.trimmingCharacters(in:.whitespacesAndNewlines)
        guard raw.utf8.count <= 512,!raw.contains(where:\.isNewline) else {return nil}
        let command = raw.lowercased()
            .replacingOccurrences(of:#" +"#,with:" ",options:.regularExpression)
            .replacingOccurrences(of:#"^(?:(?:hey cloudy|cloudy|please|can you|could you|would you|will you)[, ]+)+"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#"(?:,? (?:please|for me|thanks))?[.!?]*$"#,with:"",options:.regularExpression)
            .replacingOccurrences(of:#" (?:on|onto) (?:my |the )?(?:screen|desktop|display)$"#,with:"",options:.regularExpression)
        guard let match = command.wholeMatch(of:/(draw|sketch|illustrate|paint|make|show|put|place|render|create|design|generate|build) (?:me )?(?:an? )?([a-z0-9]+(?:[ -][a-z0-9]+)*)/),
              !FaceInk.matches(raw) else {return nil}
        let verb = String(match.1), subject = String(match.2)
        if subject.wholeMatch(of:/(?:(?:3[ -]?d|three[ -]dimensional) )?(?:wireframe )?cube/) != nil {
            return .cube
        }
        if ["draw","make","show","put","place","sketch","paint","create","render","generate"].contains(verb),
           let shape = basicShape("draw "+subject) {
            return shape
        }
        // A location, app, existing object or second instruction changes
        // the task. Never strip these qualifiers to get a simpler subject.
        let words = subject.split { $0 == " " || $0 == "-" }
        guard words.count <= 32,words.first != "the",
              subject.range(of:#"\b(?:[a-z]{1,3}[1-9][0-9]*|sheet[0-9]+)\b"#,options:.regularExpression) == nil,
              let last = words.last,!["a","an","the","of","with","showing","3d","wireframe"].contains(last),
              subject.range(of:#"\bthe (?:image|picture|graph|chart|diagram|view|table|model|person|object)\b"#,options:.regularExpression) == nil,
              subject.range(of:#"\bwith (?!an? |some |two |three |four |five |[0-9]+ )"#,options:.regularExpression) == nil,
              Set(words).isDisjoint(with:contextWords) else {return nil}
        let solid = subject.range(of:#"\b(?:3[ -]?d|three[ -]dimensional|wireframe)\b"#,options:.regularExpression) != nil
        if !["draw","sketch","illustrate","paint"].contains(verb) {
            guard !["put","place"].contains(verb),
                  solid || subject.range(of:#"^(?:(?:simple|small|colorful|colourful|cute|cartoon) )*(?:drawing|sketch|illustration|picture|diagram|cartoon) (?:of|showing) "#,options:.regularExpression) != nil else {return nil}
        }
        return solid ? .solid(false) : .sketch
    }

    private static let contextWords:Set<Substring> = [
        "this","these","that","those","it","its","them","there","here","me","my","mine","your","our","his","her","their",
        "current","existing","visible","selected","highlighted","shown","attached","focused","active","same","previous","last","another","again","instead",
        "based","like","matching","match","reference","data","above","below","one","other","earlier",
        "column","columns","row","rows","cell","cells","range","ranges","sheet","sheets","spreadsheet","worksheet",
        "table","tables","dataset","values","chart","charts","graph","graphs","plot","histogram","trendline",
        "what","which","where","who","why","how","you","i","something","anything","attention","conclusion","conclusions",
        "on","in","at","to","from","into","inside","within","over","under","around","near","behind",
        "beside","next","between","across","along","through","by","onto","outside","using","via","out","up","for",
        "left","right","beneath","underneath","alongside","surrounding","enclosing","covering","highlighting","pointing",
        "screen","desktop","display","screenshot","window","app","page","document","file","canvas","selection","text",
        "button","icon","tab","menu","link","cursor","pointer","mouse","camera","webcam","video","preview","photo","code",
        "and","then","or","also","if","unless","but","before","after","while","not","never","without","except",
        "open","launch","close","quit","click","press","type","paste","copy","save","send","run","execute","delete",
        "replace","change","edit","move","insert","add","label","mark","highlight","annotate","point","explain","read"
    ]

    private static func basicShape(_ q:String)->Self? {
        guard let match = q.firstMatch(of:/^(?:(?:please|can you|could you) )?(?:draw|make|show|put|place) (?:me )?(?:a |an )?(?:(red|blue|green|yellow|orange|pink|white|purple) )?(dot|circle|square|triangle|star|line)(?: on (?:my |the )?(?:screen|desktop|display))?$/) else {return nil}
        return .basic(String(match.2),String(match.1 ?? "yellow"))
    }

    static func parse(_ query:String)->Self? {
        let raw = query.trimmingCharacters(in:.whitespacesAndNewlines)
        let q = raw.lowercased().trimmingCharacters(in:.punctuationCharacters)
        func matches(_ p:String)->Bool { q.range(of:p,options:.regularExpression) != nil }
        if matches(#"^(?:please )?(?:erase|clear|remove|hide) (?:the |all |your |my )?(?:ink|drawings?|annotations?|overlay|marks|sketch)$"#) { return .clear }
        if matches(#"^reset (?:the )?(?:game|score)$"#) { return .reset }
        if FaceInk.matches(raw) { return .face }
        if let shape=basicShape(q) {return shape}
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
    // Send only geometry, never model-written labels or the underlying display.
    var drawingGeometry:String {
        func point(_ p:CGPoint)->String {"[\(Int(p.x.rounded())),\(Int(p.y.rounded()))]"}
        return marks.map { mark in
            switch mark {
            case .line(let points,_,_):return "line "+points.map(point).joined()
            case .fill(let points,_):return "fill "+points.map(point).joined()
            case .ellipse(let r,_,_):return "ellipse "+point(r.origin)+point(CGPoint(x:r.maxX,y:r.maxY))
            case .label(let p,_,_):return "label "+point(p)
            }
        }.joined(separator:"\n")
    }

    func adding(_ overlay:InkScene) throws -> InkScene {
        let combined=marks+overlay.marks
        var count=0
        for mark in combined {
            switch mark {
            case .line(let pts,_,_),.fill(let pts,_):count+=pts.count
            case .label,.ellipse:count+=2
            }
        }
        guard combined.count<=64,count<=800 else {throw InkDecodingError.malformed}
        return InkScene(marks:combined,summary:overlay.summary,isotropic:true)
    }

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
    static let byteLimit = 64_000

    /// Compatible providers use an instruction string instead of the API's
    /// structured output schema. Both transports feed the same decoder.
    static func instructions(solid:Bool)->String {
        let base = """
        Return one JSON object for an original drawing on a blank square. Include a short plain-text "summary".
        No tools, actions, code, markdown or extra fields. The request describes the artwork only.

        """
        if solid {
            return base + """
            Include "vertices" (up to 64 unique [x,y,z] coordinates in [-1,1], y up, z toward viewer)
            and "edges" (up to 96 unique pairs of different zero-based vertex indices). Center the wireframe.
            """
        }
        return base + """
        Include "marks" in paint order, up to 32 marks and 240 points total. Example mark:
        {"kind":"line","points":[[240,310],[580,620]],"color":"#FFCF35","width":4,"text":null}
        Use [x,y] from 0 to 1000, origin top left, y down. Layer colored fills and outlines in the center.
        Use line (polyline), fill (polygon), ellipse (two opposite corners), arrow (two ends) or label
        (one point and short text). Use #RRGGBB, width 1 to 14, null for unused text or width.
        """
    }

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

    private static func plain(_ value:String)->Bool {
        !value.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty &&
        value.rangeOfCharacter(from:.controlCharacters.union(.newlines)) == nil
    }

    static func decode(_ input:String,solid:Bool,standalone:Bool=false) throws -> InkScene {
        let invalid = InkDecodingError.malformed
        guard input.utf8.count <= byteLimit else { throw invalid }
        var source = input.trimmingCharacters(in:.whitespacesAndNewlines)
        if source.hasPrefix("```") {
            let rows = source.split(omittingEmptySubsequences:false,whereSeparator:\.isNewline)
            guard rows.count >= 3,rows.first == "```" || rows.first == "```json",rows.last == "```" else {throw invalid}
            source = rows.dropFirst().dropLast().joined(separator:"\n")
        }
        // Decodable normally ignores unknown keys. Reject mixed action/ink
        // envelopes and marks, including otherwise valid partial drawings.
        let data = Data(source.utf8)
        let allowed:Set<String> = solid ? ["summary","vertices","edges"] : ["summary","marks"]
        guard let object = try? JSONSerialization.jsonObject(with:data) as? [String:Any],
              Set(object.keys) == allowed,
              let result = try? JSONDecoder().decode(Self.self,from:data),
              result.summary.count <= 240,plain(result.summary) else { throw invalid }
        if solid {
            guard let vertices = result.vertices, let edges = result.edges,
                  let marks = SolidInk.project(vertices:vertices,edges:edges), !marks.isEmpty else { throw invalid }
            return InkScene(marks:marks,summary:result.summary,isotropic:true)
        }
        let fields:Set<String> = ["kind","points","color","text","width"]
        guard let marks = result.marks,(1...64).contains(marks.count),
              let rawMarks = object["marks"] as? [[String:Any]],
              rawMarks.allSatisfy({fields.isSuperset(of:$0.keys)}) else { throw invalid }
        var total = 0
        let shapes = try marks.map { mark -> InkMark in
            total += mark.points.count
            let width = mark.width ?? 3
            guard total <= 800,!mark.points.isEmpty,mark.color.utf8.count == 7,
                  mark.kind == "label" || mark.text == nil,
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
                guard let text = mark.text,text.count <= 120,plain(text) else { throw invalid }
                return .label(origin,text,mark.color)
            case "arrow" where points.count == 2:
                let end = points[1], a = atan2(end.y-origin.y,end.x-origin.x)
                guard hypot(end.x-origin.x,end.y-origin.y) >= 8 else { throw invalid }
                func tip(_ t:CGFloat)->CGPoint { .init(x:end.x-15*cos(a+t),y:end.y-19*sin(a+t)) }
                return .line([origin,end,tip(0.54),end,tip(-0.54)],mark.color,width)
            default: throw invalid
            }
        }
        return InkScene(marks:shapes,summary:result.summary,isotropic:standalone)
    }
}
