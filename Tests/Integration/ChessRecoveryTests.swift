#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

struct ChessRecoveryTests {
    @Test func firstInstallCanSkipChessWithoutAdvertisingAFailedDownload() {
        typealias Download = LocalModelInstallation.Download
        #expect(Download.both.choices == [.qwen, .both])
        #expect(Download.qwen.choices == [.qwen])
        #expect(Download.stockfish.choices == [.stockfish])
        #expect(Download.both.choices.first?.arguments == ["--download"])
        var setup = LocalModelInstallation.downloading(.qwen)
        let warm = setup.finish(exitStatus: 0, qwen: true, stockfish: false)
        #expect(warm && setup == .idle)
        #expect(setup.next(qwen: true, stockfish: false) == .stockfish)
        #expect(!setup.title(for: .stockfish).contains("Retry"))
    }

    @Test func optingOutOfChessDoesNotMakeFailedQwenUsable() {
        var setup = LocalModelInstallation.downloading(.qwen)
        let warm = setup.finish(exitStatus: 1, qwen: true, stockfish: false)
        #expect(!warm && setup == .unverified(.qwen))
        #expect(setup.next(qwen: true, stockfish: false) == .qwen)
    }

    @Test(arguments: [Int32(0), Int32(1)])
    func missingEngineKeepsQwenAndRequiresAnExplicitRetry(_ exitStatus: Int32) {
        var setup = LocalModelInstallation.idle
        #expect(setup.next(qwen: false, stockfish: false)?.arguments == ["--download", "--with-stockfish"])
        setup = .downloading(.both)
        #expect(setup.installingQwen)
        #expect(setup.next(qwen: true, stockfish: false) == nil)

        let warmQwen = setup.finish(exitStatus: exitStatus, qwen: true, stockfish: false)
        #expect(warmQwen)
        #expect(setup.active == nil)
        #expect(setup == .missing(.stockfish))
        #expect(setup.next(qwen: true, stockfish: false)?.arguments == ["--download", "--stockfish-only"])
        #expect(setup.next(qwen: true, stockfish: true) == nil)

        setup = .downloading(.stockfish)
        #expect(!setup.installingQwen)
        #expect(setup.next(qwen: true, stockfish: false) == nil)
        let restartQwen = setup.finish(exitStatus: 0, qwen: true, stockfish: true)
        #expect(!restartQwen)
        #expect(setup == .installedStockfish)
        #expect(setup.next(qwen: true, stockfish: true) == nil)
    }

    @Test func existingQwenCanRecoverAfterRelaunchAndFailedVerification() {
        var setup = LocalModelInstallation.idle
        #expect(setup.next(qwen: true, stockfish: false) == .stockfish)
        setup = .downloading(.stockfish)
        let restartQwen = setup.finish(exitStatus: 1, qwen: true, stockfish: true)
        #expect(!restartQwen)
        #expect(setup == .unverified(.stockfish))
        #expect(setup.next(qwen: true, stockfish: true) == .stockfish)
    }

    @Test func failedInstallerLaunchAndMissingQwenNeverStartTheServer() {
        var setup = LocalModelInstallation.downloading(.both)
        let started = setup.finish(exitStatus: nil, qwen: false, stockfish: false)
        #expect(!started)
        #expect(setup == .failedToStart)
        #expect(setup.next(qwen: false, stockfish: false) == .both)
        setup = .downloading(.both)
        let warmQwen = setup.finish(exitStatus: 1, qwen: false, stockfish: true)
        #expect(!warmQwen)
        #expect(setup.next(qwen: false, stockfish: true)?.arguments == ["--download"])
    }

    @Test func onlyAConfirmedCombinedInstallReportsSuccess() {
        var setup = LocalModelInstallation.downloading(.both)
        let warmAfterFailure = setup.finish(exitStatus: 1, qwen: true, stockfish: true)
        #expect(!warmAfterFailure)
        #expect(setup == .unverified(.both))
        setup = .downloading(.both)
        let warmQwen = setup.finish(exitStatus: 0, qwen: true, stockfish: true)
        #expect(warmQwen)
        #expect(setup.next(qwen: true, stockfish: true) == nil)
    }

    // The rook checks down the file. The black king covers the diagonal
    // escape, leaving only a1-b1 (or h1-g1 on the mirrored board).
    private func forcedMove(mirrored: Bool = false) -> WindowSample {
        let pieces = mirrored
            ? ["h1":"White King", "f3":"Black King", "h8":"Black Rook"]
            : ["a1":"White King", "c3":"Black King", "a8":"Black Rook"]
        var squares = [Int:String]()
        for (column, file) in "abcdefgh".enumerated() {
            for rank in 1...8 {
                let key = "\(file)\(rank)"
                squares[(mirrored ? 100 : 0) + column*8 + rank] = (pieces[key].map { $0 + ", " } ?? "") + key
            }
        }
        return WindowSample(image: Data(), text: "", size: .zero, squares: squares,
                            chessTurn: ChessTurn("Player - Computer (White to Move)"))
    }

    @Test func unverifiedEngineNeverStarts() async throws {
        let game = LocalChess(engineURL: URL(fileURLWithPath: "/usr/bin/true"))
        do {
            _ = try await game.plan(forcedMove())
            Issue.record("Accepted a different executable")
        } catch LocalChess.Failure.unavailable {}
        #expect(await game.enginePID == nil)
    }

    private static let stockfish = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Build/LocalModels/Stockfish-19/stockfish-macos-universal")

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: stockfish.path)))
    func verifiedEngineReusesOnlyTheProcessAndExpiresWhileGameIsRetained() async throws {
        let game = LocalChess(engineURL: Self.stockfish, idleTimeout: .milliseconds(500))
        let first = try await game.plan(forcedMove(), pace: .faster)
        let pid = try #require(await game.enginePID)
        #expect(first == #"{"actions":[{"type":"press","index":1},{"type":"press","index":9}]}"#)
        let second = try await game.plan(forcedMove(mirrored: true))
        #expect(await game.enginePID == pid)
        #expect(second == #"{"actions":[{"type":"press","index":157},{"type":"press","index":149}]}"#)
        let deadline = ContinuousClock.now + .seconds(3)
        while kill(pid, 0) == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await game.enginePID == nil)
        let exited = kill(pid, 0) == -1 && errno == ESRCH
        #expect(exited)
        let restarted = try await game.plan(forcedMove(), pace: .faster)
        #expect(restarted == first)
        #expect(await game.enginePID != nil)
    }

    // Test the transport independently of the installed model and the hash gate.
    private func fixture(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", """
            while IFS= read -r cmd; do
                case "$cmd" in
                    uci) echo uciok ;;
                    quit) exit 0 ;;
                    \(script)
                esac
            done
            """]
        return process
    }

    @Test func staleBestmoveCannotSatisfyTheNextPosition() throws {
        let process = fixture("""
            isready) if [ -n "$played" ]; then echo 'bestmove a1b1'; fi; echo readyok ;;
            'go movetime 60') played=yes; echo 'bestmove a1b1 ponder c3c4' ;;
            'go movetime 140') echo 'bestmove h1g1' ;;
            """)
        let deadline = ContinuousClock.now + .seconds(2)
        let worker = try LocalChess.UCIWorker(process, until: deadline)
        let first = try worker.search("r7/8/8/8/8/2k5/8/K7 w - - 0 1", pace: .faster, until: deadline)
        #expect(first == "a1b1")
        #expect(throws: LocalChess.Failure.engine) {
            try worker.search("7r/8/8/8/8/5k2/8/7K w - - 0 1", pace: .normal, until: deadline)
        }
    }

    @Test(arguments: [false, true])
    func silentSearchIsBoundedAndReapsItsChild(cancel: Bool) async throws {
        let process = fixture("isready) echo readyok ;;")
        let search = Task.detached {
            let worker = try LocalChess.UCIWorker(process, until: .now + .seconds(2))
            return try worker.search("r7/8/8/8/8/2k5/8/K7 w - - 0 1", pace: .slower,
                                     until: .now + (cancel ? .seconds(4) : .milliseconds(100)))
        }
        if cancel {
            try await Task.sleep(for: .milliseconds(80))
            search.cancel()
        }
        let start = ContinuousClock.now
        do {
            _ = try await search.value
            Issue.record("A silent engine produced a move")
        } catch is CancellationError where cancel {
        } catch LocalChess.Failure.engine where !cancel {}
        #expect(ContinuousClock.now - start < .seconds(2))
        while process.isRunning && ContinuousClock.now - start < .seconds(3) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!process.isRunning)
    }
}
#endif
