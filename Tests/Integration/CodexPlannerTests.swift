#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

/// Script the app-server wire locally. Never spawn Codex, read accounts or contact a model.
@MainActor struct CodexPlannerTests {
    typealias JSON = [String: Any]

    private func trial(_ image: Data? = nil, earlier: [Data] = []) -> TextTrial {
        TextTrial(model: "codex-default", text: "Synthetic\n\"input\"", speed: "Fast", effort: "high",
                  image: image, agentInstructions: "Return one line", earlierImages: earlier)
    }

    private func reply(_ id: Int, _ result: JSON) -> JSON { ["id": id, "result": result] }

    private func event(_ method: String, _ values: JSON = [:]) -> JSON {
        var params: JSON = ["threadId": "thread", "turnId": "turn"]
        for (key, value) in values { params[key] = value }
        return ["method": method, "params": params]
    }

    private var started: JSON {
        ["thread": ["id": "thread", "ephemeral": true] as JSON, "modelProvider": "openai",
         "sandbox": ["type": "readOnly", "networkAccess": false] as JSON, "approvalPolicy": "never"]
    }

    @Test func warmedWorkerRechecksSubscriptionBeforeEachEphemeralThread() throws {
        var first=try CodexExchange(trial())
        #expect(first.beginOnWarmServer()["method"] as? String == "account/read")
        let thread=try first.receive(reply(2,["account":["type":"chatgpt"]]))
        let options=try #require(thread.first?["params"] as? JSON)
        #expect(options["ephemeral"] as? Bool == true)
        let request=try first.receive(reply(3,started))
        let params=try #require(request.first?["params"] as? JSON)
        let items=try #require(params["input"] as? [JSON])
        #expect(items.count==1 && items.first?["type"] as? String=="text")
        #expect(params["effort"] as? String=="low")
        var next=try CodexExchange(trial())
        _=next.beginOnWarmServer()
        #expect(throws:CodexFailure.login(.apiKey)) {
            try next.receive(reply(2,["account":["type":"apiKey"]]))
        }
    }
    private func active() throws -> CodexExchange {
        var wire = try CodexExchange(trial())
        _ = try wire.receive(reply(1, [:]))
        _ = try wire.receive(reply(2, ["account": ["type": "chatgpt"]]))
        _ = try wire.receive(reply(3, started))
        _ = try wire.receive(reply(4, ["turn": ["id": "turn"]]))
        return wire
    }

    @Test func timeoutAndCancellationDoNotNeedAProcess() async throws {
        #expect(throws: CodexFailure.timeout) {
            try CodexExchange.checkDeadline(ContinuousClock.now.advanced(by: .seconds(-1)))
        }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try CodexExchange.checkDeadline(ContinuousClock.now.advanced(by: .seconds(1)))
        }
        do {
            try await cancelled.value
            Issue.record("The cancelled request continued")
        } catch is CancellationError {}
    }

    @Test func finderAndLoginModes() {
        let paths = CodexPlanner.candidates(path: ".:/example/bin:relative", home: "/example")
        #expect(paths.first == "/example/bin/codex")
        #expect(paths.allSatisfy { $0.hasPrefix("/") })
        #expect(paths.contains("/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"))
        #expect(paths.contains("/opt/homebrew/bin/codex"))
        #expect(CodexLogin.parse(Data("Logged in using ChatGPT\n".utf8), exit: 0).rawValue == "Ready with ChatGPT")
        #expect(CodexLogin.parse(Data("Logged in using an API key".utf8), exit: 0) == .apiKey)
        #expect(CodexLogin.parse(Data("Not logged in".utf8), exit: 1) == .signedOut)
        #expect(CodexLogin.parse(Data("Logged in using ChatGPT".utf8), exit: 1) == .unknown)
    }

    @Test func handshakeAndInlineImagesUseAccountDefault() throws {
        let first = Data([255, 216, 1, 255, 217])
        let last = Data([137, 80, 78, 71, 13, 10, 26, 10])
        var wire = try CodexExchange(trial(last, earlier: [first]))
        #expect(wire.initialize["method"] as? String == "initialize")
        let initReply = try wire.receive(reply(1, [:]))
        #expect(initReply.compactMap { $0["method"] as? String } == ["initialized", "account/read"])
        let thread = try wire.receive(reply(2, ["account": ["type": "chatgpt"]]))
        let settings = try #require(thread.first?["params"] as? JSON)
        #expect(settings["model"] == nil)
        #expect(settings["ephemeral"] as? Bool == true)
        #expect(settings["approvalPolicy"] as? String == "never")
        #expect(settings["sandbox"] as? String == "read-only")
        #expect((settings["environments"] as? [Any])?.isEmpty == true)
        #expect((settings["dynamicTools"] as? [Any])?.isEmpty == true)
        #expect(settings["developerInstructions"] as? String == "Return one line")
        let turn = try wire.receive(reply(3, started))
        #expect(turn.first?["method"] as? String == "turn/start")
        let params = try #require(turn.first?["params"] as? JSON)
        #expect(params["model"] == nil)
        let input = try #require(params["input"] as? [JSON])
        #expect(input.first?["text"] as? String == trial().text)
        #expect(input.compactMap { $0["url"] as? String } == [
            "data:image/jpeg;base64," + first.base64EncodedString(),
            "data:image/png;base64," + last.base64EncodedString()
        ])
        #expect(throws: ComposerFailure.invalid) { _ = try CodexExchange(trial(Data([1, 2, 3]))) }
    }

    @Test func noPromptOnWrongAccountOrUnsafeSession() throws {
        var wire = try CodexExchange(trial())
        _ = try wire.receive(reply(1, [:]))
        #expect(throws: CodexFailure.login(.apiKey)) {
            _ = try wire.receive(reply(2, ["account": ["type": "apiKey"]]))
        }
        var second = try CodexExchange(trial())
        _ = try second.receive(reply(1, [:]))
        _ = try second.receive(reply(2, ["account": ["type": "chatgpt"]]))
        var unsafe = started
        unsafe["thread"] = ["id": "thread", "ephemeral": false] as JSON
        #expect(throws: CodexFailure.incompatible) { _ = try second.receive(reply(3, unsafe)) }
    }

    @Test func streamsOnlyOwnAnswerAndCompletesMissingSuffixOnce() throws {
        var wire = try active()
        _ = try wire.receive(event("item/started", ["item": ["type": "agentMessage", "id": "c", "phase": "commentary"]]))
        _ = try wire.receive(event("item/agentMessage/delta", ["itemId": "c", "delta": "ignore"]))
        _ = try wire.receive(event("item/started", ["item": ["type": "agentMessage", "id": "a", "phase": "final_answer"]]))
        _ = try wire.receive(event("item/agentMessage/delta", ["threadId": "stale", "itemId": "a", "delta": "ignore"]))
        _ = try wire.receive(event("item/agentMessage/delta", ["turnId": "stale", "itemId": "a", "delta": "ignore"]))
        _ = try wire.receive(event("item/agentMessage/delta", ["itemId": "a", "delta": "One "]))
        #expect(wire.text == "One ")
        _ = try wire.receive(event("item/completed", ["item": ["type": "agentMessage", "id": "a", "text": "One ✓"]]))
        #expect(!wire.done)
        _ = try wire.receive(event("turn/completed", ["turn": ["id": "turn", "status": "completed"]]))
        #expect(wire.done && wire.text == "One ✓")
        #expect(wire.interrupt == nil)
    }

    @Test func rejectsToolRequestsAndInterruptsOnlyOwnTurn() throws {
        var wire = try active()
        #expect(wire.interrupt?["method"] as? String == "turn/interrupt")
        #expect(wire.interrupt?["params"] as? [String: String] == ["threadId": "thread", "turnId": "turn"])
        #expect(throws: CodexFailure.tool) {
            _ = try wire.receive(["id": 99, "method": "item/commandExecution/requestApproval"])
        }
        #expect(throws: CodexFailure.tool) {
            _ = try wire.receive(event("item/started", ["item": ["type": "mcpToolCall", "id": "m"]]))
        }
        #expect(throws: CodexFailure.failed) {
            _ = try wire.receive(event("turn/completed", ["turn": ["id": "turn", "status": "failed"]]))
        }
        #expect(!wire.done && wire.text.isEmpty)
    }

    @Test func turnEndCannotPromotePartialTextToAFinalAnswer() throws {
        var wire = try active()
        let message: JSON = ["type": "agentMessage", "id": "a", "phase": "final_answer"]
        _ = try wire.receive(event("item/started", ["item": message]))
        _ = try wire.receive(event("item/agentMessage/delta", ["itemId": "a", "delta": "3"]))
        #expect(wire.text == "3")
        // A turn can end after a dropped item/completed. "3" may be the first digit of "35".
        #expect(throws: CodexFailure.interrupted) {
            _ = try wire.receive(event("turn/completed", ["turn": ["id": "turn", "status": "completed"]]))
        }
        #expect(!wire.done)
    }

    @Test func acceptsCompletedOnlyAndRejectsEmptyCompletion() throws {
        var wire = try active()
        _ = try wire.receive(event("item/completed", ["item": ["type": "agentMessage", "id": "a", "text": "OK"]]))
        _ = try wire.receive(event("turn/completed", ["turn": ["id": "turn", "status": "completed"]]))
        #expect(wire.done && wire.text == "OK")
        var empty = try active()
        #expect(throws: ComposerFailure.noOutput) {
            _ = try empty.receive(event("turn/completed", ["turn": ["id": "turn", "status": "completed"]]))
        }
    }
}
#endif
