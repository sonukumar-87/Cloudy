#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

struct InstantMenuSafetyTests {
    private func row(_ title:String, _ key:String?="k", mods:Int=0, parent:String="File",
                     pid:pid_t=42, index:Int=1, enabled:Bool=true, checked:Bool=false) -> LiveMenu.Item {
        .init(pid:pid,indices:[2,index],path:[parent,title],binding:.init(key,modifiers:mods),
              checked:checked,identity:index,enabled:enabled)
    }
    private func catalog(_ rows:[LiveMenu.Item],complete:Bool=true,extra:[LiveMenu.Binding]=[]) -> LiveMenu.Catalog {
        .init(items:rows.filter{$0.offered && $0.pid==42},complete:complete,
              bindings:rows.filter{$0.enabled && $0.pid==42}.compactMap(\.binding)+extra)
    }

    @Test func editingFamiliesRequireContextWithoutHidingReadOnlyLookup() {
        for title in ["Undo Typing","Redo Typing","Undo Rename","Paste and Match Style","Paste as Plain Text",
                      "Paste Special…","Copy Style","Cut Selection","Colar e Ajustar Estilo","すべてを選択"] {
            let item=row(title,"v",mods:3,parent:"Edit")
            #expect(item.needsEditorContext,Comment(rawValue:title))
        }
        for title in ["Copycat","Undoable","Pasteboard","Show Clipboard","Find Next","Show Sidebar"] {
            #expect(!row(title).needsEditorContext,Comment(rawValue:title))
        }
        let paste=row("Paste and Match Style","v",mods:3,parent:"Edit")
        let answer=LiveMenu.shortcutAnswer("What is the shortcut for Paste and Match Style?",
                                           catalog:[paste],pid:42,app:"Example")
        #expect(answer?.contains("⌥⇧⌘V")==true)
    }

    @MainActor @Test func locationUsesOnlyItsPublishedBinding() async throws {
        for label in ["Open Location…","Open Location...","Open Location"] {
            let item=row(label,"j",mods:3)
            let scan=catalog([row("Other","l",index:2),item])
            let result=try await NativeShortcut.location.menu(pid:42,first:scan) {scan}
            #expect(result.observed==item)
            #expect(result.observed?.binding?.display=="⌥⇧⌘J")
        }
        let original=row("Open Location…","l")
        let scan=catalog([original])
        let result=try await NativeShortcut.location.menu(pid:42,first:scan) {scan}
        #expect(result.observed==original)
        #expect(NativeShortcut.request("Open Location") == nil)
        #expect(NativeShortcut.request("Focus the address bar")?.plan(for:.textEdit)==nil)
        #expect(LiveMenu.index(of:.location,in:[original],pid:42)==nil)
    }

    @MainActor @Test func missingConflictingOrUnavailableLocationNeverGuessesAKey() async throws {
        let location=row("Open Location…","j",mods:3)
        let other=row("Other","j",mods:3,index:2)
        let hidden=try #require(other.binding)
        for scan in [
            catalog([]),catalog([row("Open Location…","l",enabled:false)]),
            catalog([row("Open Location…","j",checked:true)]),catalog([row("Open Location…",nil)]),
            catalog([row("Open Location…","j",pid:43)]),catalog([row("Open Location in New Tab","j")]),
            catalog([row("Open Location…","j",parent:"History")]),catalog([row("Open Location…","j",parent:"Tools")]),
            catalog([location,other]),catalog([location],extra:[hidden]),catalog([location],complete:false),
            catalog([location,row("Open Location","h",index:2)]),
            catalog([location,row("Focus Address Bar","h",parent:"View",index:2)]),
            LiveMenu.Catalog(items:[location],complete:true,bindings:[])
        ] {
            await #expect(throws:InstantCommand.Fallback.self) {
                try await NativeShortcut.location.menu(pid:42,first:scan) {scan}
            }
        }
        let close=catalog([row("Close Tab","w")])
        await #expect(throws:InstantCommand.Fallback.self) {
            try await NativeShortcut.closeTab.menu(pid:42,first:close) {close}
        }
    }

    @MainActor @Test func partialLocationScanRequiresTheSameItemOnRetry() async throws {
        let item=row("Open Location…","j")
        let partial=catalog([item],complete:false)
        let full=catalog([item])
        let result=try await NativeShortcut.location.menu(pid:42,first:partial) {full}
        #expect(result.observed==item)
        let changed=catalog([row("Open Location…","k")])
        await #expect(throws:AgentFailure.stale) {
            try await NativeShortcut.location.menu(pid:42,first:partial) {changed}
        }
    }

    @Test func relativeTabNavigationAcceptsOnlyACompleteDirection() {
        for prefix in ["","switch to ","switch to the ","go to ","go to the "] {
            for (direction,action) in [("next",NativeShortcut.nextTab),("previous",.previousTab)] {
                let text=prefix+direction+" tab"
                let intent=NativeShortcut.request(text)
                #expect(intent?.plan(for:.safari)==action,Comment(rawValue:text))
                #expect(intent?.plan(for:.firefox)==action)
                #expect(intent?.plan(for:.textEdit)==nil)
                #expect(intent?.plan(for:nil)==nil)
            }
        }
        for text in ["switch to next tab and copy","go to previous tab twice","go to next tab if empty",
                     "switch to a next tab","switch to the the next tab","switch to next window",
                     "type switch to next tab","go to next","previous","next page","forward"] {
            #expect(NativeShortcut.request(text)==nil,Comment(rawValue:text))
        }
    }
}
#endif
