#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

struct LocalChessIntakeTests {
    @Test(arguments: [
        "Play chess",
        "Cloudy, could you please play chess for me?",
        "Play chess for me please",
        "Play chess for me and win the match",
        "Play chess and win it for me, thanks",
        "Play chess in the background for me and try to win",
        "Play chess for me while I keep working",
        "Play chess and win the game in background",
        "Play chess and win for me while I work",
        "Play chess while I work until you win",
        "Play chess in the background to win"
    ])
    func simpleRequestsReachTheLocalGame(_ text:String) throws {
        let chess=URL(fileURLWithPath:"/fixture/Chess.app")
        #expect(VoiceIntent.check(text) == .task(text))
        let request=try #require(WindowDispatch(text,lookup: { $0=="chess" ? chess:nil }))
        #expect(request.game == chess)
        #expect(LocalChess.supports(text))
    }

    @Test(arguments: [
        "Play checkers for me", "Play chess960 for me", "Play a new game of chess",
        "Play chess for me and start a new game", "Play chess for me as black",
        "Play chess online", "Play chess for me on chess.com", "Play chess against my friend",
        "Play chess with me", "Play chess for money", "Play chess for me in a rated game",
        "Play chess in Safari for me", "Play chess for me using another engine",
        "Play chess for me and lose", "Play chess and win without castling",
        "Play chess for me and close it", "Play chess and open a new tab",
        "Don't play chess for me", "She said play chess for me", "Type play chess for me",
        "Play chess for", "Play chess for me for me", "Play chess and win to win",
        "Play chess in the background while I work"
    ])
    func rejectsOtherGamesAndUnconsumedInstructions(_ text:String) {
        #expect(!LocalChess.supports(text))
    }

    @Test(arguments: ["Open Chess", "Close Chess", "Quit Chess", "Stop playing chess",
                      "Pause", "Resume", "Play faster", "Open a new tab"])
    func controlsStayOutsideTheLocalGame(_ text:String) {
        #expect(!LocalChess.supports(text))
    }
}
#endif
