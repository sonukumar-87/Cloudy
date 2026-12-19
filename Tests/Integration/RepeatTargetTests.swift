#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
import AssistantControl
import AssistantScreenText
@testable import DesktopAssistant

@MainActor struct RepeatTargetTests {
    private final class Surface:FocusedAgentWorld {
        let sim=SimulatedDesktop()
        var focus=2,window=1
        var move="none"
        var focusedControl:FocusLease {
            FocusLease(pid:89,window:window,bounds:CGRect(x:-1000,y:0,width:1000,height:800),focus:focus)
        }
        func observe() async throws -> AgentFrame {
            let f=try await sim.observe()
            if sim.frames==2 {
                if move=="focus" {focus=3}
                if move=="window" {window=2}
            }
            return AgentFrame(space:f.space,time:f.time,image:f.image,
                             ax:WindowText(lease:focusedControl,nodes:f.ax.nodes,partial:false),
                             app:f.app,pointer:f.pointer)
        }
        var interrupted:Bool {false}
        func validate(_ frame:AgentFrame) throws {
            guard frame.ax.lease==focusedControl else {throw AgentFailure.stale}
        }
        func execute(_ command:DesktopCommand,on frame:AgentFrame) async throws -> String {
            Issue.record("No input expected");throw AgentFailure.cancelled
        }
        func review(_ commands:[DesktopCommand],on frame:AgentFrame) async throws {throw AgentFailure.cancelled}
        func release() {}
    }

    @Test func expiredRepeatMustNotBindAnotherQueuedRepeatToNewFocus() async {
        for change in ["none","window","focus"] {
            let store=SettingsStore(defaults:PlannerMemoryDefaults())
            for option in ["effectSound","spokenStatus","localFast"] {_=store.set(option,"0")}
            let world=Surface()
            world.move=change
            var dispatches=0
            let session=ComposerSession(respond:{ _,_,emit in
                dispatches+=1
                emit("finish [answer] Clear\n",0)
                return nil
            })
            session.injectedWorld=world
            session.canRecord={true}
            session.draft="Describe the receipt"
            session.send(store)
            await session.waitForTask()
            session.receiveSpokenTurn("Again",store:store,turn:1)
            session.receiveSpokenTurn("Again",store:store,turn:2)
            #expect(session.queuedSpeech==["Again"])
            await session.waitForTask()
            #expect(dispatches==(change=="none" ? 3:1))
            #expect(session.queuedSpeech.isEmpty && !session.busy)
        }
    }
}
#endif
