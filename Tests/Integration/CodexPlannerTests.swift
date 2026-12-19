#if SWIFT_PACKAGE
import Darwin
import Foundation
import Testing
import AssistantCore
@testable import DesktopAssistant

/// Script the app-server wire locally. Never spawn Codex, read accounts or contact a model.
@MainActor struct CodexPlannerTests {
    typealias JSON = [String: Any]

    @Test func loginStateIsSharedByTheMainBarAndWindowPickers() async {
        let access=CodexAvailability()
        let cli=AgentProfile.codex.id
        #expect(!access.allows(cli))
        #expect(access.allows(nil))
        #expect(access.allows(AgentProfile.onDevice.id))
        for result:CodexAvailability.Result in [.known(.apiKey),.known(.signedOut),.known(.unknown),.unavailable(.missing)] {
            await access.check {result}
            #expect(!access.ready && !access.allows(cli))
            #expect(access.message == result.message)
        }
        await access.check {
            #expect(access.checking && !access.ready)
            await access.check { Issue.record("duplicate status invocation"); return .known(.unknown) }
            return .known(.ready)
        }
        #expect(access.allows(cli) && access.revision==5)
        access.loginFailed(.signedOut)
        #expect(!access.allows(cli))
        await access.check { .known(.ready) }
        #expect(access.ready && access.revision==6)
    }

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
        var rejected = discovery
        _ = try rejected.receive(["id": 4, "error": ["code": "model_not_found"]])
        #expect(rejected.request == nil && rejected.models.defaultRejected)
        #expect(rejected.models.choices == ["suggested"] && rejected.models.defaultModel == nil)
        let outbound = try discovery.receive(["id": 4, "error": ["code": -1]])
        #expect(outbound == nil && discovery.request == nil)
        #expect(!discovery.models.defaultRejected)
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
    @Test func onlyDesktopCommandsNeedAFinalActionBatch() throws {
        let desktop=CodexExchange.threadRequest(id:3,instructions:AgentLoop.instructions)
        let ordinary=CodexExchange.threadRequest(id:4,instructions:"Return one letter")
        let params=try #require(desktop["params"] as? [String:Any])
        let other=try #require(ordinary["params"] as? [String:Any])
        let directive=try #require(params["baseInstructions"] as? String)
        #expect(directive.contains("SINGLE final answer") && directive.contains("standalone finish [verify]"))
        #expect(params["developerInstructions"] as? String == AgentLoop.instructions)
        #expect((other["baseInstructions"] as? String)?.contains("Cloudy command") == false)
        #expect(other["developerInstructions"] as? String == "Return one letter")
    }

    private func active(commands:Bool = false, model:String? = nil) throws -> CodexExchange {
        let input = TextTrial(model:"codex-default",text:"Fixture",speed:"Standard",effort:"low",
                              agentInstructions:AgentLoop.instructions)
        var wire = try CodexExchange(commands ? input : trial(), model:model)
        _ = try wire.receive(reply(1, [:]))
        _ = try wire.receive(reply(2, ["account": ["type": "chatgpt"]]))
        var thread = started
        thread["model"] = model
        _ = try wire.receive(reply(3, thread))
        _ = try wire.receive(reply(4, ["turn": ["id": "turn"]]))
        return wire
    }

    private func item(_ text:String? = nil, phase:String? = "final_answer", id:String = "a") -> JSON {
        var value:JSON = ["type":"agentMessage","id":id]
        value["phase"] = phase
        value["text"] = text
        return event(text == nil ? "item/started":"item/completed",["item":value])
    }
    private func chunk(_ part:String, id:String = "a") -> JSON {
        event("item/agentMessage/delta",["itemId":id,"delta":part])
    }
    private var completed:JSON {
        event("turn/completed",["turn":["id":"turn","status":"completed"]])
    }

    private func awaitingTurn(workerTurn:Int = 0) throws -> CodexExchange {
        let input = TextTrial(model:"codex-default",text:"Fixture",speed:"Standard",effort:"low",
                              agentInstructions:AgentLoop.instructions)
        var wire = try CodexExchange(input,workerTurn:workerTurn)
        let base = 5 * workerTurn
        _ = wire.beginOnWarmServer()
        _ = try wire.receive(reply(base+2,["account":["type":"chatgpt"]]))
        _ = try wire.receive(reply(base+3,started))
        return wire
    }

    @Test func fastTurnCanFinishBeforeAcknowledgmentWithoutSpeculativeOutput() throws {
        for withStart in [false,true] {
            var wire = try awaitingTurn(workerTurn:3)
            if withStart { _ = try wire.receive(event("turn/started")) }
            let other = event("item/completed",["turnId":"old","item":["type":"agentMessage",
                "phase":"final_answer","id":"stale","text":"press #9\n"]])
            for notification in [other,item(phase:"commentary",id:"c"),chunk("ignore",id:"c"),
                                 item(),chunk("press #1\n"),item("press #1\n"),completed] {
                _ = try wire.receive(notification)
                #expect(wire.takeOutput() == nil && !wire.done)
            }
            let requests = try wire.receive(reply(19,["turn":["id":"turn"]]))
            #expect(requests.isEmpty && wire.done && wire.text == "press #1\n")
            #expect(wire.takeOutput() == "press #1\n")
            #expect(wire.takeOutput() == nil && wire.interrupt == nil)
        }
    }

    @Test func earlyCommandStreamsOnceAtAcknowledgmentAndStillNeedsAuthoritativeEnd() throws {
        var wire = try awaitingTurn()
        _ = try wire.receive(item())
        _ = try wire.receive(chunk("press #1\ntext café"))
        #expect(wire.takeOutput() == nil)
        _ = try wire.receive(reply(4,["turn":["id":"turn"]]))
        #expect(wire.takeOutput() == "press #1\n")
        #expect(wire.takeOutput() == nil && !wire.done)
        _ = try wire.receive(item("press #1\ntext café"))
        #expect(wire.takeOutput() == "text café\n")
        _ = try wire.receive(completed)
        #expect(wire.done && wire.takeOutput() == nil)
    }

    @Test func failedOrUnrelatedEarlyTurnCannotReleaseBufferedActions() throws {
        var pending = try awaitingTurn()
        _ = try pending.receive(item("press #1\n"))
        var denied = pending, other = pending, expired = pending, failed = pending
        _ = try denied.receive(event("error",["error":["code":"model_not_found"]]))
        #expect(throws:CodexFailure.accountDefault) {
            _ = try denied.receive(reply(4,["turn":["id":"turn"]]))
        }
        _ = try other.receive(reply(4,["turn":["id":"different"]]))
        #expect(other.text.isEmpty && other.takeOutput() == nil)
        #expect(throws:CodexFailure.login(.signedOut)) {
            _ = try expired.receive(["id":4,"error":["code":"token_expired"]])
        }
        #expect(throws:CodexFailure.failed) {
            _ = try failed.receive(reply(4,["turn":["id":"turn","status":"interrupted"]]))
        }
        #expect(denied.takeOutput() == nil && expired.takeOutput() == nil && failed.takeOutput() == nil)
        let badEnd:JSON = ["id":"turn","status":"completed","error":["code":"invalid_token"]]
        _ = try pending.receive(event("turn/completed",["turn":badEnd]))
        #expect(throws:CodexFailure.login(.signedOut)) {
            _ = try pending.receive(reply(4,["turn":["id":"turn"]]))
        }
        #expect(!pending.done && pending.takeOutput() == nil)
    }

    @Test func earlyNotificationBacklogIsBoundedAndCannotHideTools() throws {
        var pending = try awaitingTurn()
        var tool = pending
        _ = try tool.receive(event("item/started",["item":["type":"commandExecution","id":"x"]]))
        _ = try tool.receive(item("press #1\n"))
        #expect(throws:CodexFailure.tool) { _ = try tool.receive(reply(4,["turn":["id":"turn"]])) }
        #expect(tool.takeOutput() == nil)
        for _ in 0..<128 { _ = try pending.receive(chunk("x")) }
        #expect(throws:ComposerFailure.tooLarge) { _ = try pending.receive(chunk("y")) }
        #expect(pending.takeOutput() == nil)
    }

    @Test func planRejectionStopsOnlyTheMatchingTurnAndNeverReleasesQueuedCommands() throws {
        let body = #"{"type":"error","status":400,"error":{"code":"model_not_found","message":"private detail","subreason":"chatgpt_account_model_not_supported"}}"#
        let denied:JSON = ["message":body]
        var wire = try active(commands:true,model:"chosen")
        _ = try wire.receive(event("error",["turnId":"other","error":denied]))
        _ = try wire.receive(item())
        _ = try wire.receive(chunk("press #1\n"))
        #expect(wire.takeOutput() == "press #1\n")
        _ = try wire.receive(chunk("press #2\n"))
        var terminal = wire
        #expect(throws:CodexFailure.model) {
            _ = try wire.receive(event("error",["willRetry":false,"error":denied]))
        }
        #expect(throws:CodexFailure.model) {
            _ = try terminal.receive(event("turn/completed",["turn":["id":"turn","status":"failed","error":denied] as JSON]))
        }
        #expect(wire.takeOutput() == nil && terminal.takeOutput() == nil)
        #expect(throws:CodexFailure.incompatible) { _ = try wire.receive(completed) }
        #expect(wire.interrupt != nil && !terminal.done)
        #expect(CodexFailure.model.localizedDescription.contains("Account default"))
    }

    @Test func startErrorsDistinguishAuthenticationFromModelAndUnrelatedFailures() throws {
        var wire = try CodexExchange(trial(),model:"chosen")
        _ = wire.beginOnWarmServer()
        _ = try wire.receive(reply(2,["account":["type":"chatgpt"]]))
        var stale = wire, unrelated = wire, expired = wire
        let error:JSON = ["code":-32602,"data":["code":"model_not_found"]]
        #expect(throws:CodexFailure.failed) { _ = try stale.receive(["id":8,"error":error]) }
        #expect(throws:CodexFailure.failed) {
            _ = try unrelated.receive(["id":3,"error":["code":"rate_limit_exceeded","message":"private model_not_found"]])
        }
        #expect(throws:CodexFailure.login(.signedOut)) {
            _ = try expired.receive(["id":3,"error":["codexErrorInfo":"unauthorized"]])
        }
        #expect(throws:CodexFailure.model) { _ = try wire.receive(["id":3,"error":error]) }
        #expect(CodexLogin.signedOut.rawValue.contains("codex login"))
    }

    @Test func rejectedDefaultNeverSuggestsSwitchingBackToItself() throws {
        let denied:JSON = ["message":#"HTTP 400: {"error":{"subreason":"chatgpt_account_model_not_supported","message":"private detail"}} (request metadata)"#]
        var wire = try active()
        #expect(throws:CodexFailure.accountDefault) {
            _ = try wire.receive(event("error",["error":denied]))
        }
        let advice = CodexFailure.accountDefault.localizedDescription
        #expect(advice.contains("account default") && !advice.contains("choose Account default"))
        #expect(!advice.contains("private detail"))
        var pending = try CodexExchange(trial())
        _ = pending.beginOnWarmServer()
        _ = try pending.receive(reply(2,["account":["type":"chatgpt"]]))
        _ = try pending.receive(reply(3,started))
        #expect(throws:CodexFailure.accountDefault) {
            _ = try pending.receive(["id":4,"error":["code":"unsupported_model"]])
        }
    }

    @Test func discoveryMustNotTreatExpiredLoginAsAnUnknownDefault() throws {
        var discovery = CodexModelDiscovery()
        _ = try discovery.receive(reply(2,["account":["type":"chatgpt"]]))
        _ = try discovery.receive(reply(3,["data":[["model":"choice"]]]))
        let denied:JSON = ["codexErrorInfo":["httpConnectionFailed":["httpStatusCode":401]]]
        #expect(throws:CodexFailure.login(.signedOut)) {
            _ = try discovery.receive(["id":4,"error":denied])
        }
        var wire = try active()
        #expect(throws:CodexFailure.login(.signedOut)) {
            _ = try wire.receive(event("error",["error":["code":"token_expired"]]))
        }
    }

    @Test func authRejectionRequiresAnOutstandingRequestOrMatchingTurn() throws {
        var wire = try CodexExchange(trial(),model:"chosen",workerTurn:1)
        _ = wire.beginOnWarmServer()
        let denied:JSON = ["codexErrorInfo":"unauthorized"]
        var late = wire
        #expect(throws:CodexFailure.failed) { _ = try late.receive(["id":2,"error":denied]) }
        #expect(throws:CodexFailure.login(.signedOut)) { _ = try wire.receive(["id":7,"error":denied]) }
        var running = try active(model:"chosen")
        _ = try running.receive(event("error",["threadId":"other","error":denied]))
        #expect(throws:CodexFailure.failed) { _ = try running.receive(["id":5,"error":denied]) }
    }

    @Test func commandOutputUsesOnlyVerifiedTurnAndCompleteBoundaries() throws {
        var wire = try active(commands:true)
        for frame in [item(phase:"commentary",id:"c"),chunk("click\n",id:"c"),
                      item("click\n",phase:"commentary",id:"c"),item(),chunk("pre"),chunk("ss #1"),
                      chunk("\r"),chunk("\ntext café"),chunk(" 🌤")] {
            _ = try wire.receive(frame)
            if (frame["params"] as? JSON)?["delta"] as? String == "\ntext café" {
                #expect(wire.takeOutput() == "press #1\r\n")
            } else { #expect(wire.takeOutput() == nil) }
        }
        let answer = "press #1\r\ntext café 🌤️"
        _ = try wire.receive(item(answer))
        #expect(wire.takeOutput() == "text café 🌤️\n")
        #expect(!wire.done && wire.text == answer)
        _ = try wire.receive(item(answer))
        #expect(wire.takeOutput() == nil)
        var extended = wire
        #expect(throws:CodexFailure.incompatible) { _ = try extended.receive(item(answer+"\nclick")) }
        _ = try wire.receive(completed)
        #expect(wire.takeOutput() == nil && wire.done)
    }

    @Test func unphasedOrInconsistentEventsCannotTriggerEarlyCommands() throws {
        var wire = try active(commands:true)
        _ = try wire.receive(item(phase:nil))
        _ = try wire.receive(chunk("click\n"))
        #expect(wire.takeOutput() == nil)
        var commentary = wire
        #expect(throws:CodexFailure.incompatible) { _ = try commentary.receive(item("click\n",phase:"commentary")) }
        _ = try wire.receive(item("click\n",phase:nil))
        #expect(wire.takeOutput() == nil)
        _ = try wire.receive(completed)
        #expect(wire.takeOutput() == "click\n")

        var waiting = try CodexExchange(TextTrial(model:"codex-default",text:"Fixture",speed:"Standard",effort:"low",
                                                  agentInstructions:AgentLoop.instructions))
        _ = waiting.beginOnWarmServer()
        _ = try waiting.receive(reply(2,["account":["type":"chatgpt"]]))
        _ = try waiting.receive(reply(3,started))
        _ = try waiting.receive(event("turn/started"))
        _ = try waiting.receive(item("press #1"))
        #expect(waiting.takeOutput() == nil)
        #expect(throws:CodexFailure.incompatible) { _ = try waiting.receive(reply(4,["turn":["id":"wrong"]])) }
        #expect(waiting.takeOutput() == nil)
    }

    @Test func duplicateDeltaNeedsFinalEvidenceBeforeAnotherKeyCanRun() throws {
        var wire = try active(commands:true)
        _ = try wire.receive(item())
        _ = try wire.receive(chunk("press a\n"))
        #expect(wire.takeOutput() == "press a\n")
        _ = try wire.receive(chunk("press a\n"))
        #expect(wire.takeOutput() == nil)
        var replay = wire
        #expect(throws:CodexFailure.incompatible) { _ = try replay.receive(item("press a\n")) }
        #expect(replay.takeOutput() == nil)
        _ = try wire.receive(item("press a\npress a\n"))
        #expect(wire.takeOutput() == "press a\n")
        _ = try wire.receive(completed)
        #expect(wire.takeOutput() == nil)
    }

    @Test func repeatedKeyStreamsTheSamePrefixInOneOrSplitDeltas() throws {
        let key = "press right\n"
        for chunks in [[key + key], [key, key], ["press ri", "ght\npress ", "right\n"]] {
            var wire = try active(commands:true)
            _ = try wire.receive(item())
            var early = [String]()
            for part in chunks {
                _ = try wire.receive(chunk(part))
                if let output = wire.takeOutput() { early.append(output) }
            }
            #expect(early == [key])
            #expect(wire.takeOutput() == nil)
            _ = try wire.receive(chunk("inspect\n"))
            #expect(wire.takeOutput() == nil)
            let answer = key + key + "inspect\n"
            _ = try wire.receive(item(answer))
            #expect(wire.takeOutput() == key + "inspect\n")
            _ = try wire.receive(item(answer))
            #expect(wire.takeOutput() == nil)
            _ = try wire.receive(completed)
            #expect(wire.done && wire.text == answer)
            #expect(wire.takeOutput() == nil)
        }
    }

    @Test func repeatOfEarlierDeltaKeepsExactUTF8AndCRLFBoundaries() throws {
        var wire = try active(commands:true)
        _ = try wire.receive(item())
        let first = "press right\n"
        _ = try wire.receive(chunk(first))
        #expect(wire.takeOutput() == first)
        let prefix = "text café 🌤️\r\npress left\r\n"
        let held = "press right\r\ninspect"
        _ = try wire.receive(chunk("text café 🌤️\r"))
        #expect(wire.takeOutput() == nil)
        _ = try wire.receive(chunk("\npress left\r\npress right\r\nins"))
        let output = wire.takeOutput()
        let early = try #require(output)
        #expect(early.utf8.elementsEqual(prefix.utf8))
        #expect(wire.takeOutput() == nil)
        let answer = first + prefix + held
        _ = try wire.receive(item(answer))
        #expect(wire.takeOutput() == held + "\n")
        _ = try wire.receive(completed)
        #expect(wire.text.utf8.elementsEqual(answer.utf8))
        #expect(wire.takeOutput() == nil)
    }

    @Test func replayOrCorrectionCannotReleaseAnyHeldCommands() throws {
        let key = "press right\n"
        let prefix = "text caf\u{e9}\n" + key
        var original = try active(commands:true)
        _ = try original.receive(item())
        _ = try original.receive(chunk(prefix + key + "inspect\n"))
        #expect(original.takeOutput() == prefix)
        // A shorter replay, an edit to the held suffix and a byte change
        // to the emitted prefix all contradict the original deltas.
        for correction in [prefix, prefix + "press left\ninspect\n", "text cafe\u{301}\n" + key + key + "inspect\n"] {
            var wire = original
            #expect(throws:CodexFailure.incompatible) { _ = try wire.receive(item(correction)) }
            #expect(wire.takeOutput() == nil && !wire.done)
            #expect(throws:CodexFailure.incompatible) { _ = try wire.receive(completed) }
        }
        #expect(throws:CodexFailure.interrupted) { _ = try original.receive(completed) }
        #expect(original.takeOutput() == nil)
    }

    @Test func repeatedLineCannotPromoteBareCRorBypassTheLineLimit() throws {
        let oversized = (1...81).map { "press #\($0)\n" }.joined()
        for answer in ["press a\rpress a\n", "press a\u{2028}press a\n", oversized] {
            var wire = try active(commands:true)
            _ = try wire.receive(item())
            _ = try wire.receive(chunk(answer))
            #expect(wire.takeOutput() == nil)
            _ = try wire.receive(item(answer))
            #expect(wire.takeOutput() == answer)
        }
    }

    @Test func partialCommandNeverBecomesReadyOnFailureAndPlainTextStaysExact() throws {
        var broken = try active(commands:true)
        _ = try broken.receive(item())
        _ = try broken.receive(chunk("press #1"))
        #expect(broken.takeOutput() == nil)
        #expect(throws:CodexFailure.interrupted) { _ = try broken.receive(completed) }
        #expect(broken.takeOutput() == nil)
        var cr = try active(commands:true)
        _ = try cr.receive(item("click\r"))
        #expect(cr.takeOutput() == "click\r")
        var plain = try active()
        _ = try plain.receive(item())
        _ = try plain.receive(chunk("an"))
        #expect(plain.takeOutput() == "an")
        _ = try plain.receive(item("answer"))
        #expect(plain.takeOutput() == "swer")
        _ = try plain.receive(completed)
        #expect(plain.takeOutput() == nil)
    }

    @Test func completedCommandWithoutLFActsBeforeTurnEndButOnlyOnce() async throws {
        try await AgentLoopTests().usingStore { store in
            let world = SimulatedDesktop()
            var acknowledged = false
            let loop = AgentLoop(world:world,store:store,limit:2) { _,trial,emit in
                if world.frames == 1 {
                    #expect(trial.agentInstructions == AgentLoop.instructions)
                    var wire = try self.active(commands:true)
                    for frame in [self.item(),self.chunk("press #1")] {
                        _ = try wire.receive(frame)
                        #expect(wire.takeOutput() == nil)
                    }
                    #expect(world.performed.isEmpty)
                    _ = try wire.receive(self.item("press #1"))
                    let output=wire.takeOutput()
                    let boundary = try #require(output)
                    emit(boundary,0)
                    for _ in 0..<100 where world.performed.isEmpty {try await Task.sleep(for:.milliseconds(2))}
                    #expect(world.performed.map{$0.options["element"]} == ["1"] && !wire.done)
                    _ = try wire.receive(self.item("press #1"))
                    #expect(wire.takeOutput() == nil)
                    _ = try wire.receive(self.completed)
                    acknowledged = wire.done
                } else {
                    #expect(acknowledged)
                    emit("finish [done] Changed\n",0)
                }
                return nil
            }
            let result = try await loop.run("Choose the control",spoken:false)
            #expect(result.completed && result.calls == 2 && world.performed.count == 1)
        }
    }

    @Test func onlySafeThreadsAndBoundedCommandItemsAreAccepted() throws {
        for value:Any in [true,"true",NSNull()] as [Any] {
            var unsafe = started
            unsafe["sandbox"] = ["type":"readOnly","networkAccess":value] as JSON
            #expect(throws:CodexFailure.incompatible) { _ = try CodexExchange.isolatedThread(unsafe) }
        }
        var wire = try active(commands:true)
        _ = try wire.receive(item())
        #expect(throws:ComposerFailure.tooLarge) {
            _ = try wire.receive(chunk("click\n"+String(repeating:"x",count:65_537)))
        }
        #expect(wire.takeOutput() == nil)
        #expect(throws:CodexFailure.incompatible) { _ = try CodexExchange(trial(),workerTurn:Int.max) }
    }

    @Test func malformedCurrentDeltasCannotJoinFragmentsOrReleaseQueuedCommands() throws {
        let initial = try active(commands:true)
        for invalid in [item(), event("item/agentMessage/delta",["itemId":"a","delta":false]),
                        event("item/agentMessage/delta",["itemId":"a"]), event("item/agentMessage/delta",["delta":"x"])] {
            var wire = initial
            _ = try wire.receive(item())
            _ = try wire.receive(chunk("move 25,25\npre"))
            #expect(throws:CodexFailure.incompatible) { _ = try wire.receive(invalid) }
            #expect(wire.takeOutput() == nil)
            #expect(throws:CodexFailure.incompatible) { _ = try wire.receive(chunk("ss #1\n")) }
            #expect(wire.takeOutput() == nil && !wire.done && wire.interrupt != nil)
        }
    }

    @Test func warmTurnUsesFreshRequestIDsAndVerifiesTerraBeforeImages() throws {
        var wire = try CodexExchange(trial(Data([255,216,1,255,217])),model:"gpt-6.1-terra",workerTurn:1)
        #expect(wire.beginOnWarmServer()["id"] as? Int == 7)
        var stale = wire
        #expect(throws:CodexFailure.failed) { _ = try stale.receive(reply(2,["account":["type":"chatgpt"]])) }
        let outbound = try wire.receive(reply(7,["account":["type":"chatgpt"]]))
        #expect(outbound.first?["id"] as? Int == 8)
        let settings = try #require(outbound.first?["params"] as? JSON)
        #expect(settings["model"] as? String == "gpt-6.1-terra" && settings["input"] == nil)
        var wrong = wire
        #expect(throws:CodexFailure.model) { _ = try wrong.receive(reply(8,started)) }
        var resolved = started
        resolved["model"] = "gpt-6.1-terra"
        let turn = try wire.receive(reply(8,resolved))
        #expect(turn.first?["id"] as? Int == 9)
        _ = try wire.receive(reply(9,["turn":["id":"turn"]]))
        #expect(wire.interrupt?["id"] as? Int == 10)
    }

    private actor FixtureWorker: CodexWorker {
        private(set) var running = false
        private(set) var starts = 0
        private(set) var models:[String?] = []
        private(set) var streaming:[Bool] = []
        private let failure:CodexFailure?
        private let wait:AsyncStream<Void>?
        private let entered:AsyncStream<Void>.Continuation?
        init(failure:CodexFailure? = nil,wait:AsyncStream<Void>? = nil,entered:AsyncStream<Void>.Continuation? = nil) {
            self.failure=failure
            self.wait=wait
            self.entered=entered
        }
        func prime() { starts += 1; running = true }
        func finish() { running = false }
        func run(_ trial:TextTrial,model:String?,delta:ComposerSession.Delta?) async throws -> (String,Bool) {
            models.append(model)
            streaming.append(delta != nil)
            entered?.yield(())
            if let failure {throw failure}
            if let wait { for await _ in wait {break} }
            try Task.checkCancellation()
            await delta?("reply",0)
            return ("reply",true)
        }
    }

    private actor InterruptedStartup: CodexWorker {
        let entered:AsyncStream<Void>.Continuation
        let gate:AsyncStream<Void>
        private(set) var runs = 0
        var running:Bool {false}
        init(entered:AsyncStream<Void>.Continuation,gate:AsyncStream<Void>) {
            self.entered = entered
            self.gate = gate
        }
        func prime() async throws {
            entered.yield(())
            for await _ in gate {break}
            // Simulate EOF racing a cancellation during initialize.
            throw CodexFailure.interrupted
        }
        func finish() {}
        func run(_ trial:TextTrial,model:String?,delta:ComposerSession.Delta?) async throws -> (String,Bool) {
            runs += 1
            throw CodexFailure.failed
        }
    }

    @Test func cancelledWarmCheckoutWinsOverStartupFailureAndNextCheckoutIsFresh() async throws {
        let (events,entered) = AsyncStream<Void>.makeStream()
        let (gate,release) = AsyncStream<Void>.makeStream()
        let interrupted = InterruptedStartup(entered:entered,gate:gate)
        let next = FixtureWorker()
        var made = 0
        let pool = CodexWorkerPool {
            made += 1
            if made == 1 {return interrupted}
            return next
        }
        let request = Task { @MainActor in
            pool.prewarm()
            return try await pool.run(trial(),model:"chosen",delta:nil)
        }
        defer {entered.finish();release.finish();request.cancel();pool.discardIdle()}
        for await _ in events {break}
        request.cancel()
        release.finish()
        await #expect(throws:CancellationError.self) { _ = try await request.value }
        #expect(made == 1)
        #expect(await interrupted.runs == 0)
        let result = try await pool.run(trial(),model:"chosen",delta:nil)
        #expect(result == "reply" && made == 2)
        #expect(await next.models == ["chosen"])
    }

    @Test func completionOnlyCheckoutDoesNotMuteTheNextStreamingTurn() async throws {
        let worker=FixtureWorker()
        let pool=CodexWorkerPool {worker}
        defer {pool.discardIdle()}
        var pieces=[String]()
        let first=try await pool.run(trial(),model:"gpt-6.1-terra",delta:nil)
        let second=try await pool.run(trial(),model:nil) {piece,_ in pieces.append(piece)}
        #expect(first == "reply" && second == first && pieces == [second])
        #expect(await worker.streaming == [false,true])
        #expect(await worker.models == ["gpt-6.1-terra",nil])
        #expect(await worker.starts == 1)
    }

    @Test func cancellingCompletionOnlyCheckoutCannotReturnOrRetry() async throws {
        let (waiting,gate)=AsyncStream<Void>.makeStream()
        let (started,entered)=AsyncStream<Void>.makeStream()
        let worker=FixtureWorker(wait:waiting,entered:entered)
        let pool=CodexWorkerPool {worker}
        let task=Task {
            defer {entered.finish()}
            return try await pool.run(trial(),model:nil,delta:nil)
        }
        defer {gate.finish();task.cancel();pool.discardIdle()}
        for await _ in started {break}
        try #require(await worker.streaming == [false])
        task.cancel()
        do {_=try await task.value;Issue.record("Cancelled completion returned text")} catch is CancellationError {}
        #expect(await worker.starts == 1)
        #expect(await worker.models.count == 1)
    }

    @Test func completionOnlyExchangeStillRequiresAuthoritativeTextAndTurnEnd() throws {
        let answer = #"{"finish":"answer","message":"café 🌤"}"#
        var streamed=try active()
        var finalOnly=streamed
        var parts=[String]()
        for frame in [item(),chunk(#"{"finish":"answer","#),chunk(#""message":"café"#),item(answer),completed] {
            _=try streamed.receive(frame)
            if let part=streamed.takeOutput() {parts.append(part)}
            _=try finalOnly.receive(frame)
            #expect(streamed.done == finalOnly.done)
            #expect(streamed.text.utf8.elementsEqual(finalOnly.text.utf8))
        }
        #expect(finalOnly.done && finalOnly.text == answer)
        #expect(parts.count == 3 && parts.joined() == answer)
        var partial=try active()
        _=try partial.receive(item())
        _=try partial.receive(chunk(answer))
        var inconsistent=partial
        #expect(throws:CodexFailure.incompatible) {_=try inconsistent.receive(item("different"))}
        #expect(throws:CodexFailure.interrupted) {_=try partial.receive(completed)}
        #expect(!partial.done && !inconsistent.done)
    }

    @Test func parallelTurnsOwnDifferentWorkersAndCancellingOneLeavesTheOtherUsable() async throws {
        let (waiting,gate) = AsyncStream<Void>.makeStream()
        let first = FixtureWorker(wait:waiting), second = FixtureWorker()
        var made = 0
        let pool = CodexWorkerPool {
            made += 1
            return made == 1 ? first : second
        }
        let active = Task { try await pool.run(trial(),model:"gpt-6.1-terra") {_,_ in
            Issue.record("Cancelled worker delivered output")
        }}
        defer {gate.finish();active.cancel();pool.discardIdle()}
        for _ in 0..<100 {
            if await !first.models.isEmpty {break}
            try await Task.sleep(for:.milliseconds(2))
        }
        try #require(await first.models == ["gpt-6.1-terra"])
        _ = try await pool.run(trial(),model:nil) {_,_ in}
        active.cancel()
        do {_ = try await active.value; Issue.record("Cancelled request completed")} catch is CancellationError {}
        _ = try await pool.run(trial(),model:"gpt-6.3-astra") {_,_ in}
        #expect(made == 2)
        #expect(await first.models == ["gpt-6.1-terra"])
        #expect(await second.models == [nil,"gpt-6.3-astra"])
    }

    @Test func prewarmCoalescesAndRechecksTheChoiceOnEveryExclusiveCheckout() async throws {
        var workers = [FixtureWorker]()
        let pool = CodexWorkerPool {
            let worker = FixtureWorker()
            workers.append(worker)
            return worker
        }
        defer { pool.discardIdle() }
        pool.prewarm()
        pool.prewarm()
        #expect(workers.count == 1)
        let first = try #require(workers.first)
        #expect(await first.models.isEmpty)
        let choices:[String?] = ["gpt-6.1-terra",nil,"gpt-6.3-astra"]
        for choice in choices {
            _ = try await pool.run(trial(),model:choice) { _,_ in }
        }
        #expect(workers.count == 1)
        #expect(await first.starts == 1)
        #expect(await first.models == choices)
        await first.finish()
        _ = try await pool.run(trial(),model:nil) { _,_ in }
        #expect(workers.count == 2)
        #expect(await first.models == choices)
        #expect(await workers[1].models == [nil])
    }

    @Test func loginFailureRetiresReadyCatalogAndAnOlderProbeCannotRestoreIt() async throws {
        let rejected=FixtureWorker(failure:.login(.signedOut)), fresh=FixtureWorker()
        var made=0
        let pool=CodexWorkerPool { made+=1; return made==1 ? rejected:fresh }
        defer {pool.discardIdle()}
        let access=CodexAvailability(pool:pool)
        await access.check { .known(.ready) }
        let original=try #require(access.catalogID)
        pool.prewarm()
        await access.check {
            await #expect(throws:CodexFailure.login(.signedOut)) {
                try await pool.run(self.trial(),model:"chosen",delta:nil)
            }
            return .known(.ready)
        }
        #expect(access.result == .known(.signedOut) && access.catalogID == nil)
        #expect(!access.allows(AgentProfile.codex.id))
        #expect(made == 1)
        #expect(await rejected.models == ["chosen"])
        await access.check { .known(.ready) }
        #expect(access.ready && access.catalogID != original && made == 1)
        _ = try await pool.run(trial(),model:"chosen",delta:nil)
        #expect(made == 2)
        #expect(await fresh.models == ["chosen"])
    }

    @Test func unavailableModelDoesNotClearLoginOrRunTheDefault() async throws {
        let rejected=FixtureWorker(failure:.model), fresh=FixtureWorker()
        var made=0
        let pool=CodexWorkerPool { made+=1; return made==1 ? rejected:fresh }
        defer {pool.discardIdle()}
        let access=CodexAvailability(pool:pool)
        await access.check { .known(.ready) }
        await #expect(throws:CodexFailure.model) {
            try await pool.run(trial(),model:"chosen",delta:nil)
        }
        #expect(access.ready && made == 1)
        #expect(await rejected.models == ["chosen"])
        _ = try await pool.run(trial(),model:nil,delta:nil) // A new, explicit request.
        #expect(await fresh.models == [nil])
    }

    @Test func failedExchangeIsNeverRetriedAndInvalidatedWorkersCannotRepark() async throws {
        var made = 0
        let first = FixtureWorker(failure:.interrupted)
        let pool = CodexWorkerPool {
            made += 1
            return made == 1 ? first : FixtureWorker()
        }
        defer { pool.discardIdle() }
        pool.prewarm()
        do {
            _ = try await pool.run(trial(),model:nil) {_,_ in}
            Issue.record("Failed worker was retried")
        } catch CodexFailure.interrupted {}
        #expect(made == 1)
        #expect(await first.models.count == 1)
        _ = try await pool.run(trial(),model:nil) {_,_ in pool.discardIdle()}
        pool.prewarm()
        #expect(made == 3)
    }

    @Test func pipeFindsLFInSlicedAndCompactedFragments() throws {
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        let reader = pipe.fileHandleForReading.fileDescriptor
        var wire = CodexPipe()
        func append(_ bytes: Data) throws {
            let target = wire.buffer.count + bytes.count
            try pipe.fileHandleForWriting.write(contentsOf:bytes)
            while wire.buffer.count < target {
                try #require(try wire.read(from:reader,limit:1024) == true)
            }
        }

        #expect(wire.line() == nil)
        let prefix = Data(repeating:65,count:127)
        try append(prefix + Data("\n\ncafé".utf8))
        #expect(wire.line() == prefix)
        #expect(wire.line() == Data())
        #expect(wire.buffer.startIndex > 0)
        #expect(wire.line() == nil)
        #expect(wire.line() == nil)
        try append(Data("\r\nnext".utf8))
        #expect(wire.line() == Data("café\r".utf8))
        #expect(wire.line() == nil)
        wire.compact()
        try append(Data("\nlast\n".utf8))
        #expect(wire.line() == Data("next".utf8))
        #expect(wire.line() == Data("last".utf8))
        #expect(wire.line() == nil && wire.buffer.isEmpty)
    }

    @Test @concurrent nonisolated func nonblockingPipeCarriesFragmentedLinesAndBackpressureWithoutNetwork() async throws {
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        let reader = pipe.fileHandleForReading.fileDescriptor, writer = pipe.fileHandleForWriting.fileDescriptor
        try #require(fcntl(reader,F_SETFL,O_NONBLOCK) != -1 && fcntl(writer,F_SETFL,O_NONBLOCK) != -1)
        try #require(fcntl(writer,F_SETNOSIGPIPE,1) != -1)
        let first = Data(repeating:65,count:512*1024)
        let bytes = first + Data("\n\nnext\nend".utf8)
        let deadline = ContinuousClock.now.advanced(by:.seconds(5))
        var wire = CodexPipe(), lines = [Data]()
        #expect(try wire.read(from:reader,limit:bytes.count) == nil)
        let send = Task { try await CodexPipe.write(bytes,to:writer,until:deadline) }
        defer { send.cancel() }
        while lines.count < 3 || wire.buffer.count < 3 {
            if let read = try wire.read(from:reader,limit:bytes.count) {
                try #require(read)
                while let value = wire.line() {lines.append(value)}
            } else {try await CodexPipe.waitForRead(reader,until:deadline)}
        }
        try await send.value
        #expect(lines == [first,Data(),Data("next".utf8)])
        wire.compact()
        #expect(wire.buffer.startIndex == 0)
        #expect(wire.buffer == Data("end".utf8))
        try pipe.fileHandleForWriting.write(contentsOf:Data("ing\n".utf8))
        #expect(try wire.read(from:reader,limit:64) == true)
        #expect(wire.line() == Data("ending".utf8))
        try pipe.fileHandleForWriting.close()
        try await CodexPipe.waitForRead(reader,until:deadline)
        #expect(try wire.read(from:reader,limit:bytes.count) == false)
    }

    @Test func pipeReadinessHonorsDeadlineCancellationAndBufferLimit() async throws {
        let pipe = Pipe()
        defer { try? pipe.fileHandleForReading.close(); try? pipe.fileHandleForWriting.close() }
        let reader = pipe.fileHandleForReading.fileDescriptor
        do {
            try await CodexPipe.waitForRead(reader,until:.now.advanced(by:.milliseconds(20)))
            Issue.record("Empty pipe reported readable")
        } catch CodexFailure.timeout {}
        let wait = Task { try await CodexPipe.waitForRead(reader,until:.now.advanced(by:.seconds(3))) }
        try await Task.sleep(for:.milliseconds(10))
        wait.cancel()
        do { try await wait.value; Issue.record("Cancelled read continued") } catch is CancellationError {}
        try pipe.fileHandleForWriting.write(contentsOf:Data("1234\n".utf8))
        var wire = CodexPipe()
        #expect(throws:ComposerFailure.tooLarge) { _ = try wire.read(from:reader,limit:4) }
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

    @Test func brokenNpmInstallDoesNotMaskBundledCodex() async throws {
        let bundle = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let launcher = URL(fileURLWithPath:"/fixture/npm/bin/codex.js",isDirectory:false)
        let paths = ["/fixture/bin/codex","/fixture/link/codex",bundle]
        let candidates = CodexPlanner.nativeCandidates(paths,resolve:{ url in
            paths.prefix(2).contains(url.path) ? launcher : url
        },executable:{ url in
            url.path.hasPrefix("/fixture/npm/vendor/") || url.path == bundle
        })
        try #require(candidates.count == 2)
        #expect(candidates[0].path.hasSuffix("/codex/codex"))
        #expect(candidates[1].path == bundle && !candidates.contains(launcher))
        let (chosen,state) = try await CodexStartup.choose(candidates,budget:.seconds(8)) { url,_ in
            let broken = url == candidates[0]
            let output = broken ? "Missing native dependency" : "Logged in using ChatGPT"
            return try CodexLogin.checkedStatus(Data(output.utf8),exit:broken ? 1 : 0)
        }
        #expect(chosen.path == bundle && state == .ready)
        #expect(CodexStartup.ordered(candidates,preferred:chosen) == [chosen])
        // Removing a formerly selected app must never revive a cached path.
        #expect(CodexStartup.ordered([candidates[0]],preferred:chosen) == [candidates[0]])
    }

    @Test func explicitLoginResultsAndRefusalsNeverSelectAnotherInstallation() async throws {
        let first = URL(fileURLWithPath:"/fixture/first",isDirectory:false)
        let other = URL(fileURLWithPath:"/fixture/other",isDirectory:false)
        let cases:[(String,Int32,CodexLogin)] = [("Not logged in",1,.signedOut),
            ("Logged in using an API key",1,.apiKey),("Unknown account",0,.unknown),
            ("Logged in with ChatGPT",0,.ready)]
        for (line,exit,expected) in cases {
            let (url,state) = try await CodexStartup.choose([first,other],budget:.seconds(8)) { _,_ in
                try CodexLogin.checkedStatus(Data(line.utf8),exit:exit)
            }
            #expect(url == first && state == expected)
        }
        for reason:CodexFailure in [.login(.apiKey),.login(.signedOut),.model,.accountDefault,.tool,.failed] {
            await #expect(throws:reason) {
                _ = try await CodexStartup.choose([first,other],budget:.seconds(12)) { url,_ in
                    if url == first {throw reason}
                    return true
                }
            }
        }
    }

    @Test func unusableHandshakeAdvancesOnlyWithinStartupBudget() async throws {
        let first = URL(fileURLWithPath:"/fixture/old",isDirectory:false)
        let second = URL(fileURLWithPath:"/fixture/new",isDirectory:false)
        for issue:CodexFailure in [.launch,.interrupted,.timeout,.incompatible] {
            let (winner,deadline) = try await CodexStartup.choose([first,second],budget:.seconds(12)) { url,end in
                if url == first {throw issue}
                return end
            }
            #expect(winner == second && deadline <= ContinuousClock.now.advanced(by:.seconds(12)))
        }
        await #expect(throws:CodexFailure.timeout) {
            _ = try await CodexStartup.choose([first,second],budget:.zero) { _,_ in true }
        }
        await #expect(throws:CodexFailure.missing) {
            _ = try await CodexStartup.choose([],budget:.seconds(8)) { _,_ in true }
        }
    }

    @Test func cancellationWinsOverFailedStartupBeforeAnySecondCandidate() async throws {
        let first = URL(fileURLWithPath:"/fixture/first",isDirectory:false)
        let second = URL(fileURLWithPath:"/fixture/second",isDirectory:false)
        let lookup = Task {
            try await CodexStartup.choose([first,second],budget:.seconds(8)) { url,_ in
                if url == first {
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw CodexFailure.interrupted
                }
                Issue.record("A cancelled search started another CLI")
                return true
            }
        }
        await #expect(throws:CancellationError.self) { _ = try await lookup.value }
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
        var approval = wire, tool = wire
        #expect(wire.interrupt?["method"] as? String == "turn/interrupt")
        #expect(wire.interrupt?["params"] as? [String: String] == ["threadId": "thread", "turnId": "turn"])
        #expect(throws: CodexFailure.tool) {
            _ = try approval.receive(["id": 99, "method": "item/commandExecution/requestApproval"])
        }
        #expect(throws: CodexFailure.tool) {
            _ = try tool.receive(event("item/started", ["item": ["type": "mcpToolCall", "id": "m"]]))
        }
        #expect(throws: CodexFailure.failed) {
            _ = try wire.receive(event("turn/completed", ["turn": ["id": "turn", "status": "failed"]]))
        }
        #expect(!wire.done && wire.text.isEmpty && approval.interrupt != nil && tool.interrupt != nil)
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
