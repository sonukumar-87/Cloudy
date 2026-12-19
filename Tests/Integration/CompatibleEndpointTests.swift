import Foundation
import Synchronization
import Testing
@testable import AssistantCore
#if SWIFT_PACKAGE
@testable import DesktopAssistant
#endif

/// Only installed in each test's ephemeral session. No process-wide URLProtocol
/// registration, listening sockets, DNS, stored settings or real service requests.
private final class CompatibleMock: URLProtocol, @unchecked Sendable {
    enum Reply: Sendable {
        case http(Int, String, [Data], holdOpen: Bool = false, delivered: AsyncStream<Void>.Continuation? = nil)
        case redirect, differentURL, disconnected

        static func stream(_ text: String) -> Reply {
            .http(200, "text/event-stream; charset=utf-8", [Data(text.utf8)])
        }

        static func catalog(_ text: String) -> Reply {
            .http(200, "application/json; charset=utf-8", [Data(text.utf8)])
        }
    }

    private static let reply = Mutex<Reply?>(nil)
    private static let captured = Mutex<[URLRequest]>([])
    static var requests: [URLRequest] { captured.withLock { $0 } }

    static func run<T>(_ response: Reply, _ operation: () async throws -> T) async rethrows -> T {
        captured.withLock { $0 = [] }
        reply.withLock { $0 = response }
        defer { reply.withLock { $0 = nil } }
        return try await CompatibleEndpoint.$protocolClass.withValue(CompatibleMock.self, operation: operation)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var sent = request
        if sent.httpBody == nil, let stream = sent.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            sent.httpBody = data
        }
        let count = Self.captured.withLock { requests in
            requests.append(sent)
            return requests.count
        }
        guard count == 1, let reply = Self.reply.withLock({ $0 }), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let other = URL(string: "https://elsewhere.invalid/fixture")!
        switch reply {
        case .http(let status, let mime, let chunks, let holdOpen, let delivered):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": mime, "Set-Cookie": "fixture=test"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
            delivered?.yield(())
            if !holdOpen { client?.urlProtocolDidFinishLoading(self) }
        case .redirect:
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil,
                                           headerFields: ["Location": other.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: other), redirectResponse: response)
            // A declined redirect leaves the original HTTP response to consume.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .differentURL:
            let response = HTTPURLResponse(url: other, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"data":[{"id":"foreign"}]}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .disconnected:
            let error = URLError(.networkConnectionLost, userInfo: [NSLocalizedDescriptionKey: "sensitive-fixture"])
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

@Suite(.serialized)
struct CompatibleEndpointTests {
    private typealias Mock = CompatibleMock
    private typealias Failure = CompatibleEndpoint.Failure
    private let delta = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"ok\"}}]}\n\n"
    private let done = "data: [DONE]\n\n"

    @Test func canonicalBasePathsAndLoopback() throws {
        for value in ["http://127.0.0.1:11434/v1", "http://127.0.0.1:1234/v1", "http://[::1]:8080/v1"] {
            let endpoint = try CompatibleEndpoint(baseURL: value + "/")
            #expect(endpoint.isLocal)
            #expect(endpoint.baseURL == value)
            #expect(try Set([endpoint, CompatibleEndpoint(baseURL: value)]).count == 1)
        }
        for value in ["https://openrouter.ai/api/v1", "https://api.groq.com/openai/v1",
                      "https://generativelanguage.googleapis.com/v1beta/openai", "https://provider.invalid:8443/MyModel/v1"] {
            let endpoint = try CompatibleEndpoint(baseURL: value + "/")
            #expect(!endpoint.isLocal)
            #expect(endpoint.baseURL == value)
        }
        #expect(try CompatibleEndpoint(baseURL: "HTTPS://PROVIDER.INVALID/v1/").baseURL == "https://provider.invalid/v1")
    }

    @Test func invalidAddressesNeverBecomeRequests() {
        let values = [
            "", "invalid", "file:///tmp/test", "ftp://provider.invalid", "//provider.invalid/v1",
            "http://localhost:1234/v1", "http://127.0.0.1", "http://[::1]", "http://[::]:8080",
            "http://127.1:8080", "http://2130706433:80", "http://127.0.0.1.provider.invalid:80",
            "http://0.0.0.0:80", "http://192.168.0.1:1234", "http://example.invalid:8080",
            "http://127.0.0.1:0/v1", "http://127.0.0.1:65536/v1", "http://127.0.0.1:80@host.invalid",
            "https://127.0.0.1:8888", "https://localhost:8080", "https://provider.invalid:/v1",
            "https://user:pass@provider.invalid", "https://@provider.invalid", "https://provider.invalid?",
            "https://provider.invalid/v1?key=value", "https://provider.invalid/#",
            "https://provider.invalid/a/../v1", "https://provider.invalid/%2f%2e", "https://provider.invalid//v1",
            "https://provider.invalid\\other", "https://provider.invalid/\n", "https://provider.invalid/path here"
        ]
        for value in values {
            #expect(throws: Failure.endpoint) { try CompatibleEndpoint(baseURL: value) }
        }
    }

    @Test func discoverModelsWithoutKeysOrProviderSpecificFiltering() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "http://127.0.0.1:11434/v1/")
        let body = #"""
        {"data":[{"id":"qwen2.5vl:7b"},{"id":"acme/vision:free"},{"id":"qwen2.5vl:7b"},
                 {"id":""},{"id":"line\nbreak"},{"id":"LLM-Q4_K_M.gguf"}]}
        """#
        let ids = try await Mock.run(.catalog(body)) { try await endpoint.models(key: nil) }
        #expect(ids == ["LLM-Q4_K_M.gguf", "acme/vision:free", "qwen2.5vl:7b"])
        let request = try #require(Mock.requests.first)
        #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/models")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(!request.httpShouldHandleCookies)
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.httpBody == nil)
    }

    @Test func openRouterCatalogIsPublicAndFiltersByInputAndTextOutput() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "HTTPS://OPENROUTER.AI/api/v1/")
        #expect(endpoint.isOpenRouter && !endpoint.isLocal)
        let body = #"""
        {"data":[
          {"id":"vendor/vision","architecture":{"input_modalities":["text","image"],"output_modalities":["image","text"]}},
          {"id":"vendor/text","architecture":{"input_modalities":["text"],"output_modalities":["text"]}},
          {"id":"vendor/vision","architecture":{"input_modalities":["text","image"],"output_modalities":["text"]}},
          {"id":"vendor/art","architecture":{"input_modalities":["text","image"],"output_modalities":["image"]}},
          {"id":"vendor/image-only","architecture":{"input_modalities":["image"],"output_modalities":["text"]}},
          {"id":"vendor/unknown"},{"id":"bad id","architecture":{"input_modalities":["image"],"output_modalities":["text"]}}
        ]}
        """#
        for key in [nil, "fixture-token"] {
            let catalog = try await Mock.run(.catalog(body)) { try await endpoint.catalog(key: key) }
            #expect(catalog.text == ["vendor/text", "vendor/vision"])
            #expect(catalog.images == ["vendor/vision"])
            #expect(Mock.requests.count == 1)
            let request = try #require(Mock.requests.first)
            #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/models")
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        }
    }

    @Test func openRouterTextOnlyCatalogAllowsAnEmptyImagePickerAndManualModel() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: CompatibleEndpoint.openRouterBaseURL)
        let body = #"{"data":[{"id":"text","architecture":{"input_modalities":["text"],"output_modalities":["text"]}}]}"#
        let ids = try await Mock.run(.catalog(body)) { try await endpoint.models(key: nil, requiresImages: true) }
        #expect(ids.isEmpty)
        for key in [nil, ""] {
            _ = await Mock.run(.stream(delta + done)) {
                await #expect(throws: Failure.access) {
                    try await endpoint.stream(key: key, model: "vendor/manual", instructions: "", input: "Hi", images: []) { _ in }
                }
            }
            #expect(Mock.requests.isEmpty)
        }
        let response = try await Mock.run(.stream(delta + done)) {
            try await endpoint.stream(key: "fixture-token", model: "vendor/manual", instructions: "", input: "Hi", images: []) { _ in }
        }
        #expect(response == "ok")
        let request = try #require(Mock.requests.first)
        #expect(request.url?.path == "/api/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
    }

    @Test func otherCompatibleRootsKeepTheirCatalogAuthenticationAndIDs() async throws {
        for root in ["https://openrouter.ai.invalid/api/v1", "https://openrouter.ai/custom/v1",
                     "https://openrouter.ai:8443/api/v1"] {
            let endpoint = try CompatibleEndpoint(baseURL: root)
            #expect(!endpoint.isOpenRouter)
            let ids = try await Mock.run(.catalog(#"{"data":[{"id":"custom","architecture":"other"}]}"#)) {
                try await endpoint.models(key: "fixture-token", requiresImages: true)
            }
            #expect(ids == ["custom"])
            #expect(Mock.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
        }
    }

    @Test func loopbackKeysAreRejectedBeforeDiscoveryOrChat() async throws {
        for address in ["http://127.0.0.1:11434/v1", "http://[::1]:1234/v1"] {
            let endpoint = try CompatibleEndpoint(baseURL: address)
            await Mock.run(.stream(delta + done)) {
                await #expect(throws: Failure.localKey) { try await endpoint.models(key: "fixture-token") }
                await #expect(throws: Failure.localKey) {
                    try await endpoint.stream(key: "fixture-token", model: "test:cloud",
                                              instructions: "", input: "fixture", images: []) { _ in }
                }
            }
            #expect(Mock.requests.isEmpty)
        }
    }

    @Test func ollamaCloudTagsSurviveDiscoveryForLabeling() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "http://127.0.0.1:11434/v1")
        let body = #"{"data":[{"id":"test:cloud"},{"id":"test:20b-cloud"},{"id":"test:20b"}]}"#
        let ids = try await Mock.run(.catalog(body)) { try await endpoint.models(key: nil) }
        #expect(endpoint.isLocal)
        #expect(ids.filter(CompatibleEndpoint.isExplicitOllamaCloudModel) == ["test:20b-cloud", "test:cloud"])
        #expect(CompatibleEndpoint.isExplicitOllamaCloudModel("org/model:32B-CLOUD"))
        for name in ["cloud/model:latest", "name:cloudy", "cloud-model", "model:7b", "localhost:1234/name"] {
            #expect(!CompatibleEndpoint.isExplicitOllamaCloudModel(name))
        }
    }

    @Test func hostedTextRequestAndSplitEvents() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://provider.invalid/openai/v1")
        let wire = "\u{feff}: keepalive\r\nretry: 1\r\n\r\n"
            + "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"hidden\"}}]}\r\n\r\n"
            + "data: {\"choices\":\r\ndata: [{\"delta\":{\"content\":\"नमस्ते 🌤\"}}]}\r\n\r\n"
            + "data:{\"choices\":[{\"index\":0,\"delta\":{\"content\":\"!\\n\"},\"finish_reason\":\"stop\"}]}\n\n"
            + "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{}}\n\n"
            + "data: {\"choices\":[],\"usage\":{}}\n\n" + done + delta
        let pieces = Mutex<[String]>([])
        let answer = try await Mock.run(.http(200, "text/event-stream", wire.utf8.map { Data([$0]) })) {
            try await endpoint.stream(key: "fixture-token", model: "acme/text:free", instructions: "Be brief.",
                                      input: "Say hello", images: []) { part in
                pieces.withLock { $0.append(part) }
            }
        }
        #expect(answer == "नमस्ते 🌤!\n")
        #expect(pieces.withLock { $0 } == ["नमस्ते 🌤", "!\n"])
        let request = try #require(Mock.requests.first)
        #expect(request.url?.absoluteString == "https://provider.invalid/openai/v1/chat/completions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let data = try #require(request.httpBody)
        #expect(!String(decoding: data, as: UTF8.self).contains("fixture-token"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["model", "messages", "stream"])
        #expect(json["model"] as? String == "acme/text:free")
        #expect(json["stream"] as? Bool == true)
        #expect(json["messages"] as? [[String: String]] == [
            ["role": "system", "content": "Be brief."], ["role": "user", "content": "Say hello"]
        ])
    }

    @Test func jpegFramesStayInOrderWithLatestLast() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "http://127.0.0.1:1234/v1")
        let frames = [Data([0xff, 0xd8, 1, 0xff, 0xd9]), Data([0xff, 0xd8, 2, 0xff, 0xd9])]
        let answer = try await Mock.run(.stream(delta + done)) {
            try await endpoint.stream(key: nil, model: "qwen/qwen2.5-vl", instructions: "", input: "Compare",
                                      images: frames) { _ in }
        }
        #expect(answer == "ok")
        let request = try #require(Mock.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.count == 1)
        let parts = try #require(messages.first?["content"] as? [[String: Any]])
        #expect(parts.compactMap { $0["type"] as? String } == ["text", "image_url", "image_url"])
        #expect(parts.first?["text"] as? String == "Compare")
        let urls = parts.compactMap { ($0["image_url"] as? [String: String])?["url"] }
        #expect(urls == frames.map { "data:image/jpeg;base64," + $0.base64EncodedString() })
    }

    #if SWIFT_PACKAGE
    @MainActor private static func fixtureRoute() async throws -> AgentRoute {
        struct NoCredentials:AgentCredentialStore {
            func load(_ id:AgentCredentialID) throws -> String {throw CredentialIssue.unavailable}
            func save(_ value:String,for id:AgentCredentialID,replacing previous:AgentCredentialID?) throws {throw CredentialIssue.unavailable}
            func remove(_ id:AgentCredentialID) throws {throw CredentialIssue.unavailable}
        }
        let defaults=PlannerMemoryDefaults()
        let store=SettingsStore(defaults:defaults)
        let profiles=AgentProfiles(owner:store.profile,defaults:defaults,credentials:NoCredentials())
        let entry=AgentProfile(name:"Fixture",baseURL:"http://127.0.0.1:1234/v1",model:"fixture",vision:false)
        try await profiles.save(entry,newKey:nil)
        return AgentRoute(store:store,profiles:profiles,custom:entry)
    }

    @Test func completionOnlyWindowMatchesStreamingAndRejectsIncompleteResults() async throws {
        let route=try await Self.fixtureRoute()
        let trial=TextTrial(model:"fixture",text:"Read",speed:"Standard",effort:nil,agentInstructions:"Fixture")
        let wire=delta+delta+done
        let (parts,sink)=AsyncStream<String>.makeStream()
        let streamed=try await Mock.run(.stream(wire)) {
            try await route.compatible(trial) {piece,_ in sink.yield(piece)}
        }
        sink.finish()
        var received=[String]()
        for await part in parts {received.append(part)}
        let final=try await Mock.run(.stream(wire)) {
            try await route.runWindow("Read",instructions:"Fixture",image:Data())
        }
        #expect(received == ["ok","ok"])
        #expect(streamed == "okok" && streamed.utf8.elementsEqual(final.utf8))
        #expect(Mock.requests.count == 1)
        for failed in [delta,delta+"event: error\n\n"] {
            await #expect(throws:Failure.incomplete) {
                try await Mock.run(.stream(failed)) {
                    try await route.runWindow("Read",instructions:"Fixture",image:Data())
                }
            }
            #expect(Mock.requests.count == 1)
        }
    }

    @Test func explicitRouteCallbackStillReceivesTextBeforeAStreamError() async throws {
        let route=try await Self.fixtureRoute()
        let trial=TextTrial(model:"fixture",text:"Read",speed:"Standard",effort:nil,agentInstructions:"Fixture")
        let (parts,sink)=AsyncStream<String>.makeStream()
        await #expect(throws:Failure.incomplete) {
            try await Mock.run(.stream(delta+"event: error\n\n")) {
                try await route.compatible(trial) {piece,_ in sink.yield(piece)}
            }
        }
        sink.finish()
        var iterator=parts.makeAsyncIterator()
        #expect(await iterator.next() == "ok")
        #expect(await iterator.next() == nil)
    }

    @Test func completionOnlyCancellationStopsAnOpenWindowResponse() async throws {
        let route=try await Self.fixtureRoute()
        let (arrived,delivered)=AsyncStream<Void>.makeStream()
        let open=Mock.Reply.http(200,"text/event-stream",[Data(delta.utf8)],holdOpen:true,delivered:delivered)
        try await Mock.run(open) {
            let task=Task {
                defer {delivered.finish()}
                return try await route.runWindow("Read",instructions:"Fixture",image:Data())
            }
            defer {task.cancel()}
            for await _ in arrived {break}
            try #require(Mock.requests.count == 1)
            task.cancel()
            await #expect(throws:CancellationError.self) {try await task.value}
            #expect(Mock.requests.count == 1)
        }
    }
    #endif

    @Test func firstCommandCanStopAnOpenStream() async throws {
        enum Stop: Error { case ready }
        let endpoint = try CompatibleEndpoint(baseURL: "http://127.0.0.1:8080/v1")
        let first = "data: {\"choices\":[{\"delta\":{\"content\":\"finish fixture\\n\"}}]}\n\n"
        let reply = Mock.Reply.http(200, "text/event-stream", [Data(first.utf8)], holdOpen: true)
        await #expect(throws: Stop.ready) {
            try await Mock.run(reply) {
                try await endpoint.stream(key: nil, model: "local", instructions: "", input: "fixture", images: []) { text in
                    #expect(text == "finish fixture\n")
                    throw Stop.ready
                }
            }
        }
        #expect(Mock.requests.count == 1)
    }

    @Test func cancellationDuringDeltaStopsTheRequest() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://provider.invalid/api/v1")
        let reply = Mock.Reply.http(200, "text/event-stream", [Data((delta + delta).utf8)], holdOpen: true)
        let received = Mutex<[String]>([])
        let task = Task {
            try await Mock.run(reply) {
                try await endpoint.stream(key: nil, model: "model", instructions: "", input: "fixture", images: []) { text in
                    received.withLock { $0.append(text) }
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(received.withLock { $0 } == ["ok"])
        #expect(Mock.requests.count == 1)
    }

    @Test func cancelAfterPartialOutputWhileServerIsIdle() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "http://127.0.0.1:11434/v1")
        let reply = Mock.Reply.http(200, "text/event-stream", [Data(delta.utf8)], holdOpen: true)
        let (events, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let task = Task {
            defer { continuation.finish() }
            return try await Mock.run(reply) {
                try await endpoint.stream(key: nil, model: "fixture", instructions: "", input: "fixture",
                                          images: []) { text in continuation.yield(text) }
            }
        }
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == "ok")
        await Task.yield()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await iterator.next() == nil)
        #expect(Mock.requests.count == 1)
    }

    @Test func noRedirectFallbackReplayOrErrorBodyExposure() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://provider.invalid/sensitive-fixture")
        let body = Data(#"{"error":{"message":"sensitive-fixture"}}"#.utf8)
        let cases: [(Mock.Reply, Failure)] = [
            (.redirect, .unavailable), (.differentURL, .unavailable), (.disconnected, .unavailable),
            (.http(401, "application/json", [body]), .access),
            (.http(403, "application/json", [body]), .access),
            (.http(429, "application/json", [body]), .limited),
            (.http(503, "application/json", [body]), .unavailable),
            (.http(200, "text/html", [body]), .malformed),
            (.http(200, "application/json", [body]), .malformed),
            (.catalog(#"{"data":[{"id":"x"}],"error":{"message":"sensitive-fixture"}}"#), .malformed)
        ]
        for (response, failure) in cases {
            do {
                _ = try await Mock.run(response) { try await endpoint.models(key: "sensitive-fixture") }
                Issue.record("An invalid or redirected response was accepted")
            } catch {
                #expect(error as? Failure == failure)
                #expect(!error.localizedDescription.contains("sensitive-fixture"))
                #expect(!String(reflecting: error).contains("sensitive-fixture"))
            }
            #expect(Mock.requests.count == 1)
        }
    }

    @Test func invalidInputsFailBeforeAnyRequest() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://provider.invalid/v1")
        await Mock.run(.stream(delta + done)) {
            await #expect(throws: Failure.access) { try await endpoint.models(key: "invalid\r\nextra: header") }
            for (model, input, images) in [("", "fixture", [Data]()), ("bad\nmodel", "fixture", []),
                                            ("model", " ", []), ("model", "fixture", [Data([1, 2, 3])])] {
                await #expect(throws: Failure.request) {
                    try await endpoint.stream(key: nil, model: model, instructions: "", input: input, images: images) { _ in }
                }
            }
            await #expect(throws: Failure.tooLarge) {
                try await endpoint.stream(key: nil, model: "model", instructions: "", input: "fixture",
                                          images: Array(repeating: Data([0xff, 0xd8]), count: 17)) { _ in }
            }
        }
        #expect(Mock.requests.isEmpty)
    }

    @Test func failedImageRequestsAreNeverReplayed() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://provider.invalid/v1beta/openai")
        let replies: [Mock.Reply] = [
            .redirect, .disconnected, .http(503, "text/event-stream", [Data((delta + done).utf8)]),
            .http(200, "application/json", [Data((delta + done).utf8)])
        ]
        for reply in replies {
            await #expect(throws: Failure.self) {
                try await Mock.run(reply) {
                    try await endpoint.stream(key: "fixture-token", model: "vision", instructions: "", input: "Compare",
                                              images: [Data([0xff, 0xd8, 0xff, 0xd9])]) { _ in
                        Issue.record("A rejected response reached the consumer")
                    }
                }
            }
            #expect(Mock.requests.count == 1)
            #expect(Mock.requests.first?.url?.path == "/v1beta/openai/chat/completions")
        }
    }

    @Test func discoveryUsesOnlyThisRequestsKeyAndAllowsEmptyCatalogs() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://provider.invalid/api/v1")
        for key in ["fixture-token", nil] {
            let ids = try await Mock.run(.catalog(#"{"data":[]}"#)) {
                try await endpoint.models(key: key)
            }
            #expect(ids.isEmpty)
            let request = try #require(Mock.requests.first)
            #expect(request.url?.path == "/api/v1/models")
            #expect(request.value(forHTTPHeaderField: "Authorization") == key.map { "Bearer " + $0 })
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        }
    }

    @Test func invalidStreamsNeverBecomeSuccessfulOrDeliverFailedFrames() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "http://127.0.0.1:1234/v1")
        let failures = [
            "", "event: error\ndata: {}\n\n", "data: oops\n\n", "data: {}\n\n",
            #"data: {"error":{"message":"sensitive-fixture"},"choices":[{"delta":{"content":"unexpected"}}]}"#,
            #"data: {"choices":[{"finish_reason":"length","delta":{"content":"unexpected"}}]}"#,
            #"data: {"choices":[{"finish_reason":"content_filter","delta":{}}]}"#,
            #"data: {"choices":[{"finish_reason":"error","delta":{}}]}"#,
            #"data: {"choices":[{"delta":{"tool_calls":[{"function":{}}]}}]}"#,
            #"data: {"choices":[{"delta":{"refusal":"sensitive-fixture"}}]}"#,
            #"data: {"choices":[{"delta":{"role":"user","content":"unexpected"}}]}"#
        ]
        for failure in failures {
            let wire = failure.isEmpty ? delta : delta + failure + "\n\n" + done
            let pieces = Mutex<[String]>([])
            await #expect(throws: Failure.self) {
                try await Mock.run(.stream(wire)) {
                    try await endpoint.stream(key: nil, model: "model", instructions: "", input: "fixture", images: []) { text in
                        pieces.withLock { $0.append(text) }
                    }
                }
            }
            #expect(pieces.withLock { $0 } == ["ok"])
            #expect(Mock.requests.count == 1)
        }
    }

    @Test func requireTextAndAnExplicitTerminalSignal() async throws {
        let endpoint = try CompatibleEndpoint(baseURL: "http://127.0.0.1:1234/v1")
        for ending in ["data: [DONE]", "data: {\"choices\":[{\"finish_reason\":\"stop\",\"delta\":{}}]}\r\r"] {
            let result = try await Mock.run(.stream(delta + ending)) {
                try await endpoint.stream(key: nil, model: "model", instructions: "", input: "fixture", images: []) { _ in }
            }
            #expect(result == "ok")
        }
        await #expect(throws: Failure.noOutput) {
            try await Mock.run(.stream("data: {\"choices\":[{\"delta\":{\"reasoning\":\"hidden\"}}]}\n\n" + done)) {
                try await endpoint.stream(key: nil, model: "model", instructions: "", input: "fixture", images: []) { _ in
                    Issue.record("A reasoning-only frame reached the consumer")
                }
            }
        }
    }

    @Test func boundUnterminatedLinesMultilineEventsAndCombinedText() throws {
        let bigLine = String(repeating: "x", count: 1_048_577)
        let part = "data: " + String(repeating: "x", count: 8192) + "\n"
        let text = String(repeating: "x", count: 64_001)
        let piece = "data: {\"choices\":[{\"delta\":{\"content\":\"\(text)\"}}]}\n\n"
        for wire in [bigLine, String(repeating: part, count: 128), piece + piece] {
            var stream = CompatibleStream()
            #expect(throws: Failure.tooLarge) {
                for byte in wire.utf8 { _ = try stream.append(byte) }
            }
        }
    }

    @Test func commentsCannotBypassTheTotalByteLimit() throws {
        let comment = [UInt8](repeating: 58, count: 8191) + [10]
        var stream = CompatibleStream()
        #expect(throws: Failure.tooLarge) {
            for _ in 0...(CompatibleStream.byteLimit / comment.count) {
                for byte in comment { _ = try stream.append(byte) }
            }
        }
    }
}
