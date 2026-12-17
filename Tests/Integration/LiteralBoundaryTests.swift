#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantScreenText
@testable import DesktopAssistant

@MainActor struct LiteralBoundaryTests {
    @Test func extractionAndAuthorizationUseTheSameBoundary() async throws {
        let world=SimulatedDesktop()
        world.bundleID=NativeShortcut.Host.notes.rawValue
        world.snapshotNodes=[.init(path:"focus",role:"AXTextArea",label:"Body",state:"focused",
            bounds:.init(x:-940,y:14,width:500,height:200),
            editor:.init(value:"",selection:.init(location:0,length:0)))]
        let frame=try await world.observe()
        for (goal,expected) in [
            ("Type exactly, Café","Café"),
            ("Type the words, Meet  at  eight","Meet  at  eight"),
            ("Enter this exactly as written, Gate:  09","Gate:  09"),
            ("Insert the following text: ,hello",",hello"),
            ("Type exactly:: Q2",": Q2"),
            ("Type exactly: the words, now","the words, now"),
            ("Type “exactly, Café”","exactly, Café")
        ] {
            let edit=try #require(LocalTextEdit(goal:goal,frame:frame),Comment(rawValue:goal))
            let literal=try #require(edit.explicitLiteral,Comment(rawValue:goal))
            #expect(literal.utf8.elementsEqual(expected.utf8))
        }
        for goal in ["Type exactly","Type exactly,","Type exactly… Hello","Type exactly-ish",
                     "Type the-words hello","Type the  words hello","Type the following text. Hello"] {
            #expect(LocalTextEdit(goal:goal,frame:frame)?.explicitLiteral==nil,Comment(rawValue:goal))
        }
    }
}
#endif
