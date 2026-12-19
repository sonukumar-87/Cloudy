#if SWIFT_PACKAGE
import AppKit
import SwiftUI
import Testing
import AssistantCore
@testable import DesktopAssistant

@MainActor struct CompactActivityTests {
    @Test func actionFailuresUseOnlyClosedDiagnosticCategories() throws {
        let activity=RecentWork()
        let a=UUID(),b=UUID()
        activity.begin(a,.window)
        activity.finish(a,.failed,issue:.workspace(.uncertain))
        activity.finish(a,.failed,issue:.browser)
        #expect(activity.entries.first?.issue == .workspace(.uncertain))
        activity.begin(b,.shortcut)
        activity.finish(b,.finished,issue:.browser)
        #expect(activity.entries.first?.issue == nil)
        #expect(RecentWork.Issue(AgentFailure.stale) == .agent(.stale))
        #expect(RecentWork.Issue(WindowWorkspace.Failure.stale) == .workspace(.stale))
        #expect(RecentWork.Issue(WindowPlanError.timeout) == .planner(.timeout))
        let arbitrary=NSError(domain:"example",code:1,userInfo:[NSLocalizedDescriptionKey:"private"])
        #expect(RecentWork.Issue(arbitrary) == nil)
    }

    @Test func busyAlwaysReplacesTheEditor() throws {
        let name = "cloudy.activity." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let preferences = SettingsStore(defaults: defaults)
        let session = ComposerSession()
        for option in ["0", "1"] {
            _ = preferences.set("compactTask", option)
            session.mode = .draft
            session.draft = "Unsubmitted text"
            #expect(!ShortcutPanel.showsActivity(session, preferences: preferences))
            session.expanded = true
            session.answer = "Previous response"
            for mode in [ComposerSession.Mode.recording, .transcribing, .waiting, .answering, .acting, .capturing, .preview] {
                session.mode = mode
                #expect(ShortcutPanel.showsActivity(session, preferences: preferences))
            }
            session.answer = ""
            session.expanded = false
        }
    }

    @Test func captionsAreTemporaryBoundedAndRedacted() {
        #expect(CloudActivity.liveCaption("previous request", speaking: false) == nil)
        #expect(CloudActivity.liveCaption(" \n\t", speaking: true) == nil)
        #expect(CloudActivity.liveCaption("a\n b   c", speaking: true) == "a b c")
        #expect(CloudActivity.liveCaption("Bearer example", speaking: true) == "[redacted]")
        let words = String(repeating: "earlier ", count: 80) + "latest"
        let caption = CloudActivity.liveCaption(words, speaking: true)
        #expect(caption?.count == 64)
        #expect(caption?.hasSuffix("latest") == true)
    }

    @Test func levelStaysFiniteAndMonotonic() {
        for level in [Double.nan, .infinity, -.infinity, -1, 0] {
            #expect(MicrophoneLevel.strength(level) == 0)
        }
        let values = [0.0, 0.01, 0.1, 0.5, 1.0, 12].map(MicrophoneLevel.strength)
        #expect(values == values.sorted())
        #expect(values[1] > 0 && values[1] < values[2])
        #expect(values.last == 1)
    }

    /// Offline SwiftUI fixture. No panel, audio engine, desktop control or network.
    private func sample(listening: Bool, level: Double = 0, caption: String? = nil,
                        prompt: ActivityPrompt? = nil) -> CloudActivity {
        CloudActivity(title: "Private request", recording: listening, complete: false,
                      level: level, motion: false, expand: {}, stop: {},
                      handsFree: listening, sharing: !listening, caption: caption, prompt: prompt)
    }

    private func size(_ view: CloudActivity) throws -> CGSize {
        let renderer = ImageRenderer(content: view.fixedSize())
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        return CGSize(width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2)
    }

    @Test func inFlightLabelsFollowOnlyActualCommands() throws {
        #expect(ActivityStage(command:"dispatch") == nil)
        #expect(ActivityStage(command:"Private request") == nil)
        var working=sample(listening:false)
        let width=try size(working).width
        for command in ["launch","scroll","type","ink","drag","press"] {
            let state=try #require(ActivityStage(command:command))
            working.stage=state
            #expect(working.status==state.rawValue)
            let measured=try size(working)
            #expect(abs(measured.width-width)<=3 && measured.height==62)
        }
    }
    @Test func unavailableInputReplacesListeningAndStaleWordsUntilRecovery() {
        var pill=sample(listening:true,caption:"Previous words")
        for (state,label) in [("Starting mic","Starting mic"),("Switching microphone","Switching input"),
                              ("No mic signal","No mic signal"),("No mic signal (device)","No mic signal")] {
            pill.inputStatus=state
            #expect(pill.status == label && pill.displayCaption == nil)
        }
        pill.inputStatus="Hearing you"
        pill.caption="Fresh words"
        #expect(pill.status == "Listening" && pill.displayCaption == "Fresh words")

        var working=sample(listening:false,caption:"Previous words")
        working.handsFree=true
        working.stage = .writing
        working.inputStatus="No mic signal"
        #expect(working.status == "Writing" && working.displayCaption == "No mic signal")
        working.prompt = .confirmation("Confirm",cancel:{})
        #expect(working.status == "Confirm" && working.displayCaption == nil)
    }

    @Test func statusAndFootprintStayStableWhileSpeaking() throws {
        let listening = sample(listening: true)
        let working = sample(listening: false)
        #expect(listening.status == "Listening")
        #expect(working.status == "Working")
        let rest = try size(listening)
        let labelWidth = ("Listening" as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:11.5,weight:.medium)]).width
        #expect(rest.width>=ceil(labelWidth)+16+26+5+10)
        let peak = try size(sample(listening: true, level: 1))
        let short = try size(sample(listening: true, caption: "One"))
        let long = try size(sample(listening: true, caption: String(repeating: "Words ", count: 40)))
        #expect(rest == peak)
        #expect(short == long)
        #expect(rest.width < short.width && short.width < 270)
        let paused = sample(listening: false, prompt: .paused("Paused", resume: {}, cancel: {}))
        let review = sample(listening: true, prompt: .confirmation("Confirm in 3s", cancel: {}))
        #expect(paused.status == "Paused")
        #expect(review.status == "Confirm in 3s")
        for view in [listening, working, paused, review] {
            let measured = try size(view)
            #expect(measured.height == 62)
        }
    }
}
#endif
