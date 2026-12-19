#if SWIFT_PACKAGE
import AssistantCore
import Darwin
import Foundation
import Testing
@testable import DesktopAssistant

// Only the window and persistence boundaries are fakes. Each client is the real
// stdio program and connects to the socket opened by AgentHub.share.
private final class BridgeDefaults: UserDefaults {
    override func data(forKey defaultName: String) -> Data? { nil }
    override func set(_ value: Any?, forKey defaultName: String) {}
}

private struct NoBridgeCredentials: AgentCredentialStore {
    private func unexpected() throws -> Never {
        Issue.record("A shared window must never use a provider account.")
        throw WindowPlanError.invalid
    }
    func load(_ id: AgentCredentialID) throws -> String { try unexpected() }
    func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
        try unexpected()
    }
    func remove(_ id: AgentCredentialID) throws { try unexpected() }
}

@MainActor private final class BridgeSurface: WindowSurface {
    let name: String
    let jpeg: Data
    var reads = 0
    var operations: [WindowOperation] = []
    var closes = 0
    var lateCalls = 0
    var holdPress = false
    var failNextRead = false
    var unconfirmedPress = false
    private var suspended: CheckedContinuation<Void, Never>?
    var pressing: Bool { suspended != nil }

    init(_ name: String, tag: UInt8) {
        self.name = name
        // One synthetic grayscale pixel with a distinct JPEG comment for each window.
        var bytes = Data(base64Encoded: "/9j/2wBDAAEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQH/wAALCAABAAEBAREA/8QAJgABAAAAAAAAAAAAAAAAAAAAABABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQAAPwA//9k=")!
        bytes.insert(contentsOf: [0xff, 0xfe, 0, 3, tag], at: 2)
        jpeg = bytes
    }

    private func checkOpen() throws {
        if closes != 0 {
            lateCalls += 1
            throw WindowPlanError.unknown
        }
    }

    func readWindow() async throws -> WindowSample {
        try checkOpen()
        reads += 1
        if failNextRead {
            failNextRead = false
            throw WindowWorkspace.Failure.capture
        }
        var count=0, label="", scroll=0.0
        for operation in operations {
            switch operation {
            case .press: count+=1
            case .set(_,let value): label=value
            case .scroll(_,let down): scroll += down ? 1 : -1
            case .wait: break
            }
        }
        let evidence=WindowReadback(controls:[
            1:.init(id:1,role:"AXButton",label:"Increment",group:1),
            4:.init(id:4,role:"AXStaticText",label:"Count \(count)",group:1),
            2:.init(id:2,role:"AXTextField",label:"Label",value:label),
            3:.init(id:3,role:"AXScrollBar",label:"",number:scroll)
        ],complete:true)
        let text = """
        [#1] AXButton "Increment" (press)
        [#2] AXTextField "Label" value="\(label)" (set)
        [#3] AXScrollBar (scrollUp,scrollDown)
        [#4] AXStaticText "Count \(count)" (read)
        [#5] AXStaticText "\(name) operations \(operations.count)" (read)
        """
        return WindowSample(image: jpeg, text: text, size: CGSize(width: 1, height: 1), readback:evidence)
    }

    func press(_ index: Int) async throws {
        try checkOpen()
        guard index == 1 else { throw WindowPlanError.unsupported }
        operations.append(.press(index))
        if unconfirmedPress {
            unconfirmedPress = false
            throw WindowWorkspace.Failure.uncertain
        }
        if holdPress {
            holdPress = false
            await withCheckedContinuation { suspended = $0 }
        }
    }
    func set(_ index: Int, value: String) async throws {
        try checkOpen()
        guard index == 2 else { throw WindowPlanError.unsupported }
        operations.append(.set(index, value))
    }
    func scroll(_ index: Int, down: Bool) async throws {
        try checkOpen()
        guard index == 3 else { throw WindowPlanError.unsupported }
        operations.append(.scroll(index, down))
    }
    func resumePress() {
        suspended?.resume()
        suspended = nil
    }
    func close() {
        closes += 1
        resumePress()
    }
}

private struct BridgeResponse: Decodable {
    struct Content: Decodable {
        let type: String
        let text: String?
        let data: String?
        let mimeType: String?
    }
    struct Result: Decodable, Sendable {
        struct Tool: Decodable { let name: String }
        struct Receipt: Decodable, Equatable, Sendable {
            let state: String
            // A disconnected adapter cannot know either count.
            let attempted: Int?
            let acknowledged: Int?
            let requiresFreshObservation: Bool
            let retrySafe: Bool
        }
        struct Metadata: Decodable, Sendable { let cloudyAction: Receipt? }
        let _meta: Metadata?
        var receipt: Receipt? { _meta?.cloudyAction }
        let protocolVersion: String?
        let tools: [Tool]?
        let isError: Bool?
        let content: [Content]?
        var text: String { content?.first(where: { $0.type == "text" })?.text ?? "" }
        var image: Content? { content?.first(where: { $0.type == "image" }) }
        func snapshot() throws -> UUID {
            try #require(isError == false)
            let row = try #require(text.split(separator: "\n").first)
            try #require(row.hasPrefix("Snapshot "))
            return try #require(UUID(uuidString: String(row.dropFirst("Snapshot ".count))))
        }
    }
    let jsonrpc: String
    let id: Int
    let result: Result
}

private enum BridgeFixtureError: Error {
    case timedOut, pipeClosed, oversizedResponse, invalidLaunch
}

@MainActor private final class BridgeGuest {
    struct Configuration: Decodable {
        struct Launch: Decodable { let command: String; let args: [String] }
        let mcpServers: [String: Launch]
    }
    private let input = Pipe()
    private let output = Pipe()
    private let diagnostics = Pipe()
    private var sequence = 0
    let process = Process()
    let socket: URL

    init(config: String, workspace: UUID, directory: URL, helper: URL, partner: UUID? = nil) throws {
        let entries = try JSONDecoder().decode(Configuration.self, from: Data(config.utf8)).mcpServers
        let launch = try #require(entries.values.first)
        let args = launch.args
        if let partner {
            let broker = helper.deletingLastPathComponent().appendingPathComponent("WindowMCP/cloudy-windows.mjs")
            guard entries.count == 1, launch.command == AgentHub.nodePath,
                  args.count == 9, args == [broker.path,"--socket",args[2],
                    "--app","1 North",workspace.uuidString,"--app","2 South",partner.uuidString]
            else {throw BridgeFixtureError.invalidLaunch}
            socket = URL(fileURLWithPath:args[2])
            process.arguments=args
        } else {
            guard entries.count == 1, launch.command == "/usr/bin/python3", args.count == 6,
                  args[0] == "-I", URL(fileURLWithPath: args[1]).lastPathComponent == "cloudy-mcp",
                  args[2] == "--workspace", args[3] == workspace.uuidString, args[4] == "--socket"
            else { throw BridgeFixtureError.invalidLaunch }
            socket = URL(fileURLWithPath: args[5])
            // SwiftPM runs from a test bundle. Resolve only the helper to this checkout.
            var arguments = args
            arguments[1] = helper.path
            process.arguments = arguments
        }
        guard socket.deletingLastPathComponent().path == directory.path else {
            throw BridgeFixtureError.invalidLaunch
        }
        process.executableURL = URL(fileURLWithPath: launch.command)
        process.currentDirectoryURL = directory
        process.environment = ["HOME": directory.path, "TMPDIR": directory.path, "PATH": "/usr/bin:/bin"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        let fd = output.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw BridgeFixtureError.pipeClosed }
        try process.run()
    }

    func initialize() async throws {
        let hello = try await request("initialize", [
            "protocolVersion": "2025-11-25", "capabilities": [String: String](),
            "clientInfo": ["name": "integration-fixture", "version": "1"]
        ])
        try #require(hello.protocolVersion == "2025-11-25")
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        let listing = try await request("tools/list", [:])
        #expect(listing.tools?.map(\.name) == ["observe", "act"])
    }

    private func send(_ message: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: message)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func request(_ method: String, _ params: [String: Any]) async throws -> BridgeResponse.Result {
        sequence += 1
        let id = sequence
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        // A blocking readline on MainActor would starve the real AgentHub handler.
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var frame = Data()
        var bytes = [UInt8](repeating: 0, count: 4096)
        while ContinuousClock.now < deadline {
            let n = Darwin.read(output.fileHandleForReading.fileDescriptor, &bytes, bytes.count)
            if n > 0 {
                frame.append(contentsOf: bytes.prefix(n))
                guard frame.count <= 65_536 else { throw BridgeFixtureError.oversizedResponse }
                if frame.last == 10 {
                    let reply = try JSONDecoder().decode(BridgeResponse.self, from: frame)
                    try #require(reply.id == id && reply.jsonrpc == "2.0")
                    return reply.result
                }
            } else if n == -1 && (errno == EAGAIN || errno == EINTR) {
                try await Task.sleep(for: .milliseconds(5))
            } else {
                throw BridgeFixtureError.pipeClosed
            }
        }
        throw BridgeFixtureError.timedOut
    }

    func observe(_ arguments: [String: Any] = [:]) async throws -> BridgeResponse.Result {
        try await request("tools/call", ["name": "observe", "arguments": arguments])
    }
    /// Exercise a single SDK connection with more than one in-flight RPC.
    /// Preserve all frames, even when several replies share a pipe read.
    func overlap(north:UUID,south:UUID) async throws -> [BridgeResponse.Result] {
        let first=sequence+1
        for (app,token) in [("1 North",Optional(north)),("1 North",nil),("2 South",Optional(south))] {
            var args:[String:Any]=["app":app]
            if let token {
                args["snapshot"]=token.uuidString
                args["actions"]=[["type":"press","index":1] as [String:Any]]
            }
            sequence+=1
            try send(["jsonrpc":"2.0","id":sequence,"method":"tools/call",
                      "params":["name":token==nil ? "observe":"act","arguments":args] as [String:Any]])
        }
        var replies=[Int:BridgeResponse.Result]()
        var packet=Data()
        var bytes=[UInt8](repeating:0,count:4096)
        let until=ContinuousClock.now.advanced(by:.seconds(8))
        while replies.count<3 && ContinuousClock.now<until {
            let n=Darwin.read(output.fileHandleForReading.fileDescriptor,&bytes,bytes.count)
            if n>0 {
                packet.append(contentsOf:bytes.prefix(n))
                guard packet.count<=65_536 else {throw BridgeFixtureError.oversizedResponse}
                while let end=packet.firstIndex(of:10) {
                    let reply=try JSONDecoder().decode(BridgeResponse.self,from:packet[..<end])
                    guard (first...sequence).contains(reply.id),replies[reply.id]==nil else {throw BridgeFixtureError.invalidLaunch}
                    replies[reply.id]=reply.result
                    packet.removeSubrange(...end)
                }
            } else if n == -1 && (errno==EAGAIN || errno==EINTR) {
                try await Task.sleep(for:.milliseconds(5))
            } else {throw BridgeFixtureError.pipeClosed}
        }
        guard replies.count==3 else {throw BridgeFixtureError.timedOut}
        return (first...sequence).compactMap {replies[$0]}
    }
    func act(_ snapshot: UUID, _ actions: [[String: Any]], app:String?=nil) async throws -> BridgeResponse.Result {
        var args:[String:Any]=["snapshot":snapshot.uuidString,"actions":actions]
        if let app {args["app"]=app}
        return try await request("tools/call", ["name":"act","arguments":args])
    }

    func endInput() { try? input.fileHandleForWriting.close() }
    func verifyExit() throws {
        #expect(process.terminationReason == .exit)
        #expect(process.terminationStatus == 0)
        let errors = try diagnostics.fileHandleForReading.readToEnd()
        #expect(errors?.isEmpty != false)
    }

    func close() {
        endInput()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        try? output.fileHandleForReading.close()
        try? diagnostics.fileHandleForReading.close()
    }
}

@MainActor private func bridgeEventually(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition() {
        guard ContinuousClock.now < deadline else { throw BridgeFixtureError.timedOut }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor private final class BridgeFixture {
    static let northLaunch = Date(timeIntervalSince1970: 100)
    static func northWindow(launched: Date) -> WindowWorkspace.Choice {
        .init(id: 31, pid: 70_001, name: "North", bundle: "fixture.north", launched: launched)
    }
    let first = BridgeFixture.northWindow(launched: BridgeFixture.northLaunch)
    let second = WindowWorkspace.Choice(id: 32, pid: 70_002, name: "South")
    let north = BridgeSurface("North", tag: 1)
    let south = BridgeSurface("South", tag: 2)
    let hub: AgentHub
    let directory: URL
    private let helper: URL
    private var guests: [BridgeGuest] = []

    init() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        helper = root.appendingPathComponent("tools/cloudy-mcp")
        directory = root.appendingPathComponent(".build/b" + UUID().uuidString.prefix(8))
        let defaults = BridgeDefaults()
        let store = SettingsStore(defaults: defaults)
        let profiles = AgentProfiles(owner: store.profile, defaults: defaults, credentials: NoBridgeCredentials())
        let surfaces = [(first, north), (second, south)]
        hub = AgentHub(store: store, directory: directory, profiles: profiles) { choice in
            surfaces.first(where: { $0.0 == choice })?.1 ??
                BridgeSurface(choice.name, tag: UInt8(truncatingIfNeeded: choice.id))
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func grouped(_ one:WindowAgent,_ two:WindowAgent) async throws -> BridgeGuest {
        let json=try #require(hub.groupedConfig([one.id,two.id]))
        let guest=try BridgeGuest(config:json,workspace:one.id,directory:directory,helper:helper,partner:two.id)
        guests.append(guest)
        try await guest.initialize()
        return guest
    }
    func connect(_ agent: WindowAgent) async throws -> BridgeGuest {
        let guest = try BridgeGuest(config: #require(hub.config(agent)), workspace: agent.id,
                                    directory: directory, helper: helper)
        guests.append(guest)
        var info = stat()
        try #require(lstat(directory.path, &info) == 0)
        #expect(info.st_uid == getuid() && info.st_mode & 0o777 == 0o700)
        try #require(lstat(guest.socket.path, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFSOCK)
        #expect(info.st_uid == getuid() && info.st_mode & 0o777 == 0o600)
        try await guest.initialize()
        return guest
    }

    static func run(_ body: @MainActor (BridgeFixture) async throws -> Void) async throws {
        let fixture = try BridgeFixture()
        defer {
            fixture.hub.shutdown()
            for guest in fixture.guests { guest.close() }
            try? FileManager.default.removeItem(at: fixture.directory)
        }
        try await body(fixture)
        fixture.hub.shutdown()
        for guest in fixture.guests { guest.endInput() }
        try await bridgeEventually {
            fixture.guests.allSatisfy {
                !$0.process.isRunning && !FileManager.default.fileExists(atPath: $0.socket.path)
            }
        }
        for guest in fixture.guests { try guest.verifyExit() }
        #expect(fixture.north.lateCalls == 0 && fixture.south.lateCalls == 0)
    }
}

@MainActor struct BridgeIntegrationTests {
    @Test func packagedMCPChecksTheSelectedPythonWithoutInvokingTheInstallShim() {
        let adapter = URL(fileURLWithPath: #filePath)
        let selector = "/usr/bin/xcode-select"
        let developer = "/Fixture Tools/Contents/Developer"
        let python = developer + "/usr/bin/python3"
        var commands: [String] = []
        var selected: String?
        var shim = false
        var installed = false
        var result: String?
        func check() -> AgentHub.MCPIssue? {
            commands.removeAll()
            return AgentHub.mcpPreflight(adapter: adapter, executable: { path in
                path == "/usr/bin/python3" ? shim : installed && path == python
            }) { path, arguments in
                commands.append(path)
                if path == selector {
                    #expect(arguments == ["--print-path"])
                    return selected
                }
                #expect(path == python)
                #expect(Array(arguments.prefix(3)) == ["-I", "-B", "-c"])
                return result
            }
        }
        #expect(check() == .tools)
        #expect(commands.isEmpty)
        shim = true
        #expect(check() == .tools)
        #expect(commands == [selector])
        selected = developer + "\n"
        #expect(check() == .tools)
        #expect(commands == [selector])
        installed = true
        #expect(check() == .tools)
        result = "False\n"
        #expect(check() == .tools)
        result = "True\n"
        #expect(check() == nil)
        #expect(commands == [selector, python])
        #expect(AgentHub.mcpPreflight(adapter: nil) == .adapter)
    }

    @Test func unavailableMCPDoesNotOpenASocketOrReserveAWindowAndCanRetry() async throws {
        try await BridgeFixture.run { f in
            await f.hub.checkMCP { .tools }
            #expect(throws: AgentHub.MCPIssue.tools) { _ = try f.hub.share(f.first) }
            #expect(f.hub.tasks.isEmpty && f.hub.running == 0)
            let contents = try FileManager.default.contentsOfDirectory(atPath: f.directory.path)
            #expect(contents.isEmpty)
            await f.hub.checkMCP { nil }
            let job = try f.hub.share(f.first)
            #expect(f.hub.config(job) != nil)
            job.stop()
            try await bridgeEventually {
                (try? FileManager.default.contentsOfDirectory(atPath: f.directory.path)) == []
            }
        }
    }

    @Test func longSocketPathsKeepThePrivateDirectoryAndReserveTheTerminatingByte() async throws {
        try await BridgeFixture.run { f in
            let limit = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
            let padding = limit - 1 - "/0123456789".utf8.count - f.directory.path.utf8.count - "/π".utf8.count
            func folder(_ count: Int) -> URL {
                f.directory.appendingPathComponent("π" + String(repeating: "x", count: count), isDirectory: true)
            }
            if padding >= 11 {
                let normal = try AgentBridge.socketURL(in: folder(padding - 11))
                #expect(normal.path.utf8.count == limit - 1 && normal.pathExtension == "sock")
            }
            let tooLong = folder(max(0, padding + 1))
            #expect(throws: AgentBridge.Failure.pathTooLong) { _ = try AgentBridge.socketURL(in: tooLong) }

            let directory = padding >= 0 ? folder(padding) : f.directory
            let bridge = try AgentBridge(directory: directory) { _ in .failed }
            defer { bridge.stop() }
            let path = bridge.url.path
            #expect(bridge.url.deletingLastPathComponent().path == directory.path)
            #expect(path.utf8.count < limit && bridge.url.lastPathComponent.utf8.count == 10)
            if padding >= 0 { #expect(path.utf8.count == limit - 1) }
            var info = stat()
            let parentStatus = lstat(directory.path, &info)
            try #require(parentStatus == 0)
            #expect(info.st_uid == getuid() && info.st_mode & 0o777 == 0o700)
            let socketStatus = lstat(path, &info)
            try #require(socketStatus == 0)
            #expect(info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == getuid() && info.st_mode & 0o777 == 0o600)
            bridge.stop()
            try await bridgeEventually { !FileManager.default.fileExists(atPath: path) }
        }
    }

    @Test func onlyObserveEvaluatesTheImageEncoder() async throws {
        let workspace = UUID()
        let observe = AgentBridgeRequest(tool: .observe, arguments: .init(
            workspace: workspace, snapshot: nil, actions: nil))
        let act = AgentBridgeRequest(tool: .act, arguments: .init(
            workspace: workspace, snapshot: UUID(), actions: [.press(1)]))
        let handler: AgentBridge.Handler = { request in
            func encode() -> String {
                #expect(request.tool == .observe)
                return "fixture"
            }
            return AgentBridgeReply(ok: true, text: "Done", jpeg: encode())
        }
        for request in [act, observe] {
            let reply = await AgentBridge.respond(to: request, handler: handler)
            let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reply))
            let body = try #require(raw as? [String: Any])
            #expect(Set(body.keys) == (request.tool == .act ? ["ok", "text"] : ["ok", "text", "jpeg"]))
            #expect(reply.jpeg == (request.tool == .act ? nil : "fixture"))
        }
    }

    @Test(arguments: [false, true])
    func failedBatchesReportOnlyTheirOwnMutationProgress(grouped: Bool) async throws {
        if grouped && AgentHub.nodePath == nil { return }
        try await BridgeFixture.run { f in
            let agent = try f.hub.share(f.first)
            let guest: BridgeGuest
            let app: String? = grouped ? "1 North" : nil
            if grouped {
                let partner = try f.hub.share(f.second)
                guest = try await f.grouped(agent, partner)
            } else {
                guest = try await f.connect(agent)
            }
            func snapshot() async throws -> UUID {
                try await guest.observe(app.map { ["app": $0] } ?? [:]).snapshot()
            }
            let press: [String: Any] = ["type": "press", "index": 1]
            let unsupported: [String: Any] = ["type": "press", "index": 2]
            // A syntactically valid duplicate must return a refusal with
            // counts, not an ambiguous transport error or partial input.
            let duplicate = try await guest.act(snapshot(), [press, unsupported, press], app: app)
            #expect(duplicate.isError == true && duplicate.image == nil)
            #expect(duplicate.receipt == .init(state: "refused", attempted: 0, acknowledged: 0,
                                               requiresFreshObservation: true, retrySafe: false))
            #expect(f.north.operations.isEmpty && f.south.operations.isEmpty)
            let pending: [String: Any] = ["type": "wait", "text": "fixture only"]
            let initial = try await snapshot()
            let partial = try await guest.act(initial, [press, unsupported, pending], app: app)
            #expect(partial.isError == true && partial.image == nil)
            #expect(partial.text.contains("Partial result") && partial.text.contains("Observe again"))
            #expect(partial.receipt == .init(state: "partial", attempted: 2, acknowledged: 1,
                                             requiresFreshObservation: true, retrySafe: false))
            let spent = try await guest.act(initial, [press], app: app)
            #expect(spent.receipt == .init(state: "refused", attempted: 0, acknowledged: 0,
                                           requiresFreshObservation: true, retrySafe: false))
            #expect(f.north.operations == [.press(1)])
            let refused = try await guest.act(snapshot(), [unsupported], app: app)
            #expect(refused.receipt == .init(state: "refused", attempted: 1, acknowledged: 0,
                                             requiresFreshObservation: true, retrySafe: false))

            f.north.unconfirmedPress = true
            let edit: [String: Any] = ["type": "set", "index": 2, "value": "fixture only"]
            let unknown = try await guest.act(snapshot(), [edit, press, pending], app: app)
            #expect(unknown.receipt == .init(state: "uncertain", attempted: 2, acknowledged: 1,
                                             requiresFreshObservation: true, retrySafe: false))
            #expect(unknown.text.contains("uncertain") && !unknown.text.contains("fixture only"))

            for wait in [false, true] {
                let token = try await snapshot()
                f.north.failNextRead = true
                let actions = wait ? [press, ["type": "wait", "text": "fixture only"]] : [press]
                let failedRead = try await guest.act(token, actions, app: app)
                #expect(failedRead.receipt == .init(state: "partial", attempted: 1, acknowledged: 1,
                                                    requiresFreshObservation: true, retrySafe: false))
                #expect(!failedRead.text.contains("fixture only"))
            }
            #expect(f.north.operations == [.press(1), .set(2, "fixture only"), .press(1), .press(1), .press(1)])
            #expect(f.south.operations.isEmpty && f.south.reads == 0)
        }
    }

    @Test func quittingOneOfFourAppsReleasesOnlyItsSlotAndIgnoresAnOldExitAfterRelaunch() async throws {
        try await BridgeFixture.run { f in
            let north = try f.hub.share(f.first)
            let south = try f.hub.share(f.second)
            let east = try f.hub.share(.init(id: 33, pid: 70_003, name: "East"))
            let west = try f.hub.share(.init(id: 34, pid: 70_004, name: "West"))
            let original = [north.id, south.id, east.id, west.id]
            let southConfig = try #require(f.hub.config(south))
            let guest = try await f.connect(south)
            f.hub.pinned = f.second
            let launch = BridgeFixture.northLaunch
            f.hub.processDidExit(pid: f.first.pid, bundle: "fixture.other", launched: launch)
            #expect(f.hub.running == 4)
            f.hub.processDidExit(pid: f.first.pid, bundle: "fixture.north", launched: launch)
            #expect(!north.active && f.north.closes == 1 && f.hub.config(north) == nil)
            #expect(f.hub.running == 3 && f.hub.pinned == f.second)
            #expect(f.hub.sharedWindows.map(\.id) == [south.id, east.id, west.id])
            #expect(f.hub.groupedConfig(original) == nil)
            #expect(f.hub.config(south) == southConfig && f.south.closes == 0)
            let surviving = try await guest.observe()
            #expect(surviving.isError == false && surviving.text.contains("South operations 0"))

            // Reuse the PID, window ID, name and bundle. Only the launch date changes.
            let next = BridgeFixture.northWindow(launched: launch.addingTimeInterval(1))
            let replacement = try f.hub.share(next)
            f.hub.pinned = next
            f.hub.processDidExit(pid: f.first.pid, bundle: "fixture.north", launched: launch)
            f.hub.processDidExit(pid: next.pid, bundle: "fixture.north", launched: nil) { $0 == next.pid }
            #expect(f.hub.pinned == next && replacement.active && f.hub.running == 4)
            #expect(f.hub.sharedWindows.map(\.id) == [south.id, east.id, west.id, replacement.id])
            #expect(f.hub.groupedConfig(original) == nil)
            #expect(f.north.closes == 1 && f.hub.config(south) == southConfig)
            f.hub.processDidExit(pid: next.pid, bundle: nil, launched: nil) { _ in false }
            #expect(!replacement.active && f.hub.pinned == nil && f.hub.running == 3)
        }
    }

    @Test func exitClearsAnIdlePinAndCancelsOnlyTheMatchingPlanner() async throws {
        try await BridgeFixture.run { f in
            let south = try f.hub.share(f.second)
            let launch = BridgeFixture.northLaunch
            f.hub.pinned = f.first
            f.hub.processDidExit(pid: f.first.pid, bundle: "fixture.north", launched: launch)
            #expect(f.hub.pinned == nil && south.active)

            let nextLaunch = launch.addingTimeInterval(1)
            let next = BridgeFixture.northWindow(launched: nextLaunch)
            f.hub.pinned = next
            // Deliver both exits on this actor before the planner can start.
            let job = try f.hub.submit("Read the count", to: next, using: nil)
            f.hub.processDidExit(pid: next.pid, bundle: "fixture.north", launched: launch)
            #expect(f.hub.pinnedTask === job && job.active)
            f.hub.processDidExit(pid: next.pid, bundle: "fixture.north", launched: nextLaunch)
            #expect(!job.active && !job.complete && job.calls == 0)
            #expect(f.hub.pinned == nil && f.hub.running == 1)
            #expect(south.active && f.south.closes == 0 && f.hub.config(south) != nil)
        }
    }

    @Test func combinedConfigurationUsesFirstSupportedNodeOrSeparatePythonEntries() async throws {
        try await BridgeFixture.run { f in
            let north = try f.hub.share(f.first)
            let south = try f.hub.share(f.second)
            let ids = [north.id, south.id]
            let paths = ["/old/node", "/current/node", "/newest/node"]
            var checked: [String] = []
            let selected = AgentHub.supportedNode(in: paths) { path in
                checked.append(path)
                return [paths[0]: "v19.9.0\n", paths[1]: "v20.0.0\n", paths[2]: "v24.1.0\n"][path]
            }
            #expect(checked == Array(paths.prefix(2)))
            let raw = try #require(f.hub.groupedConfig(ids, node: selected))
            let sdk = try JSONDecoder().decode(BridgeGuest.Configuration.self, from: Data(raw.utf8)).mcpServers
            #expect(sdk.count == 1 && sdk["cloudy-windows"]?.command == paths[1])
            let newer = AgentHub.supportedNode(in: paths) { $0 == paths[2] ? "v24.1.0" : nil }
            #expect(newer == paths[2])

            let unavailable = AgentHub.supportedNode(in: paths) { path in
                [paths[0]: "v18.20.1", paths[1]: "v20.invalid"][path]
            }
            let fallback = try #require(f.hub.groupedConfig(ids, node: unavailable))
            let python = try JSONDecoder().decode(BridgeGuest.Configuration.self, from: Data(fallback.utf8)).mcpServers
            #expect(python.count == 2)
            for (index, id) in ids.enumerated() {
                let entry = try #require(python["cloudy-window-\(index + 1)"])
                #expect(entry.command == "/usr/bin/python3")
                #expect(Array(entry.args.dropFirst(2).prefix(2)) == ["--workspace", id.uuidString])
            }
        }
    }

    @Test func upstreamLanesLetSouthFinishWhileNorthIsHeldAndQueueTheNextNorthRead() async throws {
        guard AgentHub.nodePath != nil else {return}
        try await BridgeFixture.run { f in
            let north=try f.hub.share(f.first)
            let south=try f.hub.share(f.second)
            let guest=try await f.grouped(north,south)
            let one=try await guest.observe(["app":"1 North"]).snapshot()
            let two=try await guest.observe(["app":"2 South"]).snapshot()
            f.north.holdPress=true
            let work=Task { @MainActor in try await guest.overlap(north:one,south:two) }
            defer {f.north.resumePress();work.cancel()}
            try await bridgeEventually {f.north.pressing && f.south.reads==2}
            #expect(f.north.reads==1 && f.north.operations==[.press(1)] && f.south.operations==[.press(1)])
            f.north.resumePress()
            let replies=try await work.value
            #expect(replies.allSatisfy{$0.isError==false})
            #expect(replies[1].text.contains("North operations 1"))
            #expect(replies[2].text.contains("South operations 1"))
            #expect(f.north.reads==3 && f.south.reads==2)
        }
    }
    @Test func groupMembershipIsExplicitAndStaleConfigurationsAreDeclined() async throws {
        try await BridgeFixture.run { f in
            let north=try f.hub.share(f.first)
            #expect(f.hub.groupedConfig([north.id])==nil)
            let south=try f.hub.share(f.second)
            let ids=[north.id,south.id]
            #expect(f.hub.groupedConfig(ids.reversed())==nil)
            let raw=try #require(f.hub.groupedConfig(ids,node:nil))
            let config=try #require(try JSONSerialization.jsonObject(with:Data(raw.utf8)) as? [String:[String:Any]])
            #expect(config["mcpServers"]?.count==2)
            #expect(raw.contains(north.id.uuidString) && raw.contains(south.id.uuidString))
            north.stop()
            #expect(f.hub.groupedConfig(ids)==nil)
            #expect(f.hub.config(north)==nil)
            let replacement=try f.hub.share(f.first)
            #expect(replacement.id != north.id)
            #expect(f.hub.groupedConfig(ids)==nil)
        }
    }
    @Test(arguments: [false, true])
    func stoppedClientCannotObserveOrActOnResharedWindow(keepListener: Bool) async throws {
        try await BridgeFixture.run { f in
            if keepListener { _ = try f.hub.share(f.second) }
            // This fixture target gets a new surface on every share, even
            // with exactly the same window ID, PID and name.
            let target = WindowWorkspace.Choice(id: 33, pid: 70_003, name: "East")
            let first = try f.hub.share(target)
            let old = try await f.connect(first)
            let original = try await old.observe().snapshot()
            first.stop()
            if !keepListener {
                try await bridgeEventually { !FileManager.default.fileExists(atPath: old.socket.path) }
            }

            let next = try f.hub.share(target)
            let fresh = try await f.connect(next)
            #expect((old.socket == fresh.socket) == keepListener)
            #expect(first.id != next.id && f.hub.config(first) == nil)
            let snapshot = try await fresh.observe().snapshot()
            #expect(original != snapshot)
            let press: [[String: Any]] = [["type": "press", "index": 1]]
            // Even a current snapshot cannot turn a stopped client's call
            // into a success. The current client still owns that snapshot.
            let refused = try await old.act(snapshot, press)
            #expect(refused.isError == true && refused.image == nil)
            let count: Int? = keepListener ? 0 : nil
            #expect(refused.receipt == .init(state: keepListener ? "refused" : "uncertain",
                                             attempted: count, acknowledged: count,
                                             requiresFreshObservation: true, retrySafe: false))
            let applied = try await fresh.act(snapshot, press)
            #expect(applied.isError == false && applied.text.contains("East operations 1"))
            let stale = try await old.observe()
            #expect(stale.isError == true && stale.image == nil)
            #expect(!first.active && !first.complete && next.active && !next.complete)
            let entries = f.hub.activity.entries
            #expect(entries.first(where: { $0.id == first.id })?.state == .stopped)
            #expect(entries.first(where: { $0.id == next.id })?.state == .running)
        }
    }

    @Test func bridgeRejectsPlannerClarificationAndAcceptsLiteralQuestionText() async throws {
        try await BridgeFixture.run { f in
            let job = try f.hub.share(f.first)
            let guest = try await f.connect(job)
            let snapshot = try await guest.observe().snapshot()
            let question = "Which label?"
            let actions: [[String: Any]] = [
                ["type": "press", "index": 1], ["finish": "ask", "message": question]
            ]
            let args: [String: Any] = ["workspace": job.id.uuidString, "snapshot": snapshot.uuidString,
                                       "actions": actions]
            let wire = try JSONSerialization.data(withJSONObject: ["tool": "act", "arguments": args])
            #expect(throws: (any Error).self) { try AgentBridgeRequest.decode(wire) }
            let rejected = try await guest.act(snapshot, actions)
            #expect(rejected.isError == true && rejected.receipt?.state == "refused")
            #expect(rejected.receipt?.attempted == 0 && f.north.operations.isEmpty)
            // The same text as a literal field value is ordinary data.
            // A successful tool call leaves the shared window running.
            let write = try await guest.act(snapshot, [["type": "set", "index": 2, "value": question]])
            #expect(write.isError == false && f.north.operations == [.set(2, question)])
            #expect(job.active && !job.complete && job.conclusion == nil)
        }
    }

    @Test(arguments: [WindowPlan.Conclusion.ask, .answer])
    func plannerClarificationAndAnswerStaySeparateFromMCP(_ outcome: WindowPlan.Conclusion) async {
        let surface = BridgeSurface("North", tag: 1)
        let job = WindowAgent(target: BridgeFixture.northWindow(launched: BridgeFixture.northLaunch),
                              surface: surface, provider: "Fixture", profileID: nil, external: false)
        defer { job.stop() }
        let request = AgentBridgeRequest(tool: .observe, arguments: .init(
            workspace: job.id, snapshot: nil, actions: nil))
        let handler: AgentBridge.Handler = { await job.call($0) }
        let before = await AgentBridge.respond(to: request, handler: handler)
        #expect(!before.ok && before.jpeg == nil && surface.reads == 0)
        // Identical text, different planner outcomes. Punctuation cannot
        // tell a request for clarification from a quoted answer.
        job.run("Read the label") { _, _, _ in
            #"{"finish":"\#(outcome.rawValue)","message":"Which label?"}"#
        }
        await job.waitUntilDone()
        #expect(job.status == "Which label?" && job.conclusion == outcome)
        #expect(!job.active && job.complete == (outcome == .answer))
        let after = await AgentBridge.respond(to: request, handler: handler)
        #expect(!after.ok && after.jpeg == nil && after.text == AgentBridgeReply.failed.text)
    }

    @Test func officialSDKRoutesOnlyTheConfiguredWindows() async throws {
        guard AgentHub.nodePath != nil else {return}
        try await BridgeFixture.run { f in
            let north=try f.hub.share(f.first)
            let south=try f.hub.share(f.second)
            let guest=try await f.grouped(north,south)
            let wrong=try await guest.observe(["app":"3 Outside"])
            #expect(wrong.isError==true)
            #expect(f.north.reads==0 && f.south.reads==0)
            let first=try await guest.observe(["app":"1 North"])
            let second=try await guest.observe(["app":"2 South"])
            #expect(first.image?.data==f.north.jpeg.base64EncodedString())
            #expect(second.image?.data==f.south.jpeg.base64EncodedString())
            let snap=try first.snapshot()
            let goal=[["type":"press","index":1] as [String:Any]]
            let crossed=try await guest.act(snap,goal,app:"2 South")
            #expect(crossed.isError==true && f.south.operations.isEmpty)
            let acted=try await guest.act(snap,goal,app:"1 North")
            #expect(acted.text.contains("North operations 1"))
            let spent=try await guest.act(snap,goal,app:"1 North")
            #expect(spent.isError==true && f.north.operations==[.press(1)])
            north.stop()
            let expired=try await guest.observe(["app":"1 North"])
            #expect(expired.isError==true && expired.image==nil)
            let other=try await guest.act(second.snapshot(),goal,app:"2 South")
            #expect(other.text.contains("South operations 1"))
            #expect(f.south.operations==[.press(1)])
        }
    }
    @Test func observedWindowAcceptsOnlyScopedActionsAndFreshSnapshots() async throws {
        try await BridgeFixture.run { fixture in
            let agent = try fixture.hub.share(fixture.first)
            let client = try await fixture.connect(agent)
            let view = try await client.observe()
            let snapshot = try view.snapshot()
            #expect(view.text.contains("North operations 0"))
            #expect(view.image?.mimeType == "image/jpeg")
            #expect(view.image?.data == fixture.north.jpeg.base64EncodedString())
            for invalid: [String: Any] in [
                ["type": "click", "x": 1, "y": 1],
                ["type": "press", "index": 1, "pid": fixture.second.pid],
                ["type": "press", "index": true],
                ["type": "set", "index": 2, "value": "two\nlines"]
            ] {
                let rejected = try await client.act(snapshot, [["type": "press", "index": 1], invalid])
                #expect(rejected.isError == true)
            }
            #expect(fixture.north.operations.isEmpty && fixture.north.reads == 1)
            let done = try await client.act(snapshot, [
                ["type": "press", "index": 1],
                ["type": "set", "index": 2, "value": "café 雪"],
                ["type": "scroll", "index": 3, "down": false],
                ["type": "wait", "text": "North operations 3"]
            ])
            let next = try done.snapshot()
            #expect(next != snapshot)
            #expect(done.image == nil)
            #expect(done.receipt == nil && view.receipt == nil)
            #expect(done.text.contains("AX text found") && done.text.contains("North operations 3"))
            #expect(agent.steps == 4)
            let replay = try await client.act(snapshot, [["type": "press", "index": 1]])
            #expect(replay.isError == true && replay.text == WindowPlanError.expired.errorDescription)

            // Valid MCP shape, but the surface only supports set on this row.
            // The failed batch must consume its snapshot and skip the later press.
            let unsupported = try await client.act(next, [
                ["type": "press", "index": 2], ["type": "press", "index": 1]
            ])
            #expect(unsupported.isError == true && unsupported.text == WindowPlanError.unsupported.errorDescription)
            let spent = try await client.act(next, [["type": "press", "index": 1]])
            #expect(spent.isError == true && spent.text == WindowPlanError.expired.errorDescription)
            #expect(fixture.north.operations == [.press(1), .set(2, "café 雪"), .scroll(3, false)])
            #expect(fixture.south.reads == 0 && fixture.south.operations.isEmpty)
        }
    }

    @Test func twoGuestProcessesIsolateWindowsAndRejectForeignSnapshots() async throws {
        try await BridgeFixture.run { fixture in
            let north = try fixture.hub.share(fixture.first)
            let sibling = WindowWorkspace.Choice(id: 99, pid: fixture.first.pid, name: "Other window")
            #expect(throws: WindowPlanError.inUse) { _ = try fixture.hub.share(sibling) }
            let south = try fixture.hub.share(fixture.second)
            let a = try await fixture.connect(north)
            let b = try await fixture.connect(south)
            #expect(a.process.processIdentifier != b.process.processIdentifier)
            #expect(a.socket == b.socket)
            #expect(fixture.hub.running == 2 && north.id != south.id)

            let superseded = try await a.observe().snapshot()
            let aView = try await a.observe()
            let bView = try await b.observe()
            let aID = try aView.snapshot()
            let bID = try bView.snapshot()
            #expect(aID != bID && aID != superseded)
            #expect(aView.text.contains("North") && !aView.text.contains("South"))
            #expect(bView.text.contains("South") && !bView.text.contains("North"))
            #expect(aView.image?.data == fixture.north.jpeg.base64EncodedString())
            #expect(bView.image?.data == fixture.south.jpeg.base64EncodedString())
            #expect(aView.image?.data != bView.image?.data)

            // Use a genuine, currently shared second UUID. Neither window should be read.
            let override = try await a.observe(["workspace": south.id.uuidString])
            #expect(override.isError == true && override.image == nil)
            #expect(fixture.north.reads == 2 && fixture.south.reads == 1)
            let stale = try await a.act(superseded, [["type": "press", "index": 1]])
            #expect(stale.isError == true && stale.text == WindowPlanError.expired.errorDescription)
            let foreign = try await b.act(aID, [["type": "press", "index": 1]])
            #expect(foreign.isError == true && foreign.text == WindowPlanError.expired.errorDescription)
            #expect(fixture.north.operations.isEmpty && fixture.south.operations.isEmpty)
            let bDone = try await b.act(bID, [["type": "set", "index": 2, "value": "second"]])
            #expect(bDone.isError == false && bDone.text.contains("South operations 1"))
            let aDone = try await a.act(aID, [["type": "press", "index": 1]])
            #expect(aDone.isError == false && aDone.text.contains("North operations 1"))
            #expect(fixture.north.operations == [.press(1)])
            #expect(fixture.south.operations == [.set(2, "second")])
        }
    }

    @Test func revokingAnInFlightBatchLeavesTheOtherGuestUsable() async throws {
        try await BridgeFixture.run { fixture in
            let north = try fixture.hub.share(fixture.first)
            let south = try fixture.hub.share(fixture.second)
            let a = try await fixture.connect(north)
            let b = try await fixture.connect(south)
            let otherNorth = try await fixture.connect(north)
            let snapshot = try await a.observe().snapshot()
            fixture.north.holdPress = true
            let held = Task { @MainActor in
                try await a.act(snapshot, [
                    ["type": "press", "index": 1],
                    ["type": "set", "index": 2, "value": "must never run"]
                ])
            }
            defer { held.cancel() }
            try await bridgeEventually { fixture.north.pressing }

            let competing = try await otherNorth.act(snapshot, [["type": "press", "index": 1]])
            #expect(competing.isError == true && competing.text == WindowPlanError.inUse.errorDescription)
            #expect(competing.receipt?.state == "refused" && competing.receipt?.attempted == 0)
            #expect(fixture.north.operations == [.press(1)])

            // A is definitely in its first operation when B observes and acts.
            let otherID = try await b.observe().snapshot()
            let otherResult = try await b.act(otherID, [["type": "scroll", "index": 3, "down": true]])
            let nextID = try otherResult.snapshot()
            #expect(fixture.north.pressing && fixture.south.operations == [.scroll(3, true)])
            fixture.hub.remove(north)
            let interrupted = try await held.value
            #expect(interrupted.isError == true && interrupted.image == nil)
            #expect(interrupted.receipt?.state == "partial" && interrupted.receipt?.acknowledged == 1)
            #expect(!north.active && fixture.hub.config(north) == nil)
            #expect(fixture.north.closes == 1 && fixture.north.operations == [.press(1)])

            // Listener is still live. The revoked UUID must fail inside the hub.
            let revoked = try await a.observe()
            #expect(revoked.isError == true && revoked.text == AgentBridgeReply.failed.text)
            let retry = try await a.act(snapshot, [["type": "press", "index": 1]])
            #expect(retry.isError == true && retry.text == AgentBridgeReply.failed.text)
            #expect(fixture.north.reads == 1 && fixture.north.operations == [.press(1)])
            let stillOpen = try await b.act(nextID, [["type": "press", "index": 1]])
            #expect(stillOpen.isError == false && stillOpen.text.contains("South operations 2"))
            #expect(fixture.south.operations == [.scroll(3, true), .press(1)])

            south.stop()
            #expect(fixture.hub.running == 0 && fixture.south.closes == 1)
            try await bridgeEventually { !FileManager.default.fileExists(atPath: b.socket.path) }
            let disconnected = try await b.observe()
            #expect(disconnected.isError == true && disconnected.image == nil)
        }
    }
}
#endif
