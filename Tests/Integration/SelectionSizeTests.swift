#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
import AssistantScreenText
@testable import DesktopAssistant

struct SelectionSizeTests {
    private let larger="Make the selected text larger."
    private let smaller="Make the selected text smaller."

    private func item(_ label:String,parents:[String]=["Format","Font"],key:String?="k",
                      index:Int=2,pid:pid_t=89,checked:Bool=false,enabled:Bool=true)->LiveMenu.Item {
        .init(pid:pid,indices:parents.indices.map{$0+3}+[index],path:parents+[label],
              binding:.init(key,modifiers:3),checked:checked,identity:index,enabled:enabled)
    }

    private func frame(_ size:Double?=12,value:String="🦉Åx tail",selection:NSRange = .init(location:2,length:2),
                       bold:Bool?=true,focus:Int=2,host:NativeShortcut.Host = .textEdit)->AgentFrame {
        let bounds=CGRect(x:0,y:0,width:500,height:300)
        let lease=FocusLease(pid:89,window:1,bounds:bounds,focus:focus)
        let styles=WindowText.Styles(bold:bold,italic:nil,underline:false,pointSize:size)
        let node=WindowText.Node(path:"focus",role:"AXTextArea",label:"",state:"focused",bounds:bounds,
                                 editor:.init(value:value,selection:selection,styles:styles))
        let menus=[item("Bigger"),item("Smaller",key:"j",index:3)]
        return AgentFrame(space:PictureSpace(displayID:1,bounds:bounds,size:bounds.size),time:1,image:Data(),
                          ax:WindowText(lease:lease,nodes:[node],partial:false),app:"Editor",pointer:.zero,
                          menuItems:menus,offeredMenus:Array(menus.reversed()),bundleID:host.rawValue)
    }

    @Test func relativeRequestsResolveTheExactOfferedRow() throws {
        let before=frame()
        for (goal,row) in [(larger,2),(smaller,1),
                           ("Make only the current selection one size bigger",2),
                           ("Make the currently highlighted words a step smaller",1),
                           ("Could you decrease the font size of the selected words by one step?",1),
                           ("Increase the highlighted text size once",2),
                           ("Please make the font for the selection smaller by a single level.",1),
                           ("Enlarge the selected word 1 step",2),("Shrink the highlighted text",1)] {
            let request=try #require(SelectionSize(goal:goal,frame:before),Comment(rawValue:goal))
            #expect(request.lease==before.ax.lease)
            #expect(request.editor==before.ax.nodes.first?.editor)
            #expect(request.menu(in:before)==row,Comment(rawValue:goal))
        }
    }

    @Test func theEntireRequestMustSpecifyOneRelativeEdit() {
        let before=frame()
        for goal in ["Bigger","Make this bigger","Make the text smaller","Increase the selection",
                     "Increase the font size","Enlarge the page one step","Zoom in on the selected text",
                     "Make the selected image bigger","Make the selected text larger or smaller",
                     "Make the selection bigger twice","Make the selection two sizes smaller",
                     "Increase the font size of the selection by one point","Set the selected text to 14 pt",
                     "Make the selection 10% bigger","Make the selection one step bigger once",
                     "Make the selected text larger again","Make the selection bigger and italic",
                     "Make everything except the selection bigger","Don't make the selection bigger",
                     "I said make the selection bigger","Make the selection bigger?",
                     "What would make the selection bigger?","Make the “selection” larger",
                     "Make bigger the selection","Make the selection smaller\nthen copy it"] {
            #expect(SelectionSize(goal:goal,frame:before)==nil,Comment(rawValue:goal))
        }
    }

    @Test func requiresAProvenSelectionInASupportedEditor() {
        for before in [frame(nil),frame(0),frame(-12),frame(.infinity),frame(.nan),
                       frame(selection:.init(location:2,length:0)),frame(focus:0),frame(host:.safari)] {
            #expect(SelectionSize(goal:larger,frame:before)==nil)
        }
    }

    @Test func missingProofStillIdentifiesOnlyAnExplicitEditorResize() {
        var incomplete=frame(nil)
        incomplete.menuComplete=false
        #expect(SelectionSize.recognizes(larger,in:incomplete))
        #expect(SelectionSize(goal:larger,frame:incomplete)==nil)
        #expect(!SelectionSize.recognizes(larger,in:frame(host:.safari)))
        #expect(!SelectionSize.recognizes("Make the page larger",in:incomplete))
        #expect(!SelectionSize.recognizes("Make the selection smaller twice",in:incomplete))
    }

    @Test func requiresOneCurrentEnabledPathAndNoShortcutCollision() throws {
        var before=frame()
        let request=try #require(SelectionSize(goal:larger,frame:before))
        let bigger=item("Bigger")
        before.menuComplete=false
        #expect(request.menu(in:before)==nil)
        before.menuComplete=true
        for invalid in [item("Bigger",parents:["View"]),item("Bigger",parents:["Format"]),
                        item("Bigger",parents:["Format","Font","Size"]),item("Bigger…"),item("Make Bigger"),
                        item("Bigger",pid:90),item("Bigger",checked:true),item("Bigger",enabled:false)] {
            before.menuItems=[invalid]
            before.offeredMenus=[invalid]
            #expect(request.menu(in:before)==nil)
        }
        before.offeredMenus=[bigger]
        for catalog in [[],[bigger,bigger],[bigger,item("Bigger",index:3)],
                        [bigger,item("Other",index:4)],[item("Bigger",index:5)]] {
            before.menuItems=catalog
            #expect(request.menu(in:before)==nil)
        }
        before.menuItems=[bigger]
        before.offeredMenus=[]
        #expect(request.menu(in:before)==nil)
        before.offeredMenus=[bigger,bigger]
        #expect(request.menu(in:before)==nil)
        before.offeredMenus=Array(repeating:item("Other"),count:16)+[bigger]
        #expect(request.menu(in:before)==nil)
        before.offeredMenus=[bigger]
        #expect(request.menu(in:before)==1)
    }

    @Test func aMenuWithoutAKeyNeedsNoGuessedShortcut() throws {
        var before=frame()
        let action=item("Bigger",key:nil)
        before.menuItems=[action]
        before.offeredMenus=[action]
        let request=try #require(SelectionSize(goal:larger,frame:before))
        #expect(request.menu(in:before)==1)
    }

    @Test func onlyReadbackCanRepeatAndItMustProveTheDirection() throws {
        let before=frame()
        for (goal,expected,wrong) in [(larger,12.5,10.0),(smaller,10.0,12.5)] {
            let request=try #require(SelectionSize(goal:goal,frame:before))
            let copy=request
            #expect(request.menu(in:before) != nil)
            #expect(!request.confirmed(in:before))
            #expect(copy.menu(in:before)==nil)
            #expect(!request.confirmed(in:frame(wrong)))
            #expect(!request.confirmed(in:frame(nil)))
            #expect(request.confirmed(in:frame(expected)))
            #expect(request.menu(in:frame(expected))==nil)
        }
    }

    @Test func rechecksTheLeaseSelectionBytesAndOtherTraits() throws {
        let before=frame()
        let request=try #require(SelectionSize(goal:larger,frame:before))
        for size in [12.0,13.0] {
            for changed in [frame(size,value:"🦉Åx edit"),frame(size,value:"🦉\u{212B}x tail"),
                            frame(size,selection:.init(location:5,length:2)),
                            frame(size,selection:.init(location:2,length:0)),
                            frame(size,bold:false),frame(size,bold:nil),
                            frame(size,focus:3),frame(size,host:.notes)] {
                #expect(request.menu(in:changed)==nil)
                #expect(!request.confirmed(in:changed))
            }
        }
        #expect(request.menu(in:frame(13))==nil)
        #expect(request.menu(in:before)==2)
    }
}
#endif
