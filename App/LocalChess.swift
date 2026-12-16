import Foundation
import CryptoKit
import AssistantControl

/// Offline computer games only. Resolve a move against this exact 64-button
/// snapshot. The native agent still owns delivery, cancellation and evidence.
actor LocalChess {
    static let executable=Bundle.main.bundleURL.deletingLastPathComponent()
        .appendingPathComponent("LocalModels/Stockfish-19/stockfish-macos-universal")
    static var installed:Bool {FileManager.default.isExecutableFile(atPath:executable.path)}
    static func supports(_ request:String)->Bool {
        let words=SpokenInstruction(request).body
        guard words.starts(with:["play","chess"]) else {return false}
        let rest=Array(words.dropFirst(2))
        let contexts=[["in","the","background"],["while","i","work"],["in","background"],[]]
        let aims=[["and","win"],["and","win","the","game"],["and","win","the","match"],["until","you","win"],["to","win"],[]]
        return contexts.contains { c in aims.contains{a in rest==a+c || rest==c+a} }
    }
    enum Failure:LocalizedError {
        case invalid,engine,unavailable,promotion
        var errorDescription:String? {
            switch self {
            case .invalid:return "I need a standard Apple Chess board and a computer opponent."
            case .engine:return "The local chess engine couldn’t find a move."
            case .unavailable:return "The installed chess engine couldn’t be verified."
            case .promotion:return "Choose the promotion piece in Chess to continue."
            }
        }
    }

    struct Position:Sendable {
        var rows=[String:Int]()
        var pieces=[String:String]()
        var layout=""
        init(_ snapshot:WindowSample) throws {
            let symbols=["rook":"r","knight":"n","bishop":"b","queen":"q","king":"k","pawn":"p"]
            guard snapshot.squares.count==64 else {throw Failure.invalid}
            for (index,title) in snapshot.squares {
                let label=title.lowercased(),key=String(label.suffix(2))
                guard rows[key]==nil,(1...4000).contains(index) else {throw Failure.invalid}
                rows[key]=index
                if label==key {continue}
                let fields=label.dropLast(2).split(whereSeparator:{$0=="," || $0==" "})
                guard fields.count==2,["white","black"].contains(fields[0]),
                      let symbol=symbols[String(fields[1])],
                      symbol != "p" || (key.last != "1" && key.last != "8") else {throw Failure.invalid}
                pieces[key]=fields[0]=="white" ? symbol.uppercased():symbol
            }
            for piece in ["k","K"] where pieces.values.filter({$0==piece}).count != 1 {throw Failure.invalid}
            var ranks=[String]()
            for rank in (1...8).reversed() {
                var line="",empty=0
                for file in "abcdefgh" {
                    let key=String(file)+String(rank)
                    guard rows[key] != nil else {throw Failure.invalid}
                    guard let man=pieces[key] else {empty+=1;continue}
                    if empty>0 {line+=String(empty);empty=0}
                    line+=man
                }
                if empty>0 {line+=String(empty)}
                ranks.append(line)
            }
            layout=ranks.joined(separator:"/")
        }
    }

    private var rights="KQkq"
    private var last:Position?
    private var verified=false
    static func searchMilliseconds(_ pace:TaskPace) -> Int {
        switch pace {case .faster:60;case .normal:140;case .slower:280}
    }
    func plan(_ board:WindowSample,pace:TaskPace = .normal) throws ->String {
        guard let turn=board.chessTurn,!turn.waiting,turn.result==nil else {throw Failure.invalid}
        let current=try Position(board)
        if last==nil && current.layout != "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR" {rights=""}
        for (name,sq,king,man,rook) in [("K","e1","K","h1","R"),("Q","e1","K","a1","R"),("k","e8","k","h8","r"),("q","e8","k","a8","r")] {
            if current.pieces[sq] != king || current.pieces[man] != rook {rights=rights.replacingOccurrences(of:name,with:"")}
        }
        var ep="-"
        if let old=last {
            let white=turn.side=="white",pawn=white ? "p":"P"
            for file in "abcdefgh" {
                let src=String(file)+(white ? "7":"2"),dst=String(file)+(white ? "5":"4")
                if old.pieces[src]==pawn && current.pieces[src]==nil && current.pieces[dst]==pawn && old.pieces[dst] != pawn {
                    ep=String(file)+(white ? "6":"3")
                }
            }
        }
        let fen=current.layout+" "+(turn.side=="white" ? "w":"b")+" "+(rights.isEmpty ? "-":rights)+" "+ep+" 0 1"
        if !verified {
            let data=try Data(contentsOf:Self.executable,options:.mappedIfSafe)
            guard SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined()=="8eed61129d1493c5d1f2fd9323f0c54c47ac49319911fbde18c6b9c87e8b13c5" else {throw Failure.unavailable}
            verified=true
        }
        try Task.checkCancellation()
        let token=try Self.search(fen,pace:pace)
        try Task.checkCancellation()
        guard token.count==4 || token.count==5,
              let from=current.rows[String(token.prefix(2))],
              let to=current.rows[String(token.dropFirst(2).prefix(2))],from != to else {throw Failure.engine}
        if token.count==5 && token.last != "q" {throw Failure.promotion}
        last=current
        return #"{"actions":[{"type":"press","index":\#(from)},{"type":"press","index":\#(to)}]}"#
    }

    private static func search(_ fen:String,pace:TaskPace) throws ->String {
        let process=Process(),input=Pipe(),output=Pipe()
        process.executableURL=executable
        process.standardInput=input
        process.standardOutput=output
        process.standardError=FileHandle.nullDevice
        process.currentDirectoryURL=executable.deletingLastPathComponent()
        try process.run()
        let watchdog=DispatchWorkItem {if process.isRunning {process.terminate()}}
        DispatchQueue.global().asyncAfter(deadline:.now()+4,execute:watchdog)
        defer {
            watchdog.cancel()
            try? input.fileHandleForWriting.close()
            if process.isRunning {process.terminate()}
            try? output.fileHandleForReading.close()
        }
        let command="uci\nsetoption name Threads value 1\nsetoption name Hash value 16\nisready\nposition fen \(fen)\ngo movetime \(searchMilliseconds(pace))\n"
        try input.fileHandleForWriting.write(contentsOf:Data(command.utf8))
        var received=Data()
        while received.count < 131072 {
            try Task.checkCancellation()
            let part=output.fileHandleForReading.availableData
            guard !part.isEmpty else {break}
            received.append(part)
            guard part.last==10 || received.range(of:Data("bestmove ".utf8)) != nil else {continue}
            if let line=String(decoding:received,as:UTF8.self).split(separator:"\n").last(where:{$0.hasPrefix("bestmove ")}),
               received.last==10, let move=line.split(separator:" ").dropFirst().first {
                try? input.fileHandleForWriting.write(contentsOf:Data("quit\n".utf8))
                return String(move)
            }
        }
        throw Failure.engine
    }
}
