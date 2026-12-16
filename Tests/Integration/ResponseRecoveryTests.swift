import Foundation
import Testing
@testable import AssistantCore

struct ResponseRecoveryTests {
    @Test func finalOnlyAndTailRecovery() throws {
        let final = #"data: {"type":"response.completed","response":{"status":"completed","service_tier":"fast","output":[{"type":"reasoning"},{"type":"message","content":[{"type":"output_text","text":"Test result."}]}]}}"#
        var only = TrialStream()
        let entire = try only.append(final)
        #expect(entire == "Test result.")
        #expect(only.done && only.tier == "fast")
        var partial = TrialStream()
        _ = try partial.append(#"data: {"type":"response.output_text.delta","delta":"Test "}"#)
        let tail = try partial.append(final)
        #expect(tail == "result.")
        #expect(partial.answer == "Test result.")
        let repeatTerminal = try partial.append(final)
        #expect(repeatTerminal == nil)
    }

    @Test func partDoneRequiresATerminalEvent() throws {
        var stream = TrialStream()
        let pending = try stream.append(#"data: {"type":"response.output_text.done","text":"ok"}"#)
        #expect(pending == nil && !stream.done)
        let complete = try stream.append(#"data: {"type":"response.completed","response":{"status":"completed"}}"#)
        #expect(complete == "ok" && stream.done)
    }

    @Test func statusAndCodesAreSafeAndSpecific() {
        let samples:[(String,ComposerFailure)] = [
            (#"{"type":"response.failed","response":{"error":{"code":"insufficient_quota","message":"private sample"}}}"#,.quota),
            (#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#,.cutoff),
            (#"{"type":"response.completed","response":{"status":"incomplete","incomplete_details":{"reason":"content_filter"}}}"#,.filtered),
            (#"{"type":"response.completed","response":{"status":"completed","output":[]}}"#,.noOutput),
            (#"{"type":"error","code":"invalid_api_key"}"#,.forbidden),
            (#"{"type":"error","error":{"type":"server_error"}}"#,.service),
            (#"{"type":"error","error":{"code":"model_not_found","type":"invalid_request_error"}}"#,.model),
            (#"{"type":"error","error":{"code":"unsupported_parameter"}}"#,.unsupported),
            (#"{"type":"response.failed","response":{"error":{"code":"rate_limit_exceeded"}}}"#,.limited),
            ("{",.malformed)
        ]
        for (data,expected) in samples {
            var stream = TrialStream()
            #expect(throws:expected) { try stream.append("data: " + data) }
            #expect(!expected.localizedDescription.contains("private sample"))
            #expect(!stream.done)
        }
    }

    @Test func onlyOneSafeRetry() throws {
        let text = TextTrial(model:"gpt-6.1-terra",text:"hi",speed:"Fast",effort:"none")
        let drawing = TextTrial(model:text.model,text:"Draw something",speed:"Fast",effort:"none",drawing:.diagram)
        let image = TextTrial(model:text.model,text:"Look",speed:"Fast",effort:"none",image:Data([255,216,255,217]))
        for error:ComposerFailure in [.service,.cutoff,.noOutput,.interrupted] {
            #expect(text.shouldRetry(error,attempt:0,hasOutput:false))
            #expect(!text.shouldRetry(error,attempt:0,hasOutput:true))
            #expect(drawing.shouldRetry(error,attempt:0,hasOutput:true))
            #expect(!image.shouldRetry(error,attempt:0,hasOutput:false))
            #expect(!drawing.shouldRetry(error,attempt:1,hasOutput:false))
        }
        for error:ComposerFailure in [.quota,.limited,.forbidden,.refused,.filtered,.invalid,.model,.unsupported] {
            #expect(!text.shouldRetry(error,attempt:0,hasOutput:false))
        }
        #expect(!text.shouldRetry(CancellationError(),attempt:0,hasOutput:false))
        let old = try #require(JSONSerialization.jsonObject(with:drawing.body()) as? [String:Any])
        let next = try #require(JSONSerialization.jsonObject(with:drawing.body(retry:true)) as? [String:Any])
        #expect((old["max_output_tokens"] as? Int ?? 0) < (next["max_output_tokens"] as? Int ?? 0))
    }

    @Test func diagramsAndWireframesUseDifferentStrictSchemas() throws {
        for kind:TextTrial.Drawing in [.diagram,.solid] {
            let trial = TextTrial(model:"gpt-6.1-terra",text:"Draw",speed:"Fast",effort:"none",drawing:kind)
            let json = try #require(JSONSerialization.jsonObject(with:trial.body()) as? [String:Any])
            let format = try #require((json["text"] as? [String:Any])?["format"] as? [String:Any])
            let schema = try #require(format["schema"] as? [String:Any])
            #expect(format["type"] as? String == "json_schema")
            #expect(format["strict"] as? Bool == true)
            #expect(schema["additionalProperties"] as? Bool == false)
            let required = try #require(schema["required"] as? [String])
            #expect(required == (kind == .diagram ? ["marks","summary"] : ["edges","summary","vertices"]))
            #expect(json["service_tier"] as? String == "fast")
        }
    }
}
