#if SWIFT_PACKAGE
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

/// Script the app-server wire locally. Never spawn Codex, read accounts or contact a model.
@MainActor struct CodexPlannerTests {
    typealias JSON = [String: Any]

    @Test func codexMenuKeepsDistinctModelIdentifiers() {
        #expect(CodexModels.title("gpt-6.1-terra") == "GPT-6.1 Terra")
        #expect(CodexModels.title("gpt-6.3-astra") == "GPT-6.3 Astra")
        #expect(CodexModels.title("gpt-6.1-terra-2026-01-01") == "gpt-6.1-terra-2026-01-01")
        #expect(CodexModels.title("other/provider") == "other/provider")
        #expect(CodexModels.title("bad id") == "Unavailable model")
    }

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

    @Test func discoveryResolvesDefaultWithoutStartingATurn() throws {
        var discovery = CodexModelDiscovery()
        #expect(discovery.request?["method"] as? String == "account/read")
        #expect((discovery.request?["params"] as? JSON)?["refreshToken"] as? Bool == false)
        let list = try discovery.receive(reply(2, ["account": ["type": "chatgpt"]]))
        #expect(list?["method"] as? String == "model/list")
        let filter = try #require(list?["params"] as? JSON)
        #expect(filter["modelProvider"] as? String == "openai")
        #expect(filter["includeHidden"] as? Bool == false)
        let entries: [JSON] = [
            ["model": "one", "id": "picker-only", "inputModalities": ["text", "image"]],
            ["model": "hidden", "hidden": true], ["model": "text", "inputModalities": ["text"]],
            ["model": "bad\nname"], ["id": "no-model"], ["model": "codex-default"]
        ]
        let next = try discovery.receive(reply(3, ["data": entries, "nextCursor": "second"]))
        #expect(next?["method"] as? String == "model/list")
        #expect((next?["params"] as? JSON)?["cursor"] as? String == "second")
        let ignored = try discovery.receive(event("thread/started"))
        #expect(ignored == nil)
        let last: [JSON] = [["model": "one"], ["model": "two", "isDefault": true]]
        let probe = try discovery.receive(reply(4, ["data": last, "nextCursor": NSNull()]))
        #expect(discovery.models.choices == ["one", "two"])
        #expect(discovery.models.recommended == "two")
        #expect(discovery.models.defaultModel == nil)
        #expect(probe?["method"] as? String == "thread/start")
        let params = try #require(probe?["params"] as? JSON)
        #expect(params["ephemeral"] as? Bool == true)
        #expect(params["sandbox"] as? String == "read-only")
        #expect(params["approvalPolicy"] as? String == "never")
        #expect(params["model"] == nil && params["input"] == nil)
        var response = started
        response["model"] = "resolved-by-cli"
        let outbound = try discovery.receive(reply(5, response))
        #expect(outbound == nil && discovery.request == nil)
        #expect(discovery.models.defaultModel == "resolved-by-cli")
    }

    @Test func unavailableDefaultKeepsVerifiedChoicesWithoutPromotingARecommendation() throws {
        var discovery = CodexModelDiscovery()
        _ = try discovery.receive(reply(2, ["account": ["type": "chatgpt"]]))
        let entries: [JSON] = [["model": "suggested", "isDefault": true],
                               ["model": "invalid", "inputModalities": "text"]]
        _ = try discovery.receive(reply(3, ["data": entries]))
        var unsolicited = discovery
        #expect(throws: CodexFailure.tool) {
            _ = try unsolicited.receive(["id": 4, "method": "item/tool/call"])
        }
        var wrongID = discovery
        #expect(throws: CodexFailure.failed) {
            _ = try wrongID.receive(["id": 42, "error": ["code": -1]])
        }
        let outbound = try discovery.receive(["id": 4, "error": ["code": -1]])
        #expect(outbound == nil && discovery.request == nil)
        #expect(discovery.models.choices == ["suggested"])
        #expect(discovery.models.recommended == "suggested")
        #expect(discovery.models.defaultModel == nil)
    }

    @Test func discoveryNeverGuessesOrContinuesAfterAccountChanges() throws {
        var discovery = CodexModelDiscovery()
        #expect(throws: CodexFailure.login(.apiKey)) {
            _ = try discovery.receive(reply(2, ["account": ["type": "apiKey"]]))
        }
        var signedIn = CodexModelDiscovery()
        _ = try signedIn.receive(reply(2, ["account": ["type": "chatgpt"]]))
        var changed = signedIn
        #expect(throws: CodexFailure.login(.unknown)) {
            _ = try changed.receive(event("account/updated", ["authMode": NSNull()]))
        }
        var looping = signedIn
        let page: JSON = ["data": [JSON](), "nextCursor": "repeated"]
        _ = try looping.receive(reply(3, page))
        #expect(throws: CodexFailure.incompatible) { _ = try looping.receive(reply(4, page)) }
        _ = try signedIn.receive(reply(3, ["data": [["model": "first"]]]))
        var unsafe = started
        unsafe["model"] = "unknown"
        unsafe["modelProvider"] = "other"
        var wrongProvider = signedIn
        #expect(throws: CodexFailure.incompatible) { _ = try wrongProvider.receive(reply(4, unsafe)) }
        _ = try signedIn.receive(reply(4, started))
        #expect(signedIn.models.defaultModel == nil && signedIn.models.recommended == nil)
    }

    @Test func explicitModelIsScopedToOneThreadAndVerifiedBeforeSendingInput() throws {
        let original = AgentProfile.codex
        var selected = try CodexExchange(trial(), model: "chosen-v1.2")
        _ = selected.beginOnWarmServer()
        let output = try selected.receive(reply(2, ["account": ["type": "chatgpt"]]))
        let settings = try #require(output.first?["params"] as? JSON)
        #expect(settings["model"] as? String == "chosen-v1.2")
        #expect(settings["modelProvider"] as? String == "openai")
        #expect(settings["input"] == nil)
        var mismatch = selected
        var response = started
        response["model"] = "another"
        #expect(throws: CodexFailure.model) { _ = try mismatch.receive(reply(3, response)) }
        var absent = selected
        #expect(throws: CodexFailure.model) { _ = try absent.receive(reply(3, started)) }
        response["model"] = "chosen-v1.2"
        let turn = try selected.receive(reply(3, response))
        #expect(turn.first?["method"] as? String == "turn/start")
        #expect((turn.first?["params"] as? JSON)?["model"] == nil)

        var reset = try CodexExchange(trial())
        _ = reset.beginOnWarmServer()
        let next = try reset.receive(reply(2, ["account": ["type": "chatgpt"]]))
        #expect((next.first?["params"] as? JSON)?["model"] == nil)
        #expect(AgentProfile.codex == original && original.model == "codex-default")
        for invalid in ["", "codex-default", "bad\nid", String(repeating: "x", count: 129)] {
            #expect(throws: CodexFailure.model) { _ = try CodexExchange(trial(), model: invalid) }
        }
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
