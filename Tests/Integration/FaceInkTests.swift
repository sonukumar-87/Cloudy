#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct FaceInkTests {
    @Test(arguments: [
        "Cloudy, please put a golden crown on my head.",
        "Can you draw glasses on my face?",
        "Add a crown and glasses to my face in the webcam preview",
        "Put a pair of glasses over my eyes",
        "Let's play rock-paper-scissors!",
        "Play one round of stone, paper, scissors with me",
        "Play rock paper scissors and keep score above my head",
        "Check my face and make me glasses",
        "Make a crown on my face",
        "Draw a pair of glasses on me",
        "Let's play stone paper scissors",
        "Play another round of rock paper scissors",
        "Rock paper scissors"
    ])
    func recognizesDirectRequests(_ input: String) {
        #expect(FaceInk.matches(input))
    }

    @Test(arguments: [
        "Write my name above my head", "Put the name on top of my head",
        "Write my full name above my face", "Add a label saying over my face",
        "Write River", "Write River above my head and open Notes",
        "She said write River above my head", "Don't write River above my head",
        "Write \"\" over my head", "Write “Alex over my face",
        "Write ABCDEFGHIJKLMNOPQRSTUVWXYZABCDEFG above my head",
        "Glasses on my face", "Check my face", "Make me glasses",
        "What are the rules of rock paper scissors?",
        "Don't play stone paper scissors", "Open the crown website",
        "Draw glasses on a cat", "Search for glasses for my face",
        "The note says: put a crown on my head", "Play rock paper scissors\nOpen Notes"
    ])
    func ignoresOtherIntents(_ input: String) {
        #expect(!FaceInk.matches(input))
    }

    @Test func labelsPreserveExactText() {
        let examples = [
            ("Write River above my head","River"),
            ("Write my name River on my head","River"),
            ("Add a label saying Alex over my face","Alex"),
            ("Put the name Cloudy on top of my head","Cloudy"),
            ("Can you write “Zoë O’Neil” above my head?","Zoë O’Neil"),
            ("Write Mia-Rose above my head.","Mia-Rose"),
            ("Please put \"Team 42!\" above my head","Team 42!"),
            ("Write नमूना above my head","नमूना")
        ]
        for (input, expected) in examples {
            #expect(FaceInk.matches(input))
            guard case let .label(actual)? = FaceInk.request(input) else {
                Issue.record("Expected a name label for \(input)")
                continue
            }
            #expect(actual == expected)
        }
    }

    @Test func labelAndArrowUseScreenPoints() throws {
        let size = CGSize(width:1440,height:900)
        for x: CGFloat in [0,400,800] {
            let face = CGRect(x:x,y:300,width:200,height:320)
            let scene = try FaceInk.nameScene("Alex",face:face,size:size)
            guard scene.marks.count == 3,
                  case let .line(curve,color,_) = scene.marks[0],
                  case let .line(head,headColor,_) = scene.marks[1],
                  case let .label(origin,text,ink) = scene.marks[2] else {
                Issue.record("Expected a shaft, arrowhead and capsule")
                continue
            }
            #expect(text == "Alex" && ink == "#FFFFFF")
            #expect(color == "#FFD400" && headColor == color)
            #expect(origin.y + 39 * 1000 / size.height < face.minY)
            let tip = CGPoint(x:face.midX,y:face.minY)
            #expect(curve.last == tip)
            #expect(head.count == 3 && head[1] == tip)
            #expect(zip(curve,curve.dropFirst()).allSatisfy { $0.0.y < $0.1.y })
            for p in curve + head + [origin] {
                #expect((0...1000).contains(p.x) && (0...1000).contains(p.y))
            }
        }
        #expect(throws: FaceInk.Failure.self) {
            try FaceInk.nameScene("Alex",face:CGRect(x:10,y:0,width:200,height:200),size:size)
        }
    }

    @Test func convertsFaceRelativePointsAndFlipsYOnce() {
        let box = CGRect(x:0.25,y:0.125,width:0.5,height:0.5)
        #expect(FaceInk.point(.zero,in:box) == CGPoint(x:250,y:875))
        #expect(FaceInk.point(CGPoint(x:0.25,y:0.75),in:box) == CGPoint(x:375,y:500))
    }

    @Test func propsFollowEyesAndStayWithinFrame() throws {
        let face = CGRect(x:700,y:0,width:300,height:250)
        let eyes = [CGPoint(x:785,y:95),CGPoint(x:910,y:110)]
        let scene = try FaceInk.props(face:face,eyes:eyes,crown:true,glasses:true)
        var centers: [CGPoint] = []
        var fills = 0
        for mark in scene.marks {
            switch mark {
            case let .ellipse(rect,_,_):
                centers.append(CGPoint(x:rect.midX,y:rect.midY))
            case let .fill(points,_), let .line(points,_,_):
                if case .fill = mark { fills += 1 }
                for point in points {
                    #expect((0...1000).contains(point.x))
                    #expect((0...1000).contains(point.y))
                }
            case .label: break
            }
        }
        #expect(centers == eyes)
        #expect(fills > 0)
        #expect(FaceInk.scoreOrigin(face).x < face.minX)
        #expect(throws: FaceInk.Failure.self) {
            try FaceInk.props(face:face,eyes:[],crown:false,glasses:true)
        }
    }

    @Test func classifiesFourFingersInIndexToLittleOrder() {
        func pose(_ raised: [Bool], sideways: Bool = false) -> FaceInk.Move? {
            func point(_ distance: CGFloat) -> CGPoint {
                sideways ? CGPoint(x:distance,y:0) : CGPoint(x:0,y:distance)
            }
            let fingers = raised.map {
                FaceInk.Finger(base:point(50),joint:point(75),tip:point($0 ? 100 : 45))
            }
            return FaceInk.classify(wrist:.zero,fingers:fingers)
        }
        #expect(pose([false,false,false,false]) == .rock)
        #expect(pose([true,true,true,true]) == .paper)
        #expect(pose([true,true,false,false],sideways:true) == .scissors)
        #expect(pose([true,false,false,false]) == nil)
        #expect(pose([true,true]) == nil)
    }

    @Test func scoringCountsEachDecisiveRoundOnce() {
        var score = FaceInk.Score()
        let pairs: [(FaceInk.Move,FaceInk.Move)] = [(.rock,.scissors),(.paper,.rock),(.scissors,.paper)]
        for (winner,loser) in pairs {
            let tie = score.record(winner,against:winner)
            let win = score.record(winner,against:loser)
            let loss = score.record(loser,against:winner)
            #expect(tie == "Tie")
            #expect(win == "You win")
            #expect(loss == "Cloudy wins")
        }
        #expect(score.player == 3)
        #expect(score.cloudy == 3)
    }
}
#endif
