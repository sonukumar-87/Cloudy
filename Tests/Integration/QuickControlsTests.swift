#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct QuickControlsTests {
    @Test func switchingFromMenuPersistsAndPreservesUnsubmittedText() {
        let defaults=PlannerMemoryDefaults()
        let store=SettingsStore(defaults:defaults)
        let session=ComposerSession()
        let controls=QuickDestination(store:store,session:session)
        session.draft="Open Calculator"
        for destination in ["Guide","Background","Foreground"] {
            #expect(controls.choose(destination))
            #expect(SettingsStore(defaults:defaults).value("workMode")==destination)
            #expect(session.draft=="Open Calculator")
            #expect(controls.canType)
            #expect(!controls.canToggle)
        }
        #expect(!controls.choose("Private"))
        #expect(!controls.choose("Unknown"))
        #expect(store.value("workMode")=="Foreground")
        session.draft=""
        #expect(controls.canToggle)
    }

    @Test func activeTrafficCannotBeRetargeted() {
        let controls=QuickDestination(store:SettingsStore(defaults:PlannerMemoryDefaults()),session:ComposerSession())
        controls.session.checkingMicrophone=true
        #expect(!controls.choose("Guide"))
        #expect(!controls.canType && !controls.canToggle)
        controls.session.checkingMicrophone=false
        controls.session.mode = .acting
        #expect(!controls.choose("Background"))
        #expect(!controls.canType && !controls.canToggle)
        controls.session.mode = .recording
        #expect(controls.voiceOn && controls.dictating)
        #expect(!controls.canToggle)
        controls.session.mode = .draft
        #expect(controls.available)
    }

    @Test func previewUsesLocalCategoriesWithoutEchoingRequests() {
        #expect(QuickDestination.preview("Open Calculator",mode:"Foreground",pinned:true).contains("pinned"))
        let query="Explain the confidential report"
        for mode in ["Private","Foreground","Background","Guide"] {
            let hint=QuickDestination.preview(query,mode:mode)
            #expect(!hint.isEmpty && !hint.contains("confidential"))
        }
        #expect(QuickDestination.preview("Open Calculator",mode:"Foreground").contains("Calculator"))
        #expect(QuickDestination.preview(" ",mode:"Guide").contains("Type"))
    }

    @Test func panelIsCompactWhenEmptyAndBoundedOnSmallDisplays() {
        #expect(QuickControls.panelHeight(screen:850,recent:0,running:0,pinned:false)==400)
        #expect(QuickControls.panelHeight(screen:850,recent:10,running:0,pinned:false)==450)
        #expect(QuickControls.panelHeight(screen:850,recent:10,running:5,pinned:true)==532)
        #expect(QuickControls.panelHeight(screen:440,recent:2,running:1,pinned:false)==382)
    }

    @Test func recentAgeKeepsBoundariesAndClockSkewReadable() {
        let now=Date()
        for (seconds,label) in [(-7,"now"),(59,"now"),(60,"1m"),(3599,"59m"),(3600,"1h"),(86400,"1d")] {
            #expect(QuickControls.age(now.addingTimeInterval(-Double(seconds)),now:now)==label)
        }
    }
}
#endif
