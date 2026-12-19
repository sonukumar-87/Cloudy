import Foundation
import CryptoKit
import Darwin
import AssistantControl

/// Offline computer games only. Resolve a move against this exact 64-button
/// snapshot. The native agent still owns delivery, cancellation and evidence.
actor LocalChess {
    static let executable=InstallLocations.current.chess
    static var installed:Bool {FileManager.default.isExecutableFile(atPath:executable.path)}
    static func supports(_ request:String)->Bool {
        let words=SpokenInstruction(request).body
        guard words.starts(with:["play","chess"]) else {return false}

        // Match the whole request. Each modifier can appear once, in any
        // order. Never discard a destination, game setup or second action.
        var rest=words.dropFirst(2)
        func take(_ alternatives:[String]...) -> Bool {
            guard let phrase=alternatives.first(where:{rest.starts(with:$0)}) else {return false}
            rest=rest.dropFirst(phrase.count)
            return true
        }
        var forUser=false, background=false, win=false
        while !rest.isEmpty {
            if !forUser, take(["for","me"]) {
                forUser=true
            } else if !background, take(["in","the","background"],["in","background"],
                                       ["while","i","work"],["while","i","keep","working"]) {
                background=true
            } else if !win, take(["and","win"],["and","try","to","win"],["until","you","win"],["to","win"]) {
                win=true
                _=take(["it"],["the","game"],["the","match"])
            } else {
                return false
            }
        }
        return true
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
    private let engineURL:URL
    private let idleTimeout:Duration
    private var worker:UCIWorker?
    private var expiry:Task<Void,Error>?
    var enginePID:pid_t? {worker?.process.processIdentifier}

    init(engineURL:URL = LocalChess.executable,idleTimeout:Duration = .seconds(15)) {
        self.engineURL=engineURL
        self.idleTimeout=idleTimeout
    }

    deinit {expiry?.cancel()}

    private func expire() {
        // A new plan can cancel an already-awake timer queued on this actor.
        if !Task.isCancelled {worker=nil}
    }

    static func searchMilliseconds(_ pace:TaskPace) -> Int {
        switch pace {case .faster:60;case .normal:140;case .slower:280}
    }
    func plan(_ board:WindowSample,pace:TaskPace = .normal) throws ->String {
        // Only park a worker after a complete, validated reply. Any throw
        // (including cancellation) closes this stream before the next plan.
        expiry?.cancel()
        expiry=nil
        let parked=worker
        worker=nil
        try Task.checkCancellation()
        guard let turn=board.chessTurn,!turn.waiting,turn.result==nil else {throw Failure.invalid}
        let current=try Position(board)
        var rights=self.rights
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
        let deadline=ContinuousClock.now + .seconds(4)
        let worker:UCIWorker
        if let parked,parked.process.isRunning {
            worker=parked
        } else {
            let data=try Data(contentsOf:engineURL,options:.mappedIfSafe)
            guard SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined()=="8eed61129d1493c5d1f2fd9323f0c54c47ac49319911fbde18c6b9c87e8b13c5" else {throw Failure.unavailable}
            try Task.checkCancellation()
            let process=Process()
            process.executableURL=engineURL
            process.currentDirectoryURL=engineURL.deletingLastPathComponent()
            worker=try UCIWorker(process,until:deadline)
        }
        let token=try worker.search(fen,pace:pace,until:deadline)
        try Task.checkCancellation()
        let source=String(token.prefix(2)),target=String(token.dropFirst(2).prefix(2))
        let white=turn.side=="white"
        guard token.count==4 || token.count==5,
              let from=current.rows[source],let to=current.rows[target],from != to,
              current.pieces[source]?.first?.isUppercase==white,
              current.pieces[target]?.first?.isUppercase != white else {throw Failure.engine}
        if token.count==5 && token.last != "q" {throw Failure.promotion}
        self.worker=worker
        self.rights=rights
        last=current
        // Finished window agents may remain visible long after play stops.
        expiry=Task { [weak self,idleTimeout] in
            try await Task.sleep(for:idleTimeout)
            await self?.expire()
        }
        return #"{"actions":[{"type":"press","index":\#(from)},{"type":"press","index":\#(to)}]}"#
    }

    /// One synchronous exchange at a time on the game actor. UCI has no
    /// request IDs, so never suspend that actor between position and bestmove.
    final class UCIWorker {
        fileprivate let process:Process
        private let input=Pipe(),output=Pipe()

        init(_ process:Process,until deadline:ContinuousClock.Instant) throws {
            self.process=process
            process.standardInput=input
            process.standardOutput=output
            process.standardError=FileHandle.nullDevice
            let writer=input.fileHandleForWriting.fileDescriptor
            guard fcntl(writer,F_SETNOSIGPIPE,1) != -1,
                  fcntl(writer,F_SETFL,O_NONBLOCK) != -1,
                  fcntl(output.fileHandleForReading.fileDescriptor,F_SETFL,O_NONBLOCK) != -1 else {throw Failure.engine}
            try process.run()
            try send("uci\n")
            _=try reply("uciok",until:deadline)
            try send("setoption name Threads value 1\nsetoption name Hash value 16\n")
        }

        deinit {
            if process.isRunning {try? send("quit\n")}
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            guard process.isRunning else {return}
            // Give quit/EOF a short grace period, even for a stalled engine.
            DispatchQueue.global().asyncAfter(deadline:.now()+0.25) { [process] in
                if process.isRunning {Darwin.kill(process.processIdentifier,SIGKILL)}
            }
        }

        func search(_ fen:String,pace:TaskPace,until deadline:ContinuousClock.Instant) throws ->String {
            try Task.checkCancellation()
            try send("position fen \(fen)\nisready\n")
            _=try reply("readyok",until:deadline)
            try send("go movetime \(LocalChess.searchMilliseconds(pace))\n")
            let fields=try reply("bestmove",until:deadline)
            guard fields.count==2 || (fields.count==4 && fields[2]=="ponder") else {throw Failure.engine}
            return String(fields[1])
        }

        // Commands fit in one atomic pipe write. Fail closed on a blocked or dead child.
        private func send(_ command:String) throws {
            let fd=input.fileHandleForWriting.fileDescriptor
            let sent=Data(command.utf8).withUnsafeBytes {Darwin.write(fd,$0.baseAddress,$0.count)}
            guard sent==command.utf8.count else {throw Failure.engine}
        }

        private func reply(_ expected:Substring,until deadline:ContinuousClock.Instant) throws ->[Substring] {
            var fd=pollfd(fd:output.fileHandleForReading.fileDescriptor,events:Int16(POLLIN),revents:0)
            var bytes=[UInt8](repeating:0,count:8192),pending=Data(),total=0
            while ContinuousClock.now<deadline {
                try Task.checkCancellation()
                let ready=poll(&fd,1,20)
                if ready==0 || (ready<0 && errno==EINTR) {continue}
                guard ready>0 else {throw Failure.engine}
                let count=Darwin.read(fd.fd,&bytes,bytes.count)
                if count<0 && (errno==EINTR || errno==EAGAIN) {continue}
                total+=count
                guard count>0,total<=131072 else {throw Failure.engine}
                pending.append(contentsOf:bytes.prefix(count))
                while let end=pending.firstIndex(of:10) {
                    let line=String(decoding:pending[..<end],as:UTF8.self)
                    pending.removeSubrange(...end)
                    let fields=line.split(whereSeparator:\.isWhitespace)
                    guard let key=fields.first,["uciok","readyok","bestmove"].contains(key) else {continue}
                    // A stale, duplicated or out-of-order reply poisons this worker.
                    guard key==expected,pending.isEmpty,key=="bestmove" || fields.count==1 else {throw Failure.engine}
                    try Task.checkCancellation()
                    return fields
                }
            }
            throw Failure.engine
        }
    }
}
