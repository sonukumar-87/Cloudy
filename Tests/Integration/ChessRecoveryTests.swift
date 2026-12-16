#if SWIFT_PACKAGE
import Testing
@testable import DesktopAssistant

struct ChessRecoveryTests {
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
}
#endif
