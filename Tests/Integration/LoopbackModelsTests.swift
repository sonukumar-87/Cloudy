#if SWIFT_PACKAGE
import AssistantCore
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import NaturalLanguage
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import DesktopAssistant

/// A real, short-lived HTTP/1.1 peer. No URLProtocol injection or server process.
/// One request per connection keeps the fixture independent of URLSession reuse.
private final class LoopbackHTTP {
    enum Reply: Sendable {
        case catalog([String])
        case coldChat(String)
        case chat(String, tail: String = "", gate: DispatchSemaphore? = nil)
    }

    struct Request: Sendable {
        let line: String
        let headers: [String: String]
        let body: Data
    }

    private enum Failure: Error { case bind, listen, input, output, missingReply, gate }
    private final class Traffic: Sendable {
        let connections = Mutex(0)
        let requests = Mutex<[Request]>([])
        let failures = Mutex<[String]>([])
    }

    let baseURL: String
    private let descriptor: Int32
    private let traffic = Traffic()
    private var listener: (any DispatchSourceRead)?
    private var closed = false
    var connections: Int { traffic.connections.withLock { $0 } }
    var requests: [Request] { traffic.requests.withLock { $0 } }
    var failures: [String] { traffic.failures.withLock { $0 } }

    /// Passing nil reserves the port without listening, so the offline test
    /// cannot accidentally connect to a different process that acquires it.
    init(_ replies: [Reply]?) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.bind }
        var ready = false
        defer { if !ready { Darwin.close(fd) } }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(length)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        address.sin_port = 0
        let bound = withUnsafeMutablePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound, address.sin_addr.s_addr == inet_addr("127.0.0.1"), address.sin_port != 0
        else { throw Failure.bind }
        if replies != nil {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, Darwin.listen(fd, 4) == 0 else { throw Failure.listen }
        }
        descriptor = fd
        baseURL = "http://127.0.0.1:\(UInt16(bigEndian: address.sin_port))/v1"
        if let replies {
            let queue = DispatchQueue(label: "LoopbackModelsTests.http")
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setCancelHandler { Darwin.close(fd) }
            source.setEventHandler { [traffic] in
                let connection = Darwin.accept(fd, nil, nil)
                guard connection >= 0 else { return }
                defer { Darwin.close(connection) }
                traffic.connections.withLock { $0 += 1 }
                do {
                    let request = try Self.readRequest(connection)
                    let index = traffic.requests.withLock { calls in
                        calls.append(request)
                        return calls.count - 1
                    }
                    guard replies.indices.contains(index) else { throw Failure.missingReply }
                    try Self.respond(replies[index], on: connection)
                } catch {
                    traffic.failures.withLock { $0.append(String(describing: error)) }
                }
            }
            listener = source
            source.activate()
        }
        ready = true
    }

    func stop() {
        guard !closed else { return }
        closed = true
        if let listener { listener.cancel() } else { Darwin.close(descriptor) }
    }

    deinit { stop() }

    private static func readRequest(_ fd: Int32) throws -> Request {
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        var on: Int32 = 1
        guard fcntl(fd, F_SETFL, 0) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0
        else { throw Failure.input }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        while bytes.count < 256 * 1024 {
            let n = Darwin.recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { throw Failure.input }
            bytes.append(contentsOf: buffer.prefix(n))
            guard let boundary = bytes.range(of: separator) else { continue }
            let fields = String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self)
                .components(separatedBy: "\r\n")
            guard let line = fields.first else { throw Failure.input }
            var headers: [String: String] = [:]
            for field in fields.dropFirst() {
                guard let colon = field.firstIndex(of: ":") else { throw Failure.input }
                headers[field[..<colon].lowercased()] = field[field.index(after: colon)...]
                    .trimmingCharacters(in: .whitespaces)
            }
            guard let size = Int(headers["content-length"] ?? "0"), (0...196_608).contains(size),
                  headers["transfer-encoding"] == nil else { throw Failure.input }
            let body = bytes[boundary.upperBound...]
            guard body.count >= size else { continue }
            return Request(line: line, headers: headers, body: Data(body.prefix(size)))
        }
        throw Failure.input
    }

    private static func write(_ text: String, to fd: Int32) throws {
        try Data(text.utf8).withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = Darwin.send(fd, raw.baseAddress!.advanced(by: sent), raw.count - sent, 0)
                guard n > 0 else { throw Failure.output }
                sent += n
            }
        }
    }

    private static func respond(_ reply: Reply, on fd: Int32) throws {
        let start = "HTTP/1.1 200 OK\r\nConnection: close\r\nCache-Control: no-store\r\n"
        switch reply {
        case .catalog(let ids):
            let data = try JSONSerialization.data(withJSONObject: ["data": ids.map { ["id": $0] }])
            try write(start + "Content-Type: application/json\r\nContent-Length: \(data.count)\r\n\r\n"
                      + String(decoding: data, as: UTF8.self), to: fd)
        case .coldChat(let value):
            // The body has arrived. Withhold all response headers longer than
            // the connection budget. Only the eventual result is asserted.
            Thread.sleep(forTimeInterval: 1.5)
            try respond(.chat(value), on: fd)
        case .chat(let initial, let tail, let gate):
            func event(_ content: String) throws -> String {
                let delta = ["choices": [["delta": ["content": content]]]]
                let data = try JSONSerialization.data(withJSONObject: delta)
                return "data: " + String(decoding: data, as: UTF8.self) + "\n\n"
            }
            func chunk(_ value: String) -> String {
                String(value.utf8.count, radix: 16) + "\r\n" + value + "\r\n"
            }
            try write(start + "Content-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
                      + chunk(try event(initial)), to: fd)
            // The callback, not a delay, releases the rest of the response.
            // The deadline only breaks a deadlock if production starts buffering.
            if let gate, gate.wait(timeout: .now() + 15) != .success { throw Failure.gate }
            let last = tail.isEmpty ? "" : try event(tail)
            try write(chunk(last + "data: [DONE]\n\n") + "0\r\n\r\n", to: fd)
        }
    }
}

// The production stores get only synthetic snapshots kept in this instance.
private final class VolatilePreferences: UserDefaults {
    private var values = [String: Data]()
    override func set(_ value: Any?, forKey key: String) { values[key] = value as? Data }
    override func data(forKey key: String) -> Data? { values[key] }
}

private actor ForbiddenCredentials: AgentCredentialStore {
    private(set) var calls = 0
    private func reject() throws -> Never {
        calls += 1
        throw CredentialIssue.unavailable
    }
    func load(_ id: AgentCredentialID) throws -> String { try reject() }
    func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws { try reject() }
    func remove(_ id: AgentCredentialID) throws { try reject() }
}

@MainActor private struct ModelContext {
    let store: SettingsStore
    let profiles: AgentProfiles
    let credentials = ForbiddenCredentials()

    init() throws {
        let preferences = try #require(VolatilePreferences(suiteName: "LoopbackModelsTests." + UUID().uuidString))
        store = SettingsStore(defaults: preferences)
        profiles = AgentProfiles(owner: store.profile, defaults: preferences, credentials: credentials)
    }

    func add(_ model: String, at server: LoopbackHTTP, vision: Bool) async throws -> AgentProfile {
        let entry = AgentProfile(name: "Fixture " + model, baseURL: server.baseURL, model: model, vision: vision)
        try await profiles.save(entry, newKey: nil)
        return entry
    }

    func route(_ entry: AgentProfile? = nil) -> AgentRoute {
        AgentRoute(store: store, profiles: profiles, custom: entry)
    }
}

/// Render tiny solid colors entirely in memory. The wire assertions compare
/// each encoded JPEG byte-for-byte, including the ordering of previous samples.
private func syntheticFrame(_ gray: CGFloat) throws -> Data {
    let bitmap = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 8,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    bitmap.setFillColor(gray: gray, alpha: 1)
    bitmap.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
    let image = try #require(bitmap.makeImage())
    let output = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    return output as Data
}

@MainActor private final class SyntheticWindow: WindowSurface {
    let label: String
    let before: Data
    let after: Data
    private(set) var reads = 0
    private(set) var pressed = [Int]()
    private(set) var closes = 0

    init(_ label: String, before: Data, after: Data) {
        self.label = label
        self.before = before
        self.after = after
    }

    func readWindow() async throws -> WindowSample {
        guard closes == 0 else { throw WindowPlanError.unknown }
        reads += 1
        let title=label+(pressed.isEmpty ? " closed":" open")
        let button=WindowReadback.Control(id:1,role:"AXButton",label:title)
        let content="[#1] AXButton \"\(title)\" (press)"
        return WindowSample(image: pressed.isEmpty ? before : after, text: content, size: CGSize(width: 8, height: 8),
                            readback:.init(controls:[1:button]))
    }

    func press(_ index: Int) async throws {
        guard index == 1, closes == 0, pressed.isEmpty else { throw WindowPlanError.invalid }
        pressed.append(index)
    }

    func set(_ index: Int, value: String) async throws { throw WindowPlanError.unsupported }
    func scroll(_ index: Int, down: Bool) async throws { throw WindowPlanError.unsupported }
    func close() { closes += 1 }
}

private extension LoopbackHTTP.Request {
    func checkLocal() {
        #expect(headers["authorization"] == nil)
        #expect(headers["proxy-authorization"] == nil)
        #expect(headers["cookie"] == nil)
    }

    /// Check the actual HTTP body independently from the production encoder.
    func chatInput(model: String, system: String, images: [Data] = []) throws -> String {
        checkLocal()
        #expect(line.hasPrefix("POST /v1/chat/completions HTTP/"))
        #expect(headers["accept"] == "text/event-stream")
        #expect(headers["content-type"] == "application/json")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == model)
        #expect(json["stream"] as? Bool == true)
        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.compactMap { $0["role"] as? String } == ["system", "user"])
        #expect(messages.first?["content"] as? String == system)
        let content = try #require(messages.last?["content"])
        if images.isEmpty {
            #expect(!String(decoding: body, as: UTF8.self).contains("data:image/"))
            return try #require(content as? String)
        }
        let parts = try #require(content as? [[String: Any]])
        #expect(parts.count == images.count + 1)
        #expect(parts.first?["type"] as? String == "text")
        let urls = try parts.dropFirst().map { part in
            #expect(part["type"] as? String == "image_url")
            return try #require((part["image_url"] as? [String: String])?["url"])
        }
        #expect(urls == images.map { "data:image/jpeg;base64," + $0.base64EncodedString() })
        return try #require(parts.first?["text"] as? String)
    }
}

@MainActor @Suite(.serialized)
struct LoopbackModelsTests {
    @Test func builtInActivationUsesAnExactInstalledTargetAndNeverFuzzyMatches() async throws {
        guard NLEmbedding.sentenceEmbedding(for: .english) != nil else { return }
        let model = LocalWindowIntent.shared
        let request = try #require(NativeShortcut.words("Please bring Calculator to the front"))
        let expected = LocalWindowIntent.Proposal.application(name: "calculator", bundleID: "com.apple.calculator")
        #expect(await model.propose(request, menus: false) == expected)
        #expect(await model.propose(["switch", "over", "to", "calculator"], menus: false) == expected)
        for goal in ["bring Calculatr to the front", "activate Terminal", "switch to Passwords",
                     "do not open Calculator", "switch to Calculator and quit", "explain Calculator",
                     "tell me how to activate Calendar", "switch to Calculator if available", "focus the other tab"] {
            let words = try #require(NativeShortcut.words(goal))
            #expect(await model.propose(words, menus: true) == nil, Comment(rawValue: goal))
        }
    }

    @Test func builtInShortcutUsesTheActualBindingAndNeverSendsInput() async throws {
        guard NLEmbedding.sentenceEmbedding(for: .english) != nil else { return }
        let context = try ModelContext()
        for (goal, title) in [("Which keys make this page bigger?", "Zoom In"),
                              ("What shortcut lets me highlight all text?", "Select All"),
                              ("Which keys shrink the page?", "Zoom Out"),
                              ("What is the hotkey to move to the next tab?", "Show Next Tab")] {
            let world = SimulatedDesktop()
            world.catalog = [.init(pid: 89, indices: [2, 4], path: ["View", title],
                                   binding: .init("j", modifiers: 3), checked: false, identity: 1, enabled: true)]
            let loop = AgentLoop(world: world, store: context.store, route: context.route()) { _, _, emit in
                emit("finish [ask] Primary", 0)
                return nil
            }
            let result = try await loop.run(goal, spoken: false)
            #expect(result.calls == 0 && result.answer.contains("⌥⇧⌘J") && result.answer.contains(title), Comment(rawValue: goal))
            #expect(world.performed.isEmpty)
        }
        #expect(await context.credentials.calls == 0)
    }

    @Test func builtInZoomUsesOnlyTheMatchingLiveMenuAndVerifiesIt() async throws {
        guard NLEmbedding.sentenceEmbedding(for: .english) != nil else { return }
        let context = try ModelContext()
        let world = SimulatedDesktop()
        let item = LiveMenu.Item(pid: 89, indices: [2, 4], path: ["View", "Zoom In"],
                                 binding: .init("j", modifiers: 3), checked: false, identity: 1, enabled: true)
        world.catalog = [item]
        world.afterCommand = { _, desktop in
            desktop.catalog = [.init(pid: item.pid, indices: item.indices, path: item.path, binding: item.binding,
                                     checked: true, identity: item.identity, enabled: true)]
        }
        let loop = AgentLoop(world: world, store: context.store, route: context.route()) { _, _, emit in
            emit("finish [ask] Primary", 0)
            return nil
        }
        let result = try await loop.run("Make the current page larger", spoken: false)
        #expect(result.calls == 0 && result.completed && world.frames == 2)
        #expect(world.performed.map { $0.options["menu"] } == ["1"])
        #expect(await context.credentials.calls == 0)
    }

    @Test func builtInAbstainsOnUncertainUnsafeAndAmbiguousGoals() async throws {
        let context = try ModelContext()
        let item = LiveMenu.Item(pid: 89, indices: [2, 4], path: ["View", "Zoom In"],
                                 binding: .init("j", modifiers: 3), checked: false, identity: 1, enabled: true)
        for goal in ["Make this page bigger and copy it", "Make the font bigger", "Make the page bigger in Safari",
                     "Don't enlarge this page", "Make this page bigger or smaller", "Enlarge this page twice",
                     "Shrink the page", "Which keys shrink this page?", "Enlarge this page"] {
            let world = SimulatedDesktop()
            world.catalog = goal == "Enlarge this page" ? [item, item] : [item]
            let loop = AgentLoop(world: world, store: context.store, route: context.route()) { _, trial, emit in
                #expect(trial.text.contains(String(reflecting: goal)))
                emit("finish [ask] Primary", 0)
                return nil
            }
            let result = try await loop.run(goal, spoken: false)
            #expect(result.calls == 1 && result.answer == "Primary" && world.performed.isEmpty, Comment(rawValue: goal))
        }
    }

    @Test func localHelperRequiresExplicitPerOwnerOptInAndPinsTheDestination() async throws {
        let server = try LoopbackHTTP([])
        defer { server.stop() }
        let context = try ModelContext()
        let local = try await context.add("small", at: server, vision: false)
        let tagged = try await context.add("large:8b-cloud", at: server, vision: true)
        let profiles = context.profiles
        #expect(profiles.localHelpers == [local])
        profiles.selectLocalHelper(tagged.id)
        #expect(context.route().localHelper == nil)
        profiles.selectLocalHelper(local.id)
        let route = context.route()
        #expect(route.localHelper == local && route.context == context.store.profile)
        #expect(profiles.selected == nil && context.route(local).localHelper == nil)
        var revised = local
        revised.model = "other"
        try await profiles.save(revised, newKey: nil)
        #expect(profiles.localHelperID == nil)
        await #expect(throws: AgentFailure.cancelled) { try await route.localProposal("Tile left") }
        profiles.selectLocalHelper(revised.id)
        try await profiles.remove(revised.id)
        #expect(profiles.localHelperID == nil && server.connections == 0)
        #expect(await context.credentials.calls == 0)
    }

    @Test func localHelperVerifiesOneActionWithoutSendingThePrimaryTrial() async throws {
        let server = try LoopbackHTTP([.chat("window ri", tail: "ght\n")])
        defer { server.stop() }
        let context = try ModelContext()
        let helper = try await context.add("small", at: server, vision: true)
        context.profiles.selectLocalHelper(helper.id)
        let goal = "Please move this window to the right half"
        let world = SimulatedDesktop()
        world.fixedLabel = "Private observation"
        world.workArea = CGRect(x: -1000, y: 0, width: 1000, height: 800)
        world.afterCommand = { _, desktop in
            desktop.windowBounds = CGRect(x: -500, y: 0, width: 500, height: 800)
        }
        let loop = AgentLoop(world: world, store: context.store, limit: 1, route: context.route()) { _, _, _ in
            Issue.record("Verified helper action reached primary")
            return nil
        }
        let result = try await loop.run(goal, spoken: false, recent: ["Private history"])
        #expect(result.answer == "Window positioned" && result.completed)
        #expect(result.calls == 1 && result.steps == 1 && world.frames == 2)
        #expect(world.performed.map { $0.options["window"] } == ["right"])
        try #require(server.requests.count == 1)
        #expect(try server.requests[0].chatInput(model: helper.model, system: AgentRoute.helperInstructions) == goal)
        #expect(await context.credentials.calls == 0)
    }

    @Test func localHelperMapsAParaphraseToTheActualRemappedBindingWithoutInput() async throws {
        let server = try LoopbackHTTP([.chat("shortcut Zoom In")])
        defer { server.stop() }
        let context = try ModelContext()
        let helper = try await context.add("small", at: server, vision: false)
        context.profiles.selectLocalHelper(helper.id)
        let world = SimulatedDesktop()
        world.catalog = [.init(pid: 89, indices: [2, 4], path: ["View", "Zoom In"],
                               binding: .init("j", modifiers: 3), checked: false, identity: 1, enabled: true)]
        let loop = AgentLoop(world: world, store: context.store, route: context.route()) { _, _, _ in
            Issue.record("A grounded shortcut answer reached the primary")
            return nil
        }
        let goal = "Which keys make this page bigger?"
        let result = try await loop.run(goal, spoken: false)
        #expect(result.outcome == .answer && result.answer.contains("⌥⇧⌘J"))
        #expect(world.performed.isEmpty && result.calls == 1)
        try #require(server.requests.count == 1)
        #expect(try server.requests[0].chatInput(model: helper.model, system: AgentRoute.helperInstructions) == goal)
    }

    @Test func localHelperCancellationDoesNotStartAPaidRequest() async throws {
        let gate = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTP([.chat("window right", gate: gate)])
        defer { gate.signal(); server.stop() }
        let context = try ModelContext()
        let helper = try await context.add("small", at: server, vision: false)
        context.profiles.selectLocalHelper(helper.id)
        let world = SimulatedDesktop()
        let loop = AgentLoop(world: world, store: context.store, route: context.route()) { _, _, _ in
            Issue.record("Cancelled task reached primary")
            return nil
        }
        let task = Task { try await loop.run("Tile right", spoken: false) }
        for _ in 0..<100 where server.requests.isEmpty { try await Task.sleep(for: .milliseconds(2)) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(server.connections == 1 && world.performed.isEmpty)
        #expect(!context.profiles.coolingDown(helper))
    }

    @Test func localHelperRejectsWrongGoalsTrailingCommandsAndClaimsBeforeActing() async throws {
        let server = try LoopbackHTTP([.chat("window left"), .chat("window right\n", tail: "click\n"),
                                       .chat("finish [done] moved"), .chat("pass")])
        defer { server.stop() }
        let context = try ModelContext()
        let helper = try await context.add("small", at: server, vision: false)
        context.profiles.selectLocalHelper(helper.id)
        for _ in 0..<4 {
            let world = SimulatedDesktop()
            world.workArea = CGRect(x: -1000, y: 0, width: 1000, height: 800)
            let loop = AgentLoop(world: world, store: context.store, route: context.route()) { id, trial, emit in
                #expect(id == context.store.profile && trial.image != nil)
                #expect(trial.model == context.store.value("agent"))
                #expect(!trial.text.contains("finish [done] moved"))
                emit("finish [ask] Which window?", 0)
                return nil
            }
            let result = try await loop.run("Tile this window to the right", spoken: false)
            #expect(result.calls == 2 && result.outcome == .ask)
            #expect(world.frames == 1 && world.performed.isEmpty)
        }
        #expect(server.connections == 4 && server.failures.isEmpty)
    }

    @Test func localHelperSkipsCompoundLongAndResumedTasks() async throws {
        let server = try LoopbackHTTP([])
        defer { server.stop() }
        let context = try ModelContext()
        let helper = try await context.add("small", at: server, vision: false)
        context.profiles.selectLocalHelper(helper.id)
        for goal in ["Tile left then open Notes", String(repeating: "long ", count: 42), "Tile left"] {
            let world = SimulatedDesktop()
            let loop = AgentLoop(world: world, store: context.store, route: context.route()) { _, _, emit in
                emit("finish [ask] Which?", 0)
                return nil
            }
            if goal == "Tile left" { loop.checkpoint.completed = 1 }
            let result = try await loop.run(goal, spoken: false)
            #expect(result.calls == 1 && result.outcome == .ask)
        }
        #expect(server.connections == 0)
    }

    @Test func localHelperTimeoutDiscardsAPartialCommandAndSkipsTheNextProbe() async throws {
        let gate = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTP([.chat("window right\n", gate: gate)])
        defer { gate.signal(); server.stop() }
        let context = try ModelContext()
        let helper = try await context.add("small", at: server, vision: false)
        context.profiles.selectLocalHelper(helper.id)
        for expected in [2, 1] {
            let world = SimulatedDesktop()
            world.workArea = CGRect(x: -1000, y: 0, width: 1000, height: 800)
            let loop = AgentLoop(world: world, store: context.store, route: context.route()) { _, _, emit in
                emit("finish [ask] Which?", 0)
                return nil
            }
            let result = try await loop.run("Tile this window right", spoken: false)
            #expect(result.calls == expected && world.performed.isEmpty)
        }
        #expect(server.connections == 1 && context.profiles.coolingDown(helper))
    }

    @Test func localHelperNeverReplacesALocalPrimary() async throws {
        let primary = try LoopbackHTTP([.chat("finish [answer] Primary only")])
        let helper = try LoopbackHTTP([])
        defer { primary.stop(); helper.stop() }
        let context = try ModelContext()
        let main = try await context.add("primary", at: primary, vision: true)
        let small = try await context.add("small", at: helper, vision: false)
        context.profiles.selectLocalHelper(small.id)
        context.profiles.select(main.id)
        let route = context.route(main)
        #expect(route.local && route.localHelper == nil)
        let loop = AgentLoop(world: SimulatedDesktop(), store: context.store, route: route) { _, trial, emit in
            try await route.compatible(trial, delta: emit)
        }
        let result = try await loop.run("What is here?", spoken: false)
        #expect(result.answer == "Primary only" && result.calls == 1)
        #expect(primary.connections == 1 && helper.connections == 0)
        #expect(await context.credentials.calls == 0)
    }

    @Test func aPinnedVoiceTaskCanPauseChangeGoalAndQueueTheNextRequest() async throws {
        let server=try LoopbackHTTP([
            .chat(#"{"finish":"answer","message":"Zero."}"#),
            .chat(#"{"finish":"answer","message":"A button."}"#)
        ])
        defer {server.stop()}
        let context=try ModelContext()
        let profile=try await context.add("fixture-vl",at:server,vision:true)
        context.profiles.select(profile.id)
        let target=WindowWorkspace.Choice(id:343,pid:840,name:"Fixture")
        let surface=BackgroundDriveTests.Surface()
        let hub=AgentHub(store:context.store,profiles:context.profiles) {_ in surface}
        hub.pinned=target
        let session=ComposerSession(respond:{_,_,_ in Issue.record("No foreground dispatch expected"); return nil})
        session.hub=hub
        session.canRecord={true}
        defer {session.stop();hub.shutdown()}
        func say(_ text:String,_ id:Int) {
            // Feed a completed local caption directly, without an audio source.
            session.acceptLocalFinal(text,turn:id,store:context.store,accepted:.task(text))
        }
        session.draft="Increment the counter"
        session.send(context.store)
        let first=try #require(hub.pinnedTask)
        #expect(!session.mayChangeDestination && first.target==target)
        say("Pause",1)
        #expect(first.paused)
        say("Resume",2)
        #expect(!first.paused)
        say("Actually read the score instead",3)
        #expect(first.request.contains("read the score"))
        say("Go faster",4)
        say("After this, describe the button",5)
        #expect(session.queuedSpeech.count==1 && hub.running==1)
        await first.waitUntilDone()
        for _ in 0..<100 where hub.tasks.count<2 {try await Task.sleep(for:.milliseconds(10))}
        try #require(hub.tasks.count==2)
        let second=try #require(hub.tasks.first)
        await second.waitUntilDone()
        #expect(first.complete && second.complete && second.target==target && first.id != second.id)
        #expect(second.status=="A button." && session.queuedSpeech.isEmpty)
        #expect(surface.actions.isEmpty && hub.running==0 && session.mayChangeDestination)
        try #require(server.requests.count==2)
        let inputs=server.requests.map{String(decoding:$0.body,as:UTF8.self)}
        #expect(inputs[0].contains("read the score") && inputs[0].contains("Combine independent"))
        #expect(!inputs[0].contains("Increment the counter") && inputs[1].contains("describe the button"))
        #expect(await context.credentials.calls==0)
    }

    @Test func stopEverythingClosesAllWindowJobsBeforeAnyNetworkRequest() async throws {
        let server=try LoopbackHTTP([])
        defer {server.stop()}
        let context=try ModelContext()
        let profile=try await context.add("fixture-vl",at:server,vision:true)
        let hub=AgentHub(store:context.store,profiles:context.profiles){_ in BackgroundDriveTests.Surface()}
        let session=ComposerSession()
        session.hub=hub
        session.canRecord={true}
        defer {session.stop();hub.shutdown()}
        for i in 1...4 {
            let target=WindowWorkspace.Choice(id:UInt32(i),pid:Int32(i),name:"Test")
            if i==1 {hub.pinned=target}
            _=try hub.submit("Read",to:target,using:profile.id)
        }
        #expect(hub.running==4)
        #expect(throws:WindowPlanError.capacity) {
            _=try hub.submit("Fifth task",to:.init(id:5,pid:5,name:"Test"),using:profile.id)
        }
        session.acceptLocalFinal("Stop everything",turn:1,store:context.store)
        await Task.yield()
        #expect(hub.running==0 && hub.pinned==nil)
        #expect(server.requests.isEmpty && server.connections==0)
    }

    @Test func discoveryAndProfileRoutingOverHTTP() async throws {
        let ack = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTP([
            .catalog(["fixture-vl:7b", "fixture-text", "fixture-vl:7b"]),
            .chat("finish fixture\n", tail: "second fragment", gate: ack),
            .chat("Vision received")
        ])
        defer { ack.signal(); server.stop() }
        let context = try ModelContext()
        let text = try await context.add("fixture-text", at: server, vision: false)
        let vision = try await context.add("fixture-vl:7b", at: server, vision: true)
        let endpoint = try CompatibleEndpoint(baseURL: text.baseURL)
        try #require(endpoint.isLocal)
        let ids = try await endpoint.models(key: context.profiles.key(for: text))
        #expect(ids == [text.model, vision.model])

        let images = try [syntheticFrame(0), syntheticFrame(0.5), syntheticFrame(1)]
        try #require(Set(images).count == 3)
        let trial = TextTrial(model: "unused", text: "Synthetic comparison", speed: "Standard", effort: nil,
                              image: images[2], agentInstructions: "Read only these fixtures.",
                              earlierImages: Array(images.prefix(2)))
        context.profiles.select(text.id)
        let route = context.route(text)
        context.profiles.select(vision.id)
        #expect(route.local && !route.vision)
        var received: [String] = []
        let result = try await route.compatible(trial) { piece, _ in
            received.append(piece)
            if piece == "finish fixture\n" { ack.signal() }
        }
        #expect(received == ["finish fixture\n", "second fragment"])
        #expect(result == received.joined())
        let visionResult = try await context.route(vision).compatible(trial) { _, _ in }
        #expect(visionResult == "Vision received")

        let calls = server.requests
        try #require(calls.count == 3)
        #expect(server.connections == 3)
        calls[0].checkLocal()
        #expect(calls[0].line.hasPrefix("GET /v1/models HTTP/"))
        #expect(calls[0].headers["accept"] == "application/json")
        #expect(calls[0].body.isEmpty)
        let instructions = try #require(trial.agentInstructions)
        #expect(try calls[1].chatInput(model: text.model, system: instructions) == trial.text)
        #expect(try calls[2].chatInput(model: vision.model, system: instructions, images: images) == trial.text)
        #expect(server.failures.isEmpty)
        #expect(await context.credentials.calls == 0)
    }

    @Test func localTextModelCanLoadAfterUploadWithoutASecondConnection() async throws {
        let server = try LoopbackHTTP([.coldChat("Ready")])
        defer { server.stop() }
        let context = try ModelContext()
        let model = try await context.add("cold-text", at: server, vision: false)
        let result = try await context.route(model).runWindow("Read fixture", instructions: "Text only", image: Data())
        #expect(result == "Ready")
        try #require(server.requests.count == 1)
        #expect(server.connections == 1)
        #expect(try server.requests[0].chatInput(model: model.model, system: "Text only") == "Read fixture")
        #expect(server.failures.isEmpty)
        #expect(await context.credentials.calls == 0)
    }

    @Test func cancellingAnOpenResponseAfterFirstDeltaStopsTheRoute() async throws {
        let hold = DispatchSemaphore(value: 0)
        let server = try LoopbackHTTP([.chat("first", tail: "late", gate: hold)])
        defer { hold.signal(); server.stop() }
        let context = try ModelContext()
        let model = try await context.add("text", at: server, vision: false)
        let route = context.route(model)
        let trial = TextTrial(model: model.model, text: "Fixture", speed: "Standard",
                              effort: nil, agentInstructions: "Text only")
        let (events, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(2))
        let task = Task {
            defer { sink.finish() }
            return try await route.compatible(trial) { part, _ in sink.yield(part) }
        }
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == "first")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await iterator.next() == nil)
        #expect(server.requests.count == 1)
        #expect(await context.credentials.calls == 0)
    }

    @Test func refusedConnectionsDoNotFallBackToTheSelectedModel() async throws {
        // On Darwin this reserved, non-listening port can silently drop SYNs
        // instead of immediately returning ECONNREFUSED. Both must fail closed.
        let offline = try LoopbackHTTP(nil)
        defer { offline.stop() }
        let available = try LoopbackHTTP([.chat(#"{"finish":"answer","message":"Wrong provider"}"#)])
        defer { available.stop() }
        let context = try ModelContext()
        let missing = try await context.add("offline-text", at: offline, vision: false)
        let other = try await context.add("available-text", at: available, vision: false)
        context.profiles.select(other.id)
        let endpoint = try CompatibleEndpoint(baseURL: missing.baseURL)
        await #expect(throws: CompatibleEndpoint.Failure.unavailable) { try await endpoint.models(key: nil) }
        let trial = TextTrial(model: missing.model, text: "Fixture", speed: "Standard", effort: nil,
                              agentInstructions: "Read only these fixtures.")
        await #expect(throws: CompatibleEndpoint.Failure.unavailable) {
            try await context.route(missing).compatible(trial) { _, _ in
                Issue.record("A failed local route yielded text")
            }
        }

        let surface = SyntheticWindow("Offline", before: try syntheticFrame(0), after: try syntheticFrame(1))
        let hub = AgentHub(store: context.store, profiles: context.profiles) { _ in surface }
        defer { hub.shutdown() }
        let target = WindowWorkspace.Choice(id: 301, pid: 901, name: "Offline")
        let job = try hub.submit("Read this fixture", to: target, using: missing.id)
        await job.waitUntilDone()
        #expect(!job.active && !job.complete)
        #expect(job.profileID == missing.id && job.calls == 1 && job.steps == 0)
        #expect(job.status == CompatibleEndpoint.Failure.unavailable.localizedDescription)
        #expect(surface.pressed.isEmpty && surface.closes == 1)
        #expect(available.connections == 0 && available.requests.isEmpty)
        #expect(context.profiles.selectedID == other.id)
        #expect(await context.credentials.calls == 0)
    }

    @Test func hubRunsIndependentWindowsAndContinuesWithTheNewObservation() async throws {
        let allowFirstToFinish = DispatchSemaphore(value: 0)
        let viewer = try LoopbackHTTP([
            .chat(#"{"actions":[{"type":"press","index":1}]}"#, gate: allowFirstToFinish),
            .chat(#"{"finish":"done","message":"Panel opened"}"#)
        ])
        defer { allowFirstToFinish.signal(); viewer.stop() }
        let reader = try LoopbackHTTP([.chat(#"{"finish":"answer","message":"List closed"}"#)])
        defer { reader.stop() }
        let context = try ModelContext()
        let imageProfile = try await context.add("viewer-vl", at: viewer, vision: true)
        let rowProfile = try await context.add("reader-text", at: reader, vision: false)
        context.profiles.select(rowProfile.id)
        let panel = WindowWorkspace.Choice(id: 101, pid: 701, name: "Panel")
        let list = WindowWorkspace.Choice(id: 202, pid: 802, name: "List")
        let before = try syntheticFrame(0)
        let after = try syntheticFrame(1)
        let panelSurface = SyntheticWindow(panel.name, before: before, after: after)
        let listSurface = SyntheticWindow(list.name, before: try syntheticFrame(0.25), after: after)
        let hub = AgentHub(store: context.store, profiles: context.profiles) { choice in
            #expect(choice == panel || choice == list)
            return choice == panel ? panelSurface : listSurface
        }
        defer { hub.shutdown() }
        let first = try hub.submit("Reveal the panel", to: panel, using: imageProfile.id)
        let second = try hub.submit("Report the list state", to: list, using: rowProfile.id)
        #expect(hub.running == 2)
        #expect(first.target == panel && first.profileID == imageProfile.id)
        #expect(second.target == list && second.profileID == rowProfile.id)
        #expect(first.id != second.id && !first.external && !second.external)

        // The first response cannot finish until the independent reader has
        // completed. Neither ordering nor correctness relies on a sleep.
        await second.waitUntilDone()
        #expect(second.complete && second.steps == 1 && second.calls == 1)
        #expect(second.status == "List closed")
        #expect(listSurface.reads == 1 && listSurface.pressed.isEmpty && listSurface.closes == 1)
        #expect(first.active && hub.running == 1)
        #expect(panelSurface.pressed.isEmpty)
        allowFirstToFinish.signal()
        await first.waitUntilDone()
        #expect(first.complete && first.steps == 2 && first.calls == 2)
        #expect(first.status == "Panel opened")
        #expect(panelSurface.reads == 2 && panelSurface.pressed == [1] && panelSurface.closes == 1)
        #expect(hub.running == 0 && hub.tasks.count == 2)

        let panelCalls = viewer.requests
        let listCalls = reader.requests
        try #require(panelCalls.count == 2 && listCalls.count == 1)
        #expect(viewer.connections == 2 && reader.connections == 1)
        let system = WindowAgent.instructions
        let start = try panelCalls[0].chatInput(model: imageProfile.model, system: system, images: [before])
        let continuation = try panelCalls[1].chatInput(model: imageProfile.model, system: system, images: [after])
        let independent = try listCalls[0].chatInput(model: rowProfile.model, system: system)
        #expect(start.contains("Step 1") && start.contains("Panel closed"))
        #expect(continuation.contains("Step 2") && continuation.contains("Panel open"))
        #expect(continuation.contains("press delivered") && !continuation.contains("Panel closed"))
        for prompt in [start, continuation] {
            #expect(prompt.contains("Reveal the panel"))
            #expect(!prompt.contains("List closed") && !prompt.contains("Report the list state"))
        }
        #expect(independent.contains("Report the list state") && independent.contains("List closed"))
        #expect(!independent.contains("Reveal the panel") && !independent.contains("Panel closed"))
        #expect(viewer.failures.isEmpty && reader.failures.isEmpty)
        #expect(await context.credentials.calls == 0)
    }
}
#endif
