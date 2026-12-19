#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct ChessPauseRecoveryTests {
    // Each observation replaces all row numbers. The title can lag a board
    // update, and moving only the black pawn never proves White's move.
    @MainActor private final class Board:WindowSurface {
        enum Frame {case start,unrelated,waiting,lateTitle,reply,won}
        let frames:[Frame]
        var computerGame=true
        var reads=0
        var attempts=[Int]()
        var onRead:((Int)->Void)?
        var onPress:((Int) throws -> Void)?

        init(_ frames:[Frame]) {self.frames=frames}
        func readWindow() async throws -> WindowSample {
            let frame=frames[min(reads,frames.count-1)]
            let offset=reads*100
            reads+=1
            onRead?(reads)
            var squares=[Int:String]()
            for (file,letter) in "abcdefgh".enumerated() {
                for rank in 1...8 {squares[offset+8*file+rank]="\(letter)\(rank)"}
            }
            let moved=frame != .start && frame != .unrelated
            let reply=frame == .reply || frame == .unrelated
            squares[offset+(moved ? 36:34)]=moved ? "White Pawn, e4":"White Pawn, e2"
            squares[offset+(reply ? 37:39)]=reply ? "Black Pawn, e5":"Black Pawn, e7"
            let title=frame == .won ? "White wins!" : frame == .waiting ? "Black to Move":"White to Move"
            let rows=squares.keys.sorted().map {"[#\($0)] AXButton \"\(squares[$0]!)\" (press)"}
            return WindowSample(image:Data(),text:rows.joined(separator:"\n"),size:.zero,squares:squares,
                                chessTurn:computerGame ? ChessTurn("Player - Computer (\(title))"):nil)
        }
        func press(_ index:Int) async throws {
            attempts.append(index)
            try onPress?(attempts.count)
        }
        func set(_ index:Int,value:String) async throws {Issue.record("Unexpected edit")}
        func scroll(_ index:Int,down:Bool) async throws {Issue.record("Unexpected scroll")}
        func close() {}
    }

    private func agent(_ surface:Board)->WindowAgent {
        WindowAgent(target:.init(id:1,pid:2,name:"Board"),surface:surface,provider:"Fixture",
                    profileID:nil,external:false,vision:false,deadline:.seconds(6))
    }
    private let move=#"{"actions":[{"type":"press","index":34},{"type":"press","index":36}]}"#
    private let done=#"{"finish":"done","message":"Black replied."}"#

    private func waitForPause(_ job:WindowAgent) async throws {
        for _ in 0..<200 where job.active && !job.paused {try await Task.sleep(for:.milliseconds(5))}
        try #require(job.paused)
        try await Task.sleep(for:.milliseconds(90))
        try #require(job.active && job.paused)
    }

    @Test(arguments:[false,true])
    func sourceAloneNeverAuthorizesAnotherPress(_ uncertain:Bool) async throws {
        let board=Board([.start]),job=agent(board)
        defer {job.stop()}
        board.onPress={ [weak job] n in
            guard n==1 else {return}
            job?.setPaused(true)
            if uncertain {throw CancellationError()}
        }
        job.run("Play a move") { _,_,_ in
            if job.calls==1 {return move}
            return #"{"actions":[{"type":"press","index":134},{"type":"press","index":135}]}"#
        }
        try await waitForPause(job)
        #expect(board.attempts==[34] && board.reads==1)
        job.setPaused(false)
        await job.waitUntilDone()
        #expect(board.attempts==[34] && board.reads==2 && job.calls==1)
        #expect(job.conclusion == .ask && !job.complete && job.status.contains("e2"))
        #expect(job.steps==0 && job.verifiedMoves==0 && job.lastMove.isEmpty)
    }

    @Test(arguments:[false,true])
    func pausedDestinationWaitsForProofAndAnOpponentReply(_ uncertain:Bool) async throws {
        let board=Board([.start,.start,.lateTitle,.reply]),job=agent(board)
        defer {job.stop()}
        board.onPress={ [weak job] n in
            guard n==2 else {return}
            job?.setPaused(true)
            if uncertain {throw CancellationError()}
        }
        job.run("Play a move and wait for a reply") { input,_,_ in
            if job.calls==1 {return move}
            #expect(input.contains("e2 to e4 verified") && input.contains("Black Pawn, e5"))
            return done
        }
        try await waitForPause(job)
        #expect(board.attempts==[34,36] && board.reads==1 && job.verifiedMoves==0)
        job.setPaused(false)
        await job.waitUntilDone()
        #expect(job.complete && job.steps==2 && job.calls==2 && board.reads==4)
        #expect(job.verifiedMoves==1 && job.lastMove=="e2 → e4")
        #expect(board.attempts==[34,36])
    }

    @Test func pauseDuringVerificationAndAgainDuringRecoveryCountsTerminalMoveOnce() async {
        let board=Board([.start,.won]),job=agent(board)
        board.onRead={ [weak job] n in
            if n==2 || n==3 {job?.setPaused(true);job?.setPaused(false)}
        }
        job.run("Play a move") { _,_,_ in job.calls==1 ? move:done }
        await job.waitUntilDone()
        #expect(job.complete && job.status=="White won." && job.calls==1)
        #expect(job.steps==1 && job.verifiedMoves==1 && job.lastMove=="e2 → e4")
        #expect(board.attempts==[34,36] && board.reads==4)
    }

    @Test func unrelatedChangeCannotClearAnInterruptedMove() async {
        let board=Board([.start,.unrelated]),job=agent(board)
        board.onPress={ [weak job] n in
            if n==2 {job?.setPaused(true);job?.setPaused(false)}
        }
        job.run("Play a move") { _,_,_ in job.calls==1 ? move:done }
        await job.waitUntilDone()
        #expect(!job.complete && job.status==WindowPlanError.noChange.errorDescription)
        #expect(board.attempts==[34,36] && job.calls==1 && board.reads>1)
        #expect(job.verifiedMoves==0 && job.lastMove.isEmpty)
    }

    @Test func pauseAfterVerificationPreservesOpponentWaitDespiteOldTitle() async {
        let board=Board([.start,.waiting,.lateTitle,.lateTitle,.reply]),job=agent(board)
        board.onRead={ [weak job] n in
            if n==3 {job?.setPaused(true);job?.setPaused(false)}
        }
        job.run("Play a move and wait for a reply") { input,_,_ in
            if job.calls==1 {return move}
            #expect(input.contains("Black Pawn, e5"))
            return done
        }
        await job.waitUntilDone()
        #expect(job.complete && job.verifiedMoves==1 && job.calls==2 && job.steps==2)
        #expect(board.attempts==[34,36] && board.reads==5)
    }

    @Test func pauseWhilePlanningAWaitRecoversLateProofWithoutCountingTheStepTwice() async {
        let board=Board([.start,.start,.reply]),job=agent(board)
        board.computerGame=false
        job.run("Play a move") { input,_,_ in
            if job.calls==1 {return move}
            if job.calls==2 {
                job.setPaused(true)
                job.setPaused(false)
                return move
            }
            #expect(input.contains("e2 to e4 verified"))
            return done
        }
        await job.waitUntilDone()
        #expect(job.complete && job.calls==3 && job.steps==2)
        #expect(job.verifiedMoves==1 && job.lastMove=="e2 → e4")
        #expect(board.attempts==[34,36] && board.reads==3)
    }

    @Test func redirectCannotTurnARejectedDestinationIntoACompletedMove() async {
        let board=Board([.start,.won]),job=agent(board)
        board.onPress={ [weak job] n in
            guard n==2 else {return}
            job?.setPaused(true)
            #expect(job?.redirect("Play another move")==true)
            throw WindowWorkspace.Failure.stale
        }
        job.run("Play a move") { _,_,_ in job.calls==1 ? move:done }
        await job.waitUntilDone()
        #expect(!job.complete && job.conclusion == .ask && job.verifiedMoves==0)
        #expect(job.calls==1 && board.attempts==[34,36] && board.reads==2)
    }

    @Test func rejectedSourceMayReplanOnFreshRows() async {
        let board=Board([.start,.start,.won]),job=agent(board)
        board.onPress={ [weak job] n in
            guard n==1 else {return}
            job?.setPaused(true)
            job?.setPaused(false)
            throw WindowWorkspace.Failure.stale
        }
        job.run("Play a move") { input,_,_ in
            if job.calls==1 {return move}
            #expect(input.contains("[#134]"))
            return #"{"actions":[{"type":"press","index":134},{"type":"press","index":136}]}"#
        }
        await job.waitUntilDone()
        #expect(job.complete && job.calls==2 && job.verifiedMoves==1 && job.steps==1)
        #expect(board.attempts==[34,134,136] && board.reads==3)
    }
}
#endif
