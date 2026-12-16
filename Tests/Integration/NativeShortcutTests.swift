#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantControl
@testable import DesktopAssistant

struct NativeShortcutTests {
    @Test func completeRequestsProduceOneBalancedChord() throws {
        let examples:[(String,NativeShortcut,String)] = [
            ("Open the new tab.",.newTab,"t"),
            ("Cloudy, open the new tab",.newTab,"t"),
            ("Hey Cloudy, could you please make another tab for me?",.newTab,"t"),
            ("Open another tab",.newTab,"t"),
            ("Create a new tab",.newTab,"t"),
            ("Zoom in",.zoomIn,"equal"),
            ("Zoom out once",.zoomOut,"minus"),
            ("Reset the zoom",.resetZoom,"0"),
            ("Focus the address bar",.location,"l"),
            ("Select the location bar",.location,"l"),
            ("Go to the search bar",.location,"l"),
            ("Put the cursor in the address bar",.location,"l"),
            ("Focus the search field",.location,"l"),
            ("Focus on the URL bar",.location,"l"),
            ("Open the find bar",.find,"f"),
            ("Find on this page",.findPage,"f"),
            ("Find on the page",.findPage,"f"),
            ("Find in this document",.findDocument,"f"),
            ("Make a new note",.newNote,"n"),
            ("Create a new document",.newDocument,"n")
        ]
        for (request,shortcut,key) in examples {
            let command = try #require(InstantCommand.parse(request),Comment(rawValue:request))
            #expect(command == .shortcut(shortcut),Comment(rawValue:request))
            let parsed = try CommandParser.parse(try #require(command.lines),size:.init(width:400,height:300),pointer:.zero)
            #expect(parsed.map(\.kind) == [.hold,.press,.release])
            #expect(parsed.map(\.name) == ["command",key,""])
        }
    }

    @Test func neverExtractsCommandsFromContentOrModifiedGoals() {
        for goal in [
            "Don't open a new tab","Do not zoom in","Never close this tab","Please don't find",
            "Type open the new tab","Write “make another tab”","Explain how to zoom in",
            "Find the new tab","Search for open a new tab","Find pizza on this page",
            "In Safari, open a new tab","Open a new tab in Chrome","Open Chrome and make another tab",
            "Open a new incognito tab","Open the new tab in the background","Open another tab and search",
            "Open two new tabs","Open the tab","Go back two pages","Switch to tab 3",
            "Zoom in twice","Zoom to 150%","Zoom in on the photo","Reset zoom to 75%",
            "Focus the search bar on this page","Select the address bar and paste",
            "Close all tabs","Close that window","Close the other tab","Open a new tab\nand wait",
            "Underline the heading on screen without editing","Draw a line under the selected words"
        ] {
            #expect(NativeShortcut.words(goal).flatMap(NativeShortcut.parse) == nil,Comment(rawValue:goal))
        }
    }

    @Test func requiresMatchingFocusedApplication() {
        #expect(InstantCommand.parse("Open the new tab in Chrome") == .shortcut(.newTab,target:.chrome))
        #expect(InstantCommand.parse("In Safari, open a new tab") == .shortcut(.newTab,target:.safari))
        #expect(InstantCommand.parse("Open a new tab in Notes") == nil)
        #expect(InstantCommand.parse("In Chrome type open a tab") == nil)
        #expect(NativeShortcut.Host(rawValue:"com.google.Chrome.helper") == nil)
        #expect(NativeShortcut.Host(rawValue:"com.apple.Terminal") == nil)
        #expect(NativeShortcut.request("New tab")?.plan(for:nil) == nil)
        for app in [NativeShortcut.Host.chrome,.firefox,.safari,.edge,.brave,.chromium] {
            #expect(NativeShortcut.request("Open another tab")?.plan(for:app) == .newTab)
            #expect(NativeShortcut.request("Zoom in")?.plan(for:app) == .zoomIn)
            #expect(NativeShortcut.request("Create a new note")?.plan(for:app) == nil)
            #expect(NativeShortcut.request("Underline selected text")?.plan(for:app) == nil)
        }
        for app in [NativeShortcut.Host.notes,.pages,.textEdit] {
            for goal in ["New tab","Close tab","Go back","Select the location bar","Zoom in","Find on page"] {
                #expect(NativeShortcut.request(goal)?.plan(for:app) == nil,Comment(rawValue:goal))
            }
        }
        #expect(NativeShortcut.request("Cloudy, in Google Chrome, make another tab")?.plan(for:.chrome) == .newTab)
        #expect(NativeShortcut.request("Open a new tab in Safari")?.plan(for:.safari) == .newTab)
        #expect(NativeShortcut.request("In Chrome open a new tab")?.plan(for:.safari) == nil)
        #expect(NativeShortcut.request("Open Chrome and make another tab")?.plan(for:.chrome) == nil)
        #expect(NativeShortcut.request("Make a new note")?.plan(for:.textEdit) == nil)
        #expect(NativeShortcut.request("Make a new document")?.plan(for:.notes) == nil)
    }

    @Test func tabCountAndSelectionBelongToOneWindowAndCannotBeReplayed() throws {
        func tabs(_ count:Int,_ selected:Int?,_ window:Int=9)->BrowserTabState {
            BrowserTabState(pid:88,window:window,count:count,selected:selected)!
        }
        #expect(BrowserTabState(pid:88,window:9,count:1,selected:1)==nil)
        #expect(!tabs(1,0).canCheck(.closeTab))
        #expect(!tabs(2,nil).canCheck(.nextTab))
        #expect(tabs(1,0).confirms(.newTab,after:tabs(2,1)))
        #expect(!tabs(1,0).confirms(.newTab,after:tabs(2,1,10)))
        #expect(!tabs(1,0).confirms(.newTab,after:tabs(3,1)))
        #expect(tabs(2,nil).confirms(.closeTab,after:tabs(1,0)))
        #expect(!tabs(3,1).confirms(.previousTab,after:tabs(3,2)))
        #expect(!tabs(3,1).confirms(.nextTab,after:tabs(3,1)))
        #expect(tabs(3,2).confirms(.nextTab,after:tabs(3,0)))
        #expect(tabs(3,0).confirms(.previousTab,after:tabs(3,2)))
    }

    @Test func editorActionsAlwaysRequireAnObservation() throws {
        for (goal,key) in [("Select all","a"),("Copy the selection","c"),("Bold the selected text","b"),
                           ("Italicize selected words","i"),("Underline the selection","u"),("Undo","z"),("Redo","z")] {
            #expect(InstantCommand.parse(goal) == nil)
            let plan = try #require(NativeShortcut.request(goal)?.plan(for:.textEdit))
            #expect(plan.needsObservation)
            #expect(plan.lines.hasSuffix("press \(key)\nrelease"))
        }
        #expect(NativeShortcut.redo.lines == "hold command\nhold shift\npress z\nrelease")
        #expect(NativeShortcut.previousTab.lines == "hold command\nhold shift\npress left_bracket\nrelease")
        #expect(NativeShortcut.nextTab.lines == "hold command\nhold shift\npress right_bracket\nrelease")
    }
}
#endif
