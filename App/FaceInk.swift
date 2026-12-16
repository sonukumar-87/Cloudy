import AppKit
import Foundation
import ImageIO
import Vision

@MainActor enum FaceInk {
    nonisolated enum Failure: LocalizedError {
        case request, image, face, eyes, hand, cancelled, space
        var errorDescription: String? {
            switch self {
            case .request: "Give me the exact name to write above your head, ask for glasses or a crown, or play rock paper scissors."
            case .space: "Leave more space above your head in the preview or use a shorter label."
            case .image: "I couldn’t read the screenshot. Show your preview and try again."
            case .face: "I couldn’t find a face. Enlarge your visible preview and face the screen."
            case .eyes: "I couldn’t see both eyes clearly. Face forward and try again."
            case .hand: "Show one whole hand, including your wrist. Hold a fist, open palm or two-finger V and ask again."
            case .cancelled: "The request was cancelled. No score changed."
            }
        }
    }

    nonisolated enum Move: String, CaseIterable, Sendable {
        case rock, paper, scissors
        func beats(_ other: Move) -> Bool {
            switch (self, other) {
            case (.rock,.scissors), (.scissors,.paper), (.paper,.rock): true
            default: false
            }
        }
    }

    struct Score {
        private(set) var player = 0
        private(set) var cloudy = 0
        mutating func record(_ move: Move, against other: Move) -> String {
            if move == other { return "Tie" }
            if move.beats(other) { player += 1; return "You win" }
            cloudy += 1
            return "Cloudy wins"
        }
    }

    private static var score = Score()
    private static var generation = UUID()
    static func resetScore() {
        generation = UUID()
        score = Score()
    }

    enum Request { case round, label(String), props(crown: Bool, glasses: Bool) }

    // Capture from the original string before speech normalization changes case or punctuation.
    private static let labelPattern = try? NSRegularExpression(pattern:
        #"^\s*(?:(?:hey cloudy|cloudy|please|could you|can you|would you)[, ]+)*(write|add|put|place|display|show)\s+(?:(my name|the name|a label saying|a label reading|a label that says|the text|the word)\s+)?(.{1,80}?)\s+(?:above|over|on top of|on)\s+my\s+(?:head|face)(?:[, ]+please)?[.!? ]*$"#,
        options:.caseInsensitive)

    private static func labelName(_ input: String) -> String? {
        guard let match = labelPattern?.firstMatch(in:input,range:NSRange(input.startIndex...,in:input)),
              let range = Range(match.range(at:3),in:input) else { return nil }
        let raw = input[range].trimmingCharacters(in:.whitespaces)
        let quotes: [Character:Character] = ["\"":"\"", "“":"”", "'":"'", "‘":"’"]
        if let first = raw.first, let end = quotes[first], raw.last == end, raw.count >= 3 {
            let name = String(raw.dropFirst().dropLast())
            guard name.count <= 32, name == name.trimmingCharacters(in:.whitespaces),
                  !name.contains(first), !name.contains(end),
                  name.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
            return name
        }
        // Bare "put/add" is shared with props. Require a name cue for those verbs.
        guard match.range(at:2).location != NSNotFound ||
              (input as NSString).substring(with:match.range(at:1)).lowercased() == "write",
              raw.count <= 32,
              raw.range(of:#"^\p{L}[\p{L}\p{M}]*(?:[ '’\-]\p{L}[\p{L}\p{M}]*){0,3}$"#,
                        options:.regularExpression) != nil else { return nil }
        let words = Set(raw.lowercased().split(separator:" "))
        guard words.isDisjoint(with:["my","your","his","her","their","the","a","an","name","label","saying",
                                      "me","it","something","anything","and","then","please","above","over","on",
                                      "write","put","add","is","here","this","that","text"]) else { return nil }
        return raw
    }

    static func request(_ text: String) -> Request? {
        guard text.count < 240, !text.contains(where: \.isNewline) else { return nil }
        if let name = labelName(text) { return .label(name) }
        let words = text.lowercased().replacingOccurrences(of:"’", with:"'")
            .replacingOccurrences(of:#"[\s,!?\.–—-]+"#, with:" ", options:.regularExpression)
            .trimmingCharacters(in:.whitespaces)
            .replacingOccurrences(of:#"^(?:(?:hey cloudy|cloudy|please|can you|could you|would you|let's|lets|can we|let us) )+"#, with:"", options:.regularExpression)
            .replacingOccurrences(of:#" (?:please|for me|right now)$"#, with:"", options:.regularExpression)
        if words.range(of:#"^(?:play )?(?:(?:one|a|another) (?:round|game) of )?(?:(?:rock|stone) paper scissors|rps)(?: with me| one round| again)?(?: and (?:keep|show|put|display) (?:the )?score(?: (?:by|above|next to|over) my (?:head|face))?)?$"#, options:.regularExpression) != nil {
            return .round
        }
        let prop = #"(?:(?:a|the|some|pair of|cool|cute|funny|gold|golden|royal|red|black|round|big|sun) )*(?:crown|glasses|sunglasses|spectacles)"#
        let position = #"(?: (?:on top of|on|over|above|to|around) (?:me|(?:(?:my|the|his|her|their) )?(?:face|head|eyes|forehead)))?"#
        let preview = #"(?: (?:in|on) (?:my |the )?(?:webcam|camera|video|preview|screen)(?: preview)?)?"#
        let pattern = #"^(?:check my face and )?(?:put|place|draw me|draw|add|give me|show|overlay|make me|make) "# + prop + position
            + "(?: and (?:put |draw |add |make )?" + prop + position + ")?" + preview + "$"
        guard words.range(of:pattern, options:.regularExpression) != nil else { return nil }
        let tokens = Set(words.split(separator:" "))
        if words.hasPrefix("make me ") && tokens.isDisjoint(with:["face","head","eyes","webcam","preview","video"]) {
            return nil
        }
        guard !tokens.isDisjoint(with:["face","head","eyes","forehead","me","webcam","camera","preview","video"]) else { return nil }
        return .props(crown:tokens.contains("crown"), glasses:!tokens.isDisjoint(with:["glasses","sunglasses","spectacles"]))
    }

    static func matches(_ text: String) -> Bool { request(text) != nil }

    // Vision uses a lower-left origin, with facial landmarks relative to the face box.
    nonisolated static func point(_ local: CGPoint, in box: CGRect) -> CGPoint {
        CGPoint(x: 1000 * (box.minX + local.x * box.width),
                y: 1000 * (1 - box.minY - local.y * box.height))
    }

    nonisolated struct Finger: Sendable {
        let base, joint, tip: CGPoint
    }

    // Work in image pixels so a wide screen doesn't distort the bend test.
    nonisolated static func classify(wrist: CGPoint, fingers: [Finger]) -> Move? {
        guard fingers.count == 4 else { return nil }
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x-b.x,a.y-b.y) }
        var raised: [Bool] = []
        for finger in fingers {
            let palm = distance(wrist,finger.base)
            let reach = distance(wrist,finger.tip) - distance(wrist,finger.joint)
            let length = distance(finger.base,finger.joint) + distance(finger.joint,finger.tip)
            guard palm > 2, length > 2 else { return nil }
            let straight = distance(finger.base,finger.tip) / length
            if reach > palm * 0.18 && straight > 0.90 { raised.append(true) }
            else if reach < -palm * 0.05 || straight < 0.72 { raised.append(false) }
            else { return nil }
        }
        switch raised {
        case [false,false,false,false]: return .rock
        case [true,true,true,true]: return .paper
        case [true,true,false,false]: return .scissors
        default: return nil
        }
    }

    private nonisolated struct Snapshot: Sendable {
        let size: CGSize
        var face: CGRect?
        var eyes: [CGPoint] = []
        var move: Move?
    }

    @concurrent private nonisolated static func inspect(_ jpeg: Data, round: Bool) async throws -> Snapshot {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData,nil),
              let image = CGImageSourceCreateImageAtIndex(source,0,nil) else { throw Failure.image }
        let faces = VNDetectFaceLandmarksRequest()
        let hands = VNDetectHumanHandPoseRequest()
        hands.maximumHandCount = 2
        var requests: [VNRequest] = [faces]
        if round { requests.append(hands) }
        do { try VNImageRequestHandler(cgImage:image,options:[:]).perform(requests) }
        catch { throw Failure.image }

        // JPEG dimensions are the fallback when the capture carries no point density.
        let info = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any]
        let dpi = (info?[kCGImagePropertyDPIWidth] as? NSNumber)?.doubleValue ?? 72
        let scale = dpi >= 72 && dpi <= 288 ? CGFloat(dpi / 72) : 1
        var result = Snapshot(size:CGSize(width:CGFloat(image.width)/scale,height:CGFloat(image.height)/scale))
        if let face = faces.results?.max(by: {
            $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height
        }) {
            let box = face.boundingBox
            result.face = CGRect(x:1000 * box.minX,y:1000 * (1-box.maxY),width:1000 * box.width,height:1000 * box.height)
            for region in [face.landmarks?.leftEye, face.landmarks?.rightEye] {
                guard let region, region.pointCount > 0 else { continue }
                let points = region.normalizedPoints
                guard !points.isEmpty else { continue }
                let n = CGFloat(points.count)
                var center = CGPoint.zero
                for p in points { center.x += p.x/n; center.y += p.y/n }
                result.eyes.append(point(center,in:box))
            }
            result.eyes.sort { $0.x < $1.x }
        }
        if round {
            guard let observations = hands.results, observations.count == 1,
                  let hand = observations.first else { throw Failure.hand }
            typealias Joint = VNHumanHandPoseObservation.JointName
            func pixel(_ key: Joint) throws -> CGPoint {
                guard let p = try? hand.recognizedPoint(key), p.confidence >= 0.35 else { throw Failure.hand }
                return CGPoint(x:p.location.x * CGFloat(image.width),y:p.location.y * CGFloat(image.height))
            }
            let joints: [(Joint,Joint,Joint)] = [
                (.indexMCP,.indexPIP,.indexTip), (.middleMCP,.middlePIP,.middleTip),
                (.ringMCP,.ringPIP,.ringTip), (.littleMCP,.littlePIP,.littleTip)
            ]
            let fingers = try joints.map { keys in
                try Finger(base:pixel(keys.0),joint:pixel(keys.1),tip:pixel(keys.2))
            }
            result.move = try classify(wrist:pixel(.wrist),fingers:fingers)
        }
        return result
    }

    static func render(_ text: String, jpeg: Data) async throws -> InkScene {
        guard let intent = request(text) else { throw Failure.request }
        let token = generation
        let round: Bool
        if case .round = intent { round = true } else { round = false }
        guard !Task.isCancelled else { throw Failure.cancelled }
        let snapshot = try await inspect(jpeg,round:round)
        guard !Task.isCancelled, !round || token == generation else { throw Failure.cancelled }
        switch intent {
        case .round:
            guard let move = snapshot.move, let other = Move.allCases.randomElement() else { throw Failure.hand }
            let outcome = score.record(move,against:other)
            let tally = "You \(score.player)  ·  Cloudy \(score.cloudy)"
            let result = "\(move.rawValue.capitalized) vs \(other.rawValue) · \(outcome)"
            let origin = scoreOrigin(snapshot.face)
            return InkScene(marks:[
                .label(origin,tally,"#FFCF53"),
                .label(CGPoint(x:origin.x,y:origin.y+46),result,"#FFFFFF")
            ],summary:"You played \(move.rawValue). Cloudy played \(other.rawValue). \(outcome). \(tally)")
        case let .label(name):
            guard let face = snapshot.face else { throw Failure.face }
            return try nameScene(name,face:face,size:snapshot.size)
        case let .props(crown,glasses):
            guard let face = snapshot.face else { throw Failure.face }
            return try props(face:face,eyes:snapshot.eyes,crown:crown,glasses:glasses)
        }
    }

    static func nameScene(_ name: String, face: CGRect, size: CGSize) throws -> InkScene {
        // Construct the arrow in points so its tangent and arrowhead survive aspect changes.
        let radius: CGFloat = 19.5
        let font = NSFont.systemFont(ofSize:19,weight:.semibold)
        let width = ceil((name as NSString).size(withAttributes:[.font:font]).width) + 32
        let tip = CGPoint(x:face.midX * size.width / 1000,y:face.minY * size.height / 1000)
        guard size.width >= width + 16, tip.y >= 72 else { throw Failure.space }
        let direction: CGFloat = tip.x < size.width / 2 ? 1 : -1
        let gap = min(60,tip.y - 47)
        let x = direction > 0 ? tip.x + 36 : tip.x - 36 - width
        let origin = CGPoint(x:min(size.width-width-8,max(8,x)),y:tip.y-gap-2*radius)
        // Leave the lower corner tangent to the capsule's circular end.
        let edge = direction > 0 ? origin.x : origin.x+width
        let cosine = CGFloat(3).squareRoot()/2
        let start = CGPoint(x:edge + direction*radius*(1-cosine),y:origin.y+1.5*radius)
        let handle = (tip.y-start.y)/2
        let control = CGPoint(x:start.x + direction*handle/2,y:start.y+cosine*handle)
        func normalized(_ p: CGPoint) -> CGPoint {
            CGPoint(x:min(1000,max(0,p.x*1000/size.width)),y:min(1000,max(0,p.y*1000/size.height)))
        }
        var curve: [CGPoint] = []
        for index in 0...24 {
            let t = CGFloat(index)/24
            let u = 1-t
            let px = u*u*u*start.x + 3*u*u*t*control.x + t*t*(3-2*t)*tip.x
            let py = u*u*u*start.y + 3*u*u*t*control.y + 3*u*t*t*(tip.y-handle) + t*t*t*tip.y
            curve.append(normalized(CGPoint(x:px,y:py)))
        }
        let head = [CGPoint(x:tip.x-7,y:tip.y-13),tip,CGPoint(x:tip.x+7,y:tip.y-13)]
        let yellow = "#FFD400"
        return InkScene(marks:[
            .line(curve,yellow,3),
            .line(head.map(normalized),yellow,3),
            .label(normalized(origin),name,"#FFFFFF")
        ],summary:"Placed “\(name)” above the face in this screenshot.")
    }

    static func scoreOrigin(_ face: CGRect?) -> CGPoint {
        guard let face else { return CGPoint(x:25,y:35) }
        let x = face.maxX < 685 ? face.maxX + 12 : face.minX - 295
        return CGPoint(x:max(8,min(700,x)),y:max(8,min(880,face.minY)))
    }

    static func props(face: CGRect, eyes: [CGPoint], crown: Bool, glasses: Bool) throws -> InkScene {
        var marks: [InkMark] = []
        func bounded(_ x: CGFloat,_ y: CGFloat) -> CGPoint {
            CGPoint(x:max(0,min(1000,x)),y:max(0,min(1000,y)))
        }
        if crown {
            let base = max(face.minY + 0.12 * face.height,0.22 * face.height)
            let height = min(base,0.38 * face.height)
            func jewel(_ x: CGFloat,_ y: CGFloat) -> CGPoint {
                bounded(face.minX + face.width*x,base - height*y)
            }
            let shape = [jewel(0.10,0),jewel(0,0.84),jewel(0.30,0.45),jewel(0.5,1),
                         jewel(0.70,0.45),jewel(1,0.84),jewel(0.90,0)]
            marks.append(.fill(shape,"#FFD452"))
            marks.append(.line(shape + [shape[0]],"#AE5A10",2))
            marks.append(.line([jewel(0.10,0.12),jewel(0.90,0.12)],"#FFF4AD",3))
            marks.append(.fill([jewel(0.43,0.4),jewel(0.50,0.63),jewel(0.57,0.4),jewel(0.50,0.2)],"#CF366F"))
        }
        if glasses {
            guard eyes.count == 2 else { throw Failure.eyes }
            let a = eyes[0], b = eyes[1]
            let gap = b.x-a.x
            guard gap > face.width * 0.16 else { throw Failure.eyes }
            let rx = min(gap*0.44,face.width*0.23)
            let ry = face.height*0.125
            let rim = "#422C66"
            for eye in eyes {
                let lens = CGRect(x:eye.x-rx,y:eye.y-ry,width:2*rx,height:2*ry)
                    .intersection(CGRect(x:0,y:0,width:1000,height:1000))
                guard !lens.isEmpty else { throw Failure.eyes }
                marks.append(.ellipse(lens,rim,4))
            }
            marks.append(.line([bounded(a.x+rx,a.y),bounded((a.x+b.x)/2,(a.y+b.y)/2-ry*0.32),
                                bounded(b.x-rx,b.y)],rim,3))
            marks.append(.line([bounded(a.x-rx,a.y),bounded(face.minX,a.y-ry*0.4)],rim,3))
            marks.append(.line([bounded(b.x+rx,b.y),bounded(face.maxX,b.y-ry*0.4)],rim,3))
        }
        let name = crown ? (glasses ? "Crown and glasses" : "Crown") : "Glasses"
        return InkScene(marks:marks,summary:"\(name) placed on the still preview.")
    }
}
