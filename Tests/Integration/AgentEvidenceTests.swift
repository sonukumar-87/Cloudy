#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantScreenText
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct AgentEvidenceTests {
    private func frame(_ source:AgentFrame,nodes:[WindowText.Node],partial:Bool=false)->AgentFrame {
        AgentFrame(space:source.space,time:source.time,image:source.image,
                   ax:WindowText(lease:source.ax.lease,nodes:nodes,partial:partial),
                   app:source.app,pointer:source.pointer)
    }

    @Test func selectedControlWithMultipleStatesNeedsNoModelTurn() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.label="Blue"
            world.state="focused,selected,AXPress"
            let loop=AgentLoop(world:world,store:store,limit:1){_,_,emit in
                emit("finish [blocked] Unexpected turn\n",0)
                return nil
            }
            let result=try await loop.run("Choose Blue 1",spoken:false)
            #expect(result.completed && result.calls==0 && result.answer=="Already selected.")
            #expect(world.frames==1 && world.performed.isEmpty)
        }
    }

    @Test func localSelectionRequiresAnUnambiguousCompleteEnabledMatch() async throws {
        let world=SimulatedDesktop()
        world.fixedLabel="Blue"
        world.state="selected,AXPress"
        let original=try await world.observe()
        let node=original.ax.nodes[0]
        func selected(_ request:String,_ frame:AgentFrame)->Bool {
            AgentLoop.selectedGoal(request,frame:frame,verification:nil) != nil
        }
        #expect(selected("Please switch to Blue",original))
        for label in ["Tabs","Next tab","Tab 3"] {
            world.fixedLabel=label
            let tabs=try await world.observe()
            #expect(!selected("Switch to "+label,tabs))
        }
        world.fixedLabel="Blue"
        for request in ["Choose Blue and open it","Choose Blue then print","Do not choose Blue",
                        "Choose Blue. Select Blue","Choose Blue in A","Choose Blue twice"] {
            #expect(!selected(request,original),Comment(rawValue:request))
        }
        #expect(!selected("Choose Blue",frame(original,nodes:[node],partial:true)))
        let other=WindowText.Node(path:"1.3",role:node.role,label:"Blue",state:"AXPress",bounds:node.bounds)
        #expect(!selected("Choose Blue",frame(original,nodes:[node,other])))
        let titled=WindowText.Node(path:"1.3",role:node.role,label:"The Blue",state:"AXPress",bounds:node.bounds)
        #expect(!selected("Choose the Blue",frame(original,nodes:[node,titled])))
        for state in ["disabled,selected,AXPress","unselected,AXPress","focused,AXPress","selectedItem"] {
            world.state=state
            let next=try await world.observe()
            #expect(!selected("Choose Blue",next),Comment(rawValue:state))
        }
    }

    @Test func untargetedHashesBelongToExactlyOneObservation() async throws {
        let world=SimulatedDesktop()
        world.fixedLabel="Panel"
        world.state="AXPress"
        world.tickingClock=true
        let first=try await world.observe()
        let next=try await world.observe()
        let pixelsOnly=frame(next,nodes:first.ax.nodes)
        let rowsOnly=frame(first,nodes:next.ax.nodes)
        let commands=try CommandParser.parse("press a\npress right\npress #1",size:first.space.size,pointer:first.pointer)
        let cases:[(AgentFrame,AgentEvidence.Finding)] = [
            (first,.unchanged),(first,.unchanged),(pixelsOnly,.changed),(rowsOnly,.changed)
        ]
        for (current,finding) in cases {
            var observation=AgentEvidence.Observation(current)
            #expect(observation.untargeted == nil)
            for key in commands.prefix(2) {
                let result=AgentEvidence(command:key,observation:&observation)
                let evidence=try #require(result)
                #expect(observation.untargeted != nil)
                #expect(evidence.compare(to:current) == .unchanged)
                #expect(evidence.compare(to:first) == finding)
            }
            // A whole-frame digest must never stand in for target-specific AX evidence.
            let result=AgentEvidence(command:commands[2],observation:&observation,goal:"Open the panel")
            let button=try #require(result)
            #expect(button.compare(to:next) == .unchanged)
            #expect(button.compare(to:first) == .unchanged)
        }
        var targeted=AgentEvidence.Observation(first)
        _=AgentEvidence(command:commands[2],observation:&targeted,goal:"Open the panel")
        #expect(targeted.untargeted == nil)
    }

    @Test func deliveredButtonPressCannotReplayOnTheSameUnchangedTarget() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.unchanged=true
            world.fixedLabel="Panel"
            world.state="AXPress"
            var calls=0
            let loop=AgentLoop(world:world,store:store,limit:3){_,_,emit in
                calls+=1
                emit(calls<=2 ? "press #1\n":"finish [blocked] Unexpected third turn\n",0)
                return nil
            }
            let result=try await loop.run("Open the panel",spoken:false)
            #expect(result.outcome == .blocked && result.calls==2)
            #expect(world.performed.count==1 && world.frames==3)
        }
    }

    @Test func aButtonReceiptFollowsItsPathAndExpiresOnVisibleChange() async throws {
        let world=SimulatedDesktop()
        world.fixedLabel="Panel"
        world.state="AXPress"
        let first=try await world.observe()
        let node=first.ax.nodes[0]
        let other=WindowText.Node(path:"1.3",role:node.role,label:node.label,state:node.state,bounds:node.bounds)
        let heading=WindowText.Node(path:"1.1",role:"AXStaticText",label:"Heading",state:"",bounds:node.bounds)
        let before=frame(first,nodes:[node,other])
        let renumbered=frame(first,nodes:[heading,node,other])
        let commands=try CommandParser.parse("press #1\npress #2\npress #3\npress a\nclick left 2\ndrag 90,30",
                                            size:first.space.size,pointer:first.pointer)
        let goal="Open the panel"
        var evidence=try #require(AgentEvidence(command:commands[0],frame:before,goal:goal))
        #expect(evidence.observe(renumbered) == .unchanged)
        #expect(evidence.repeatsObservedButton(commands[1],frame:renumbered,goal:goal))
        #expect(!evidence.repeatsObservedButton(commands[1],frame:renumbered,goal:"Open the panel again"))
        for command in commands where command.line != 2 {
            #expect(!evidence.repeatsObservedButton(command,frame:renumbered,goal:goal))
        }
        for different in [frame(first,nodes:[other,node]),frame(first,nodes:before.ax.nodes,partial:true)] {
            var copy=evidence
            _=copy.observe(different)
            _=copy.observe(before)
            #expect(!copy.repeatsObservedButton(commands[0],frame:before,goal:goal))
        }
        // Even if AX shows no effect, a changed picture invalidates replay
        // suppression. Returning to the old picture must not re-arm it.
        let changed=try await world.observe()
        let changedPixels=frame(changed,nodes:[node,other])
        #expect(evidence.observe(changedPixels) == .unchanged)
        #expect(evidence.observe(before) == .unchanged)
        #expect(!evidence.repeatsObservedButton(commands[0],frame:before,goal:goal))
    }

    @Test func aSinglePlacementCanFinishFromANewPictureWithoutAnotherPaidTurn() async throws {
        try await AgentLoopTests().usingStore {store in
            for split in 1...33 {
                let world=SimulatedDesktop()
                world.workArea = .init(x:-1000,y:0,width:1000,height:800)
                let loop=AgentLoop(world:world,store:store,limit:1){_,_,emit in
                    let plan="window right\nfinish [verify]\n"
                    emit(String(plan.prefix(split)),0)
                    world.windowBounds = .init(x:-500,y:0,width:500,height:800)
                    emit(String(plan.dropFirst(split)),0)
                    return nil
                }
                let result=try await loop.run("Move this to the right half",spoken:true)
                #expect(result.completed && result.answer=="Window positioned")
                #expect(result.steps==1 && result.calls==1 && world.frames==2)
                #expect(world.performed.count==1)
            }
        }
    }

    @Test func aVerificationDeclarationNeverCompletesAnUnobservedOrDifferentGoal() async throws {
        try await AgentLoopTests().usingStore {store in
            // An extra line after finish in the same received chunk makes
            // the entire chunk invalid before it can post even one action.
            for (reply,expected) in [("window left\nfinish [verify]\n",1),("window left\nclick\nfinish [verify]\n",1),
                          ("window left\nfinish [verify]\nclick\n",0),("window left\nfinish [verify] take my word for it\n",1)] {
                let world=SimulatedDesktop()
                world.workArea = .init(x:-1000,y:0,width:1000,height:800)
                var dispatched=0
                let loop=AgentLoop(world:world,store:store){_,_,emit in
                    dispatched+=1
                    if dispatched==1 {
                        if !AgentEvidence.requestsVerification(reply) {
                            world.windowBounds = .init(x:-1000,y:0,width:500,height:800)
                        }
                        emit(reply,0)
                    } else {emit("finish [blocked] Other condition unresolved",0)}
                    return nil
                }
                let result=try await loop.run("Fit the window on the left",spoken:true)
                #expect(!result.completed && result.calls==2 && world.performed.count==expected,Comment(rawValue:reply))
            }
        }
    }

    @Test func aVerifiedPlacementAloneCannotCompleteADifferentOrCompoundGoal() async throws {
        try await AgentLoopTests().usingStore {store in
            for goal in ["Put this on the right half","Move left and open the panel",
                         "Put the window on the left. Open the panel","Do not move this left"] {
                let world=SimulatedDesktop()
                world.workArea = .init(x:-1000,y:0,width:1000,height:800)
                let loop=AgentLoop(world:world,store:store,limit:2){_,_,emit in
                    if world.frames==1 {
                        world.windowBounds = .init(x:-1000,y:0,width:500,height:800)
                        emit("window left\nfinish [verify]\n",0)
                    } else {emit("finish [done] All done\n",0)}
                    return nil
                }
                let result=try await loop.run(goal,spoken:false)
                #expect(result.outcome == .blocked && result.calls==2,Comment(rawValue:goal))
                #expect(world.performed.count==1 && world.frames==2)
            }
        }
    }

    @Test func intermediatePlacementReusesItsFreshObservationAndContinues() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.workArea = .init(x:-1000,y:0,width:1000,height:800)
            let loop=AgentLoop(world:world,store:store,limit:3){_,input,emit in
                switch world.frames {
                case 1:
                    world.windowBounds = .init(x:-1000,y:0,width:500,height:800)
                    emit("window left\nfinish [verify]\n",0)
                case 2:
                    #expect(input.text.contains("intermediate action"))
                    emit("press #1\n",0)
                default:emit("finish [done] Panel open\n",0)
                }
                return nil
            }
            let result=try await loop.run("Move left then open the panel",spoken:false)
            #expect(result.completed && result.calls==3 && result.answer=="Panel open")
            #expect(world.performed.map(\.kind) == [.hotkey,.press])
        }
    }

    @Test func unrelatedClockAndPixelChangesCannotVerifyAnUnchangedButton() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.unchanged=true
            world.tickingClock=true
            let loop=AgentLoop(world:world,store:store,limit:2){_,_,emit in
                emit(world.frames==1 ? "press #1\n":"finish [done] Open\n",0)
                return nil
            }
            let result=try await loop.run("Open the panel",spoken:false)
            #expect(result.outcome == .blocked && result.calls==2)
            #expect(world.frames==3 && world.performed.count==1)
        }
    }

    @Test func watchTheRequestedCheckmarkEvenWhenUnrelatedPixelsChange() async throws {
        try await AgentLoopTests().usingStore {store in
            for settles in [true,false] {
                let world=SimulatedDesktop()
                world.unchanged=true
                world.tickingClock=true
                world.beforeObservation={desktop in
                    desktop.catalog=[LiveMenu.Item(pid:89,indices:[3,1],path:["View","Grid"],binding:nil,
                        checked:settles && desktop.frames>=3,identity:12,enabled:true)]
                }
                let loop=AgentLoop(world:world,store:store,limit:2){_,_,emit in
                    emit(world.frames==1 ? "menu #1\nfinish [verify]\n":"finish [done] Grid on\n",0)
                    return nil
                }
                let result=try await loop.run("Show grid",spoken:false)
                #expect(world.frames==3 && world.performed.count==1)
                #expect(result.completed==settles && result.calls==(settles ? 1:2))
            }
        }
    }

    @Test func isolatedMenuCanVerifyLocallyButOnlyAnExactCheckedPathCounts() async throws {
        try await AgentLoopTests().usingStore {store in
            _=store.set("localFast","1")
            let world=SimulatedDesktop()
            let item=LiveMenu.Item(pid:89,indices:[3,2,2],path:["View","Canvas","Snap Shapes"],binding:nil,
                                   checked:false,identity:783,enabled:true)
            world.catalog=[item]
            world.afterCommand={ _,world in
                world.catalog=[LiveMenu.Item(pid:89,indices:item.indices,path:item.path,binding:nil,
                                            checked:true,identity:783,enabled:true)]
            }
            let loop=AgentLoop(world:world,store:store){_,_,_ in throw CredentialIssue.missing}
            let result=try await loop.run("Cloudy, please snap shapes",spoken:true)
            #expect(result.completed && result.calls==0 && result.answer=="Turned on")
            #expect(world.performed.count==1 && world.frames==2)
            #expect(LiveMenu.direct("Snap Shapes",catalog:world.catalog,offered:world.catalog,pid:89)==nil)
            #expect(LiveMenu.direct("Snap Shapes",catalog:[item,item],offered:[item],pid:89)==nil)
            #expect(LiveMenu.direct("Snap Shapes and copy",catalog:[item],offered:[item],pid:89)==nil)
            #expect(LiveMenu.direct("Do not snap shapes",catalog:[item],offered:[item],pid:89)==nil)
        }
    }

    @Test func falseSuccessIsRejectedForUnmovedAndSubstitutedWindows() async throws {
        try await AgentLoopTests().usingStore {store in
            for changedWindow in [false,true] {
                let world=SimulatedDesktop()
                world.workArea = .init(x:-1000,y:0,width:1000,height:800)
                let loop=AgentLoop(world:world,store:store){_,input,emit in
                    if world.frames==1 {
                        if changedWindow {
                            world.windowBounds = .init(x:-500,y:0,width:500,height:800)
                            world.windowID=2
                        }
                        emit("window right\n",0)
                    } else {
                        #expect(input.text.contains(changedWindow ? "different window" : "different bounds"))
                        emit("finish [done] Verified",0)
                    }
                    return nil
                }
                let result=try await loop.run("Put this window on the right half",spoken:true)
                #expect(!result.completed && result.outcome == .blocked)
                #expect(result.answer != "Verified" && world.performed.count==1 && result.calls==2)
            }
        }
    }
    @Test func noVisibleEffectCannotBeConvertedToSuccessByAModelClaim() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.unchanged=true
            let loop=AgentLoop(world:world,store:store){_,input,emit in
                if world.frames==1 {emit("press #1\n",0)}
                else {
                    #expect(input.text.contains("No change in the picture"))
                    emit("finish [done] Open",0)
                }
                return nil
            }
            let result=try await loop.run("Open the panel",spoken:false)
            #expect(world.frames==3 && result.calls==2 && world.performed.count==1)
            #expect(!result.completed && result.answer.contains("couldn’t verify"))
        }
    }
    @Test func aRepeatedMenuActionIsNotReplayedWhenNothingChanged() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            world.catalog=[LiveMenu.Item(pid:89,indices:[3,1],path:["Arrange","Group Objects"],binding:nil,checked:false,identity:99,enabled:true)]
            world.unchanged=true
            var calls=0
            let loop=AgentLoop(world:world,store:store){_,_,emit in
                calls+=1
                emit(calls<3 ? "menu #1\n" : "finish [blocked] Selection did not change.",0)
                return nil
            }
            let result=try await loop.run("Group the objects",spoken:true)
            #expect(!result.completed && result.calls==3 && world.performed.count==1)
            #expect(result.answer=="Selection did not change.")
        }
    }
    @Test func oneRecoveryWithoutAnActionAndNoExtraStepCharge() async throws {
        try await AgentLoopTests().usingStore {store in
            let world=SimulatedDesktop()
            let loop=AgentLoop(world:world,store:store,limit:2){_,input,emit in
                switch world.frames {
                case 1:emit("finish [done] Already fixed",0)
                case 2:
                    #expect(input.text.contains("No action ran"))
                    emit("press #1\n",0)
                default:emit("finish [done] Now open",0)
                }
                return nil
            }
            let result=try await loop.run("Please fix it",spoken:true)
            #expect(result.answer=="Now open" && result.completed)
            #expect(result.calls==3 && result.steps==2 && world.performed.count==1)
        }
    }
    @Test func genuineQuestionsAndAlreadySatisfiedGoalsRequireNoAction() async throws {
        try await AgentLoopTests().usingStore {store in
            for (marker,answer,completed) in [("[already]","Left half",true),("[answer]","Here is the total",true),
                                               ("[ask]","Which side?",false),("[blocked]","The app is closed",false)] {
                let world=SimulatedDesktop()
                let loop=AgentLoop(world:world,store:store){_,_,emit in
                    emit("finish "+marker+" "+answer,0)
                    return nil
                }
                let result=try await loop.run("Check this window",spoken:true)
                #expect(result.completed==completed && result.answer==answer)
                #expect(world.frames==1 && world.performed.isEmpty)
            }
        }
    }
    @Test func aLongCorrectionKeepsItsEndAndDoesNotDropUnicode() {
        let words=String(repeating:"यह वाक्य परीक्षण के लिए है। ",count:75)+"Keep only the existing document."
        var cp=AgentLoop.Checkpoint()
        cp.append(words)
        #expect(cp.goal("Edit").hasSuffix(words))
        let snippet=AgentContext.excerpt(words,bytes:410)
        #expect(snippet.hasPrefix("यह") && snippet.hasSuffix("Keep only the existing document."))
        #expect(snippet.utf8.count<=410 && !snippet.contains("\u{fffd}"))
    }
    @Test func geometryAcrossScreenSizesOriginsInsetsAndStartingPositions() async throws {
        var tested=0
        for size in [CGSize(width:1728,height:1117),CGSize(width:1440,height:900),CGSize(width:1921,height:1081),
                     CGSize(width:3024,height:1964),CGSize(width:1080,height:1920)] {
            for origin in [CGPoint.zero,CGPoint(x:-1921,y:-170),CGPoint(x:90,y:-1950),CGPoint(x:1440,y:101)] {
                for inset in [CGPoint(x:0,y:33),CGPoint(x:64,y:26),CGPoint(x:0,y:79)] {
                    let area=CGRect(x:origin.x+inset.x,y:origin.y+inset.y,width:size.width-inset.x,height:size.height-inset.y)
                    for initial in [area,area.insetBy(dx:203,dy:111),CGRect(x:area.midX-174,y:area.maxY-400,width:630,height:380)] {
                        for mode in WindowPlacement.allCases {
                            var box=initial
                            var writes=0
                            let expected=try #require(WindowPlacement.target(mode,in:area,current:initial))
                            let result=try await mode.place(in:area,current:box,write:{change,before in
                                guard box==before else {throw AgentFailure.stale}
                                writes+=1
                                switch change {
                                case .move(let p):box.origin=p
                                case .resize(let size):box.size=size
                                }
                                return .success
                            },read:{box},wait:{_ in})
                            #expect(box==expected && area.contains(box) && result.contains("verified") && writes<=3)
                            let second=try await mode.place(in:area,current:box,write:{_,_ in
                                Issue.record("Already placed window received another write")
                                return .failure
                            },read:{box},wait:{_ in})
                            #expect(second==result)
                            tested+=1
                        }
                    }
                }
            }
        }
        #expect(tested==1800)
    }
}
#endif
