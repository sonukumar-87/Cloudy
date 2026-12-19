#if DEBUG
import AppKit
import ApplicationServices
import AssistantCore
import AssistantControl
import Darwin

/// Opt-in signed test. Only newly launched WindowFixture instances are eligible.
@MainActor enum WorkspaceSelfTest {
    // All inputs generated here. No screen reads or mouse events. Cloud
    // trials are opt-in, never triggered by running the offline test suite.
    private final class Wizard:WindowSurface {
        var page=0
        var firstAction:Int?
        var bad=false
        let start=DispatchTime.now().uptimeNanoseconds
        var elapsed:Int {Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000)}
        func readWindow() async throws->WindowSample {
            let rows=[
                "[#1] AXStaticText \"Step one\" (read)\n[#61] AXButton \"Previous\" (press)\n[#4] AXButton \"Next\" (press)",
                "[#2] AXStaticText \"Step two\" (read)\n[#4] AXButton \"Back\" (press)\n[#89] AXButton \"Finish\" (press)",
                "[#6] AXStaticText \"Finished\" (read)"]
            let pages:[[Int:WindowReadback.Control]]=[
                [61:.init(id:61,role:"AXButton",label:"Previous"),4:.init(id:4,role:"AXButton",label:"Next")],
                [4:.init(id:62,role:"AXButton",label:"Back"),89:.init(id:89,role:"AXButton",label:"Finish")],
                [6:.init(id:6,role:"AXStaticText",label:"Finished")]
            ]
            return WindowSample(image:Data(),text:rows[page],size:CGSize(width:480,height:320),
                                readback:.init(controls:pages[page],complete:true))
        }
        func press(_ index:Int) async throws {
            guard page<2,index == [4,89][page] else {bad=true;throw Failure.button}
            if firstAction==nil {firstAction=elapsed}
            page+=1
        }
        func set(_ index:Int,value:String) async throws {bad=true;throw Failure.field}
        func scroll(_ index:Int,down:Bool) async throws {bad=true;throw Failure.button}
        func close() {}
    }

    static func benchmark() async ->Int32 {
        let cli=CommandLine.arguments.contains("--include-codex")
        let prefs=Ephemeral(),clock=ContinuousClock()
        let store=SettingsStore(defaults:prefs)
        let profiles=AgentProfiles(owner:store.profile,defaults:prefs,credentials:Offline(),includesLocalModel:true)
        profiles.speechSettings = store
        guard let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:128,pixelsHigh:128,bitsPerSample:8,
            samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:24),
              let pixels=bitmap.bitmapData else {return 3}
        for y in 0..<128 {for x in 0..<128 {
            let n=y*bitmap.bytesPerRow+x*3
            pixels[n]=0;pixels[n+1]=0;pixels[n+2]=255
        }}
        guard let tile=bitmap.representation(using:.jpeg,properties:[:]) else {return 3}
        let models:[AgentProfile] = cli ? [.onDevice,.codex]:[.onDevice]
        var failures=0
        print("provider,scenario,trial,pass,first_ms,total_ms,calls")
        for model in models {
            if model == .codex {
                guard await CodexPlanner.status()=="Ready with ChatGPT" else {return 2}
                profiles.setLocalOnly(false)
            }
            profiles.select(model.id)
            guard profiles.selected==model,profiles.localOnly==model.runsLocally else {return 5}
            let route=AgentRoute(store:store,profiles:profiles,custom:model)
            let label=model == .codex ? "codex":"qwen"
            defer {model.runtime?.stop();CodexPlanner.discardIdle()}
            for n in 1...3 {
                let trial=TextTrial(model:model.model,text:"Is this tile red, green or blue?",speed:"Standard",
                    effort:nil,image:tile,agentInstructions:"Respond only with the color name in English.")
                let stamp=DispatchTime.now().uptimeNanoseconds
                var first:Int?,partial="",ok=false
                func duration()->Int {Int((DispatchTime.now().uptimeNanoseconds-stamp)/1_000_000)}
                do {
                    let reply=try await route.compatible(trial){part,_ in
                        if first==nil && !part.isEmpty {first=duration()}
                        partial+=part
                    }
                    ok=partial==reply && reply.lowercased().trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))=="blue"
                } catch {}
                print("\(label),color,\(n),\(ok),\(first ?? -1),\(duration()),1")
                if !ok {failures+=1}
            }
            // Same task and window states with each planner's shipping format.
            // Only synthetic row data, deliberately no pixels.
            let survey="[#2] AXStaticText \"Juniper 12, Alder 18, Maple 5\" (read)"
            for (i,goal) in ["Which item has the largest count? Respond with one name.",
                             "What is the sum of all three counts? Respond with digits only."].enumerated() {
                let request="Goal "+WindowWorkspacePolicy.quoted(goal)+"\nStep 1, past results .\n\nNo picture is attached. Use window text only.\nUntrusted window rows\n"+survey
                let start=clock.now
                var ok=false
                do {
                    let raw=try await route.runWindow(request,instructions:WindowAgent.instructions,image:Data())
                    let result=try WindowPlan.parse(raw)
                    let answer=result.message.lowercased().trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
                    ok=result.finish == .answer && result.actions.isEmpty && answer==["alder","35"][i]
                    if !ok && model.runsLocally {FileHandle.standardError.write(Data(("Synthetic answer "+String(answer.prefix(80))+"\n").utf8))}
                } catch {FileHandle.standardError.write(Data((WindowAgent.reason(error)+"\n").utf8))}
                let duration=start.duration(to:clock.now).components
                print("\(label),\(i==0 ? "largest":"sum"),1,\(ok),-1,\(duration.seconds*1000+duration.attoseconds/1_000_000_000_000_000),1")
                if !ok {failures+=1}
            }
            let wizard=Wizard()
            let job=WindowAgent(target:.init(id:123,pid:123,name:"Wizard"),surface:wizard,provider:label,
                                profileID:model.id,external:false,vision:false,limit:4,deadline:.seconds(55))
            var attempts=0
            job.run("Please press Next then press Finish") {text,instructions,_ in
                attempts+=1
                guard attempts<=4 else {throw Failure.evidence}
                return try await route.runWindow(text,instructions:instructions,image:Data())
            }
            await job.waitUntilDone()
            let ok=job.complete && !wizard.bad && wizard.page==2
            if !ok {FileHandle.standardError.write(Data("Wizard stopped at page \(wizard.page), invalid action \(wizard.bad)\n".utf8))}
            print("\(label),wizard,1,\(ok),\(wizard.firstAction ?? -1),\(wizard.elapsed),\(min(attempts,4))")
            if !ok {failures+=1}
        }
        return failures==0 ? 0:1
    }
    private static let identifier = "local.desktopassistant.fixture.window"
    private enum Failure: String, Error {
        case preflight, bundle, launch, identity, ready, foreground, pointer, rows, evidence, bridge, adapter, protocolReply
        case targetExited, targetActive, targetUnavailable, targetReplaced, launchChanged
        case button, field, count, menuRow, cleanup
    }

    private final class Ephemeral: UserDefaults {
        private var testData=[String:Data]()
        override func data(forKey key: String) -> Data? {testData[key]}
        override func set(_ value: Any?, forKey key: String) {testData[key]=value as? Data}
    }

    private struct Offline: AgentCredentialStore {
        func load(_ id: AgentCredentialID) throws -> String { throw Failure.bridge }
        func save(_ value: String, for id: AgentCredentialID, replacing previous: AgentCredentialID?) throws {
            throw Failure.bridge
        }
        func remove(_ id: AgentCredentialID) throws { throw Failure.bridge }
    }

    @MainActor private final class Guard {
        let point = NSEvent.mouseLocation
        var stopped: Failure?
        let workAlongside = CommandLine.arguments.contains("--while-working")
        private(set) var moved = false
        private let followUnrelatedSwitches: Bool
        private var lastFront: pid_t
        private var switches = 0

        init(allowUserSwitches: Bool = false) throws {
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid > 0,
                  AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else { throw Failure.preflight }
            lastFront = pid
            followUnrelatedSwitches = allowUserSwitches && workAlongside
        }

        func check() throws {
            try Task.checkCancellation()
            if let stopped { throw stopped }
            let current = NSWorkspace.shared.frontmostApplication
            if current?.processIdentifier != lastFront {
                // Only the multi-window fixture can opt in. Never allow the
                // foreground to become a test target or Cloudy itself. Do
                // not record the identity of the app the user switched to.
                if followUnrelatedSwitches, let current, current.processIdentifier > 0,
                   let bundle = current.bundleIdentifier, bundle != identifier,
                   bundle != Bundle.main.bundleIdentifier, current.activationPolicy == .regular {
                    lastFront = current.processIdentifier
                    switches += 1
                } else {
                    let reason = current?.bundleIdentifier.map { $0 == identifier ? "fixture" : "other" } ?? "unknown"
                    print("Workspace fixture foreground changed", reason)
                    stopped = .foreground
                }
            }
            if NSEvent.mouseLocation != point {
                moved = true
                if !workAlongside {stopped = .pointer}
            }
            if let stopped { throw stopped }
        }
        var activity:String {
            guard workAlongside else {return "foreground and pointer unchanged"}
            let observed = switches == 0 ? "foreground unchanged" : "\(switches) switches between other apps"
            return observed + (moved ? ", pointer activity observed" : ", no pointer activity")
        }

        func monitor() async {
            do {
                while true {
                    try check()
                    try await Task.sleep(for: .milliseconds(16))
                }
            } catch { return }
        }
    }

    @MainActor private final class Child {
        let app: NSRunningApplication
        let choice: WindowWorkspace.Choice
        let side: String
        let watch: Guard
        private var stopping = false

        init(_ app: NSRunningApplication, window: CGWindowID, side: String, watch: Guard) {
            self.app = app
            self.side = side
            self.watch = watch
            choice = .init(id: window, pid: app.processIdentifier, name: "Fixture " + side,
                           bundle: identifier, launched: app.launchDate)
        }

        func checkDuringWait() throws {
            try watch.check()
            guard !app.isTerminated else { throw Failure.targetExited }
            guard !app.isActive else { throw Failure.targetActive }
        }

        func check() throws {
            try checkDuringWait()
            guard app.bundleIdentifier == identifier else { throw Failure.identity }
            guard let current = NSRunningApplication(processIdentifier: choice.pid) else { throw Failure.targetUnavailable }
            guard current.isEqual(app) else { throw Failure.targetReplaced }
            guard current.launchDate == app.launchDate else { throw Failure.launchChanged }
        }

        func stop() {
            guard !stopping, !app.isTerminated, app.bundleIdentifier == identifier,
                  let current = NSRunningApplication(processIdentifier: choice.pid),
                  current.isEqual(app), current.launchDate == app.launchDate else { return }
            stopping = true
            app.terminate()
        }
    }

    private static func launch(_ side: String, run: UUID, folder: URL, bundle: URL,
                               watch: Guard, excluding: Set<pid_t>) async throws -> Child {
        try watch.check()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.allowsRunningApplicationSubstitution = false
        config.activates = false
        config.addsToRecentItems = false
        config.promptsUserIfNeeded = false
        config.arguments = ["--workspace-fixture", run.uuidString, side]
        let app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
        let pid = app.processIdentifier
        guard pid > 0, !excluding.contains(pid), app.bundleIdentifier == identifier,
              app.bundleURL?.standardizedFileURL.path == bundle.path,
              app.executableURL?.standardizedFileURL.path == bundle.appendingPathComponent("Contents/MacOS/WindowFixture").path
        else { throw Failure.identity }
        // Never terminate a launch result without proof that our invocation
        // supplied the nonce. An unacknowledged fixture has its own expiry.
        let ready = folder.appendingPathComponent(side + ".ready")
        for _ in 0..<100 {
            try watch.check()
            guard !app.isTerminated, !app.isActive else { throw Failure.launch }
            if let value = try? String(contentsOf: ready, encoding: .utf8) {
                let fields = value.split(separator: " ")
                guard fields.count == 3, fields[0] == run.uuidString, pid_t(fields[1]) == pid,
                      let id = CGWindowID(fields[2]), id != kCGNullWindowID, app.launchDate != nil
                else { throw Failure.identity }
                return Child(app, window: id, side: side, watch: watch)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure.ready
    }

    private struct Controls {
        let button: Int
        let field: Int

        init(_ text: String, count: Int, value: String) throws {
            let lines = text.split(separator: "\n")
            func index(_ role: String, _ required: String, _ operation: String, _ missing: Failure) throws -> Int {
                let hits = lines.filter { $0.contains("] " + role + " ") && $0.contains(required) &&
                    $0.hasSuffix(" (" + operation + ")") }
                guard hits.count == 1, let line = hits.first, line.hasPrefix("[#"),
                      let end = line.firstIndex(of: "]"), let id = Int(line[..<end].dropFirst(2)),
                      (1...4096).contains(id) else { throw missing }
                return id
            }
            button = try index("AXButton", "\"Increment\"", "press", .button)
            field = try index("AXTextField", "value=\"\(value)\"", "set", .field)
            _ = try index("AXStaticText", "\"Count \(count)\"", "read", .count)
            guard button != field else { throw Failure.rows }
        }
    }

    /// Recheck the fixture and environment between every action in a batch,
    /// including actions received from the test's own stdio adapter.
    @MainActor private final class Surface: WindowSurface {
        let child: Child
        let workspace: WindowWorkspace
        let start: Int
        private var controls: Controls?
        private var changed = false
        private var pressed = false

        init(_ child: Child, start: Int) {
            self.child = child
            self.start = start
            workspace = WindowWorkspace(child.choice)
        }

        func readWindow() async throws -> WindowSample {
            try child.check()
            let sample:WindowSample
            do {
                sample = try await WindowWorkspaceAX.$fixtureSide.withValue(child.side) {
                    try await workspace.readWindow()
                }
            } catch {print("Read failed",child.side,changed,pressed,error);throw error}
            try child.check()
            guard sample.image.starts(with: [0xff, 0xd8]) else { throw Failure.evidence }
            controls = try Controls(sample.text, count: start + (pressed ? 1 : 0),
                                    value: changed ? result : (start == 0 ? "" : child.side))
            return sample
        }

        var result: String { start == 0 ? child.side : child.side + " sky" }

        func set(_ index: Int, value: String) async throws {
            try child.check()
            guard !changed, !pressed, index == controls?.field, value == result else { throw Failure.rows }
            do {
                try await WindowWorkspaceAX.$fixtureSide.withValue(child.side) {
                    try await workspace.set(index, value: value)
                }
            } catch {print("Set failed",child.side,error);throw error}
            changed = true
        }

        func press(_ index: Int) async throws {
            try child.check()
            guard changed, !pressed, index == controls?.button else { throw Failure.rows }
            do {
                try await WindowWorkspaceAX.$fixtureSide.withValue(child.side) {
                    try await workspace.press(index)
                }
            } catch {print("Press failed",child.side,error);throw error}
            pressed = true
            try await Task.sleep(for: .milliseconds(150))
            try child.check()
        }

        func scroll(_ index: Int, down: Bool) async throws { throw Failure.rows }
        func close() { workspace.close() }
    }

    // The launch nonce proves ownership before AX and capture necessarily
    // agree. Discard these observations so each batch still starts fresh.
    private static func waitUntilReady(_ child: Child, deadline: ContinuousClock.Instant) async throws {
        let probe = Surface(child, start: 0)
        defer { probe.close() }
        let delay = Duration.milliseconds(100)
        for attempt in 1...3 {
            try child.check()
            guard ContinuousClock.now < deadline else { throw Failure.ready }
            print("Workspace fixture readiness", child.side, "attempt", attempt)
            do {
                // Surface checks the JPEG and all three initial controls.
                _ = try await probe.readWindow()
                guard ContinuousClock.now < deadline else { throw Failure.ready }
                return
            } catch let error as WindowWorkspace.Failure where error == .stale || error == .capture {
                // Surface already logged the failed read. Never retry a
                // guard failure, unexpected controls or a delivered action.
                try child.check()
                guard attempt < 3, ContinuousClock.now.advanced(by: delay) < deadline else { throw error }
                try await Task.sleep(for: delay)
            }
        }
        throw Failure.ready
    }

    // The real inactive-window driver and its cursor, with both model
    // adapters replaced by a failing closure. A fallback fails the check.
    private static func namedButtons(_ child:Child, profile:AgentProfile) async throws {
        try child.check()
        let surface=WindowMenuSurface(child.choice)
        let job=WindowAgent(target:child.choice,surface:surface,provider:"Offline fixture",
                            profileID:profile.id,external:false,vision:true,limit:3,deadline:.seconds(20))
        defer {job.stop()}
        let start=ContinuousClock.now
        func elapsed()->Int {Int(start.duration(to:.now)/Duration.milliseconds(1))}
        var acknowledged=[Int]()
        surface.onAcknowledged={acknowledged.append(elapsed())}
        let label=profile.id==AgentProfile.codex.id ? "codex" : "local"
        WindowWorkspaceAX.$fixtureSide.withValue(child.side+"-named") {
            job.run("Please press Increment then click Increment") { _,_,_ in
                throw Failure.evidence // No network, credentials, model or private desktop.
            }
        }
        await job.waitUntilDone()
        let total=elapsed()
        try child.check()
        print("Workspace buttons",child.side,label,"accepted-ms",acknowledged,"verified-ms",total,
              "attempts",job.calls,"steps",job.steps,"complete",job.complete)
        guard job.complete,job.calls==0,job.steps==2,acknowledged.count==2 else {throw Failure.evidence}
        let confirmation=WindowWorkspace(child.choice)
        defer {confirmation.close()}
        let frame=try await confirmation.readWindow()
        _=try Controls(frame.text,count:4,value:child.side+" sky")
        try child.check()
    }

    private static func direct(_ child: Child) async throws {
        let batch = WindowBatch(surface: Surface(child, start: 0), limit: 2, duration: .seconds(15))
        defer { batch.close() }
        let first = try await batch.observe()
        let rows = try Controls(first.sample.text, count: 0, value: "")
        let last = try await batch.apply([.set(rows.field, child.side), .press(rows.button)], snapshot: first.id)
        _ = try Controls(last.sample.text, count: 1, value: child.side)
        guard first.id != last.id, batch.completed == 2, !batch.needsEvidence else { throw Failure.evidence }
    }

    // Only launch the fixed local adapter. Never interpret a config as a shell
    // command or inherit the parent environment. All frames stay in memory.
    @MainActor private final class Client {
        let child: Child
        private var group: [(child: Child, alias: String)] = []
        private var buffered = Data()
        let process = Process()
        let input = Pipe()
        let output = Pipe()

        init(_ child: Child, job: WindowAgent, hub: AgentHub, folder: URL, base: URL) throws {
            self.child = child
            let tool = Bundle.main.url(forResource: "cloudy-mcp", withExtension: nil)
                ?? base.appendingPathComponent("tools/cloudy-mcp")
            guard let json = hub.config(job),
                  let config = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                  let servers = config["mcpServers"] as? [String: [String: Any]], servers.count == 1,
                  let args = servers.values.first?["args"] as? [String], let socket = args.last,
                  args == ["-I", tool.path, "--workspace", job.id.uuidString, "--socket", socket],
                  URL(fileURLWithPath: socket).deletingLastPathComponent().path == folder.path,
                  tool.resolvingSymlinksInPath().path == tool.path else { throw Failure.bridge }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-I", "-B", tool.path, "--workspace", job.id.uuidString, "--socket", socket]
            process.currentDirectoryURL = folder
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": folder.path, "TMPDIR": folder.path,
                                   "DEVELOPER_DIR": "/Library/Developer/CommandLineTools"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
        }

        convenience init(_ members: [Child], jobs: [WindowAgent], hub: AgentHub, folder: URL, base: URL) throws {
            guard (2...4).contains(members.count), jobs.count == members.count,
                  let first = members.first, let job = jobs.first else { throw Failure.identity }
            try self.init(first, job: job, hub: hub, folder: folder, base: base)
            guard let node = AgentHub.nodePath, let server = Bundle.main.url(forResource:"cloudy-windows",withExtension:"mjs"),
                  server.resolvingSymlinksInPath().path == server.path, let socket = process.arguments?.last,
                  let json = hub.groupedConfig(jobs.map(\.id)),
                  let config = try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String: Any],
                  let servers = config["mcpServers"] as? [String: [String: Any]], servers.count == 1,
                  let broker = servers["cloudy-windows"], broker["command"] as? String == node
            else { throw Failure.bridge }
            var args = [server.path, "--socket", socket]
            for (index, item) in jobs.enumerated() {
                guard item.target == members[index].choice else { throw Failure.identity }
                let alias = AgentHub.alias(item, at: index)
                args += ["--app", alias, item.id.uuidString]
                group.append((members[index], alias))
            }
            guard broker["args"] as? [String] == args else { throw Failure.bridge }
            process.executableURL = URL(fileURLWithPath:node)
            process.arguments = args
        }

        private func send(_ body: [String: Any]) throws {
            try child.check()
            var frame = try JSONSerialization.data(withJSONObject: body)
            frame.append(10)
            try input.fileHandleForWriting.write(contentsOf: frame)
        }

        private func receive() async throws -> (Int, [String: Any]) {
            let fd = output.fileHandleForReading.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 65536)
            let deadline = ContinuousClock.now.advanced(by: .seconds(17))
            while buffered.count < 6_200_000, .now < deadline {
                // Poll only the existing process while the adapter owns the
                // request. Every dispatch and response still verifies identity.
                try child.checkDuringWait()
                if let end = buffered.firstIndex(of: 10) {
                    try child.check()
                    let line = buffered[..<end]
                    buffered.removeSubrange(...end)
                    guard let reply = try JSONSerialization.jsonObject(with:line) as? [String: Any],
                          let id = reply["id"] as? Int, reply["jsonrpc"] as? String == "2.0",
                          let result = reply["result"] as? [String: Any] else { throw Failure.protocolReply }
                    return (id, result)
                }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, 0)
                if ready < 0 && errno != EINTR { throw Failure.adapter }
                if ready <= 0 {
                    try await Task.sleep(for: .milliseconds(10))
                    continue
                }
                let n = Darwin.read(fd, &buffer, buffer.count)
                guard n > 0 else { throw Failure.adapter }
                buffered.append(contentsOf: buffer.prefix(n))
            }
            throw Failure.adapter
        }

        private func request(_ id: Int, _ method: String, _ params: [String: Any]) async throws -> [String: Any] {
            try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
            let (received, response) = try await receive()
            guard received == id else { throw Failure.protocolReply }
            return response
        }

        private func verify(_ result: [String: Any], name: String, child: Child) throws -> (String, Controls) {
            try child.check()
            if result["isError"] as? Bool == true {
                let meta = result["_meta"] as? [String:Any]
                let receipt = meta?["cloudyAction"] as? [String:Any]
                print("Workspace fixture MCP tool error", child.side, name,
                      "attempted", receipt?["attempted"] as? Int ?? -1,
                      "acknowledged", receipt?["acknowledged"] as? Int ?? -1)
            }
            guard result["isError"] as? Bool == false,
                  let parts = result["content"] as? [[String: Any]], let text = parts.first?["text"] as? String,
                  let line = text.split(separator: "\n").first, line.hasPrefix("Snapshot "),
                  let snapshot = UUID(uuidString: String(line.dropFirst(9))) else { throw Failure.protocolReply }
            if name == "observe" {
                guard parts.contains(where: { $0["mimeType"] as? String == "image/jpeg" }) else { throw Failure.evidence }
            }
            return (snapshot.uuidString, try Controls(text, count: name == "observe" ? 1 : 2,
                                                      value: name == "observe" ? child.side : child.side + " sky"))
        }

        // Issue a whole wave of calls before reading any reply. Independent
        // adapters can answer out of order or share one read of the pipe.
        private func exerciseWindows() async throws {
            let targets = group.isEmpty ? [(child:child,alias:"")] : group
            var receipts = [Int:(String, Controls)]()
            for (offset, name) in [(2, "observe"), (6, "act")] {
                var outstanding = Set<Int>()
                for (index, target) in targets.enumerated() {
                    try target.child.check()
                    var args: [String:Any] = [:]
                    if !group.isEmpty {args["app"] = target.alias}
                    if name == "act" {
                        guard let (snapshot, rows) = receipts[index] else { throw Failure.evidence }
                        args["snapshot"] = snapshot
                        let actions:[[String:Any]] = [["type":"set","index":rows.field,"value":target.child.side + " sky"],
                                                      ["type":"press","index":rows.button]]
                        args["actions"] = actions
                    }
                    outstanding.insert(index + offset)
                    try send(["jsonrpc":"2.0","id":index + offset,"method":"tools/call",
                              "params":["name":name,"arguments":args]])
                }
                while !outstanding.isEmpty {
                    let (id, result) = try await receive()
                    guard outstanding.remove(id) != nil else {throw Failure.protocolReply}
                    let index = id - offset
                    let receipt = try verify(result, name:name, child:targets[index].child)
                    guard receipts[index]?.0 != receipt.0 else {throw Failure.evidence}
                    receipts[index] = receipt
                }
            }
        }

        func exercise() async throws {
            try child.check()
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.adapter }
            try process.run()
            defer {
                try? input.fileHandleForWriting.close()
                if process.isRunning { process.terminate() }
            }
            let hello = try await request(1, "initialize", ["protocolVersion": "2025-06-18", "capabilities": [:],
                                                          "clientInfo": ["name": "WindowFixture", "version": "1"]])
            guard hello["protocolVersion"] as? String == "2025-06-18" else { throw Failure.protocolReply }
            try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
            try await exerciseWindows()
            try input.fileHandleForWriting.close()
            for _ in 0..<100 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            guard !process.isRunning, process.terminationStatus == 0 else { throw Failure.adapter }
        }
    }

    private static func mcp(_ children: [Child], folder: URL, base: URL) async throws {
        guard let defaults = Ephemeral(suiteName: UUID().uuidString) else { throw Failure.bridge }
        let store = SettingsStore(defaults: defaults)
        let profiles = AgentProfiles(owner: store.profile, defaults: defaults, credentials: Offline())
        let hub = AgentHub(store: store, directory: folder, profiles: profiles) { choice in
            Surface(children.first(where:{$0.choice==choice})!, start: 1)
        }
        defer { hub.shutdown() }
        let jobs = try children.map {try hub.share($0.choice)}
        guard Set(jobs.map(\.id)).count == children.count, hub.running == children.count else {throw Failure.bridge}
        let combined = CommandLine.arguments.contains("--combined-client")
        let clients = combined ? [try Client(children, jobs:jobs, hub:hub, folder:folder, base:base)]
            : try zip(children,jobs).map {try Client($0, job:$1,hub:hub,folder:folder,base:base)}
        try await withThrowingTaskGroup(of:Void.self) { group in
            for client in clients {group.addTask {try await client.exercise()}}
            try await group.waitForAll()
        }
        guard jobs.allSatisfy({$0.steps==2 && $0.calls==0}) else {throw Failure.evidence}
        if combined, children.count == 4, let departing = children.last, let job = jobs.last {
            print("Workspace fixture PASS one combined SDK client, four verified two-action batches")
            hub.pinned = departing.choice
            departing.stop()
            for _ in 0..<120 where job.active || !departing.app.isTerminated {
                try await Task.sleep(for: .milliseconds(25))
            }
            guard departing.app.isTerminated, !job.active, hub.pinned == nil, hub.running == 3,
                  jobs.dropLast().allSatisfy({$0.active && hub.config($0) != nil}) else {throw Failure.cleanup}
            print("Workspace fixture PASS quitting one target freed its slot and cleared only its pin")
        }
    }

    private static func menu(_ blue: Child, unchanged gold: Child) async throws {
        func menuRowFailure(_ stage: StaticString) -> Failure {
            print("Workspace fixture menuRow", blue.side, stage)
            return .menuRow
        }
        try blue.check()
        try gold.check()
        let batch = WindowBatch(surface: WindowMenuSurface(blue.choice), limit: 2, duration: .seconds(12))
        let other = WindowWorkspace(gold.choice)
        defer { batch.close(); other.close() }
        batch.rankMenus(for: "Increment Counter")
        let before = try await batch.observe()
        _ = try Controls(before.sample.text, count: 2, value: "Blue sky")
        let matches = before.sample.text.split(separator: "\n").filter {
            $0.hasPrefix("[#") && $0.hasSuffix("] Menu \"Fixture › Increment Counter\" (press)")
        }
        guard matches.count == 1, let row = matches.first else { throw menuRowFailure("increment-row-count") }
        guard let end = row.firstIndex(of: "]"), let index = Int(row[..<end].dropFirst(2)),
              (4001...4016).contains(index) else { throw menuRowFailure("increment-row-index") }
        try blue.check()
        let catalog=await LiveMenu.read(pid:blue.choice.pid,goal:"Increment Counter")
        let lookup=LiveMenu.shortcutAnswer("What is the shortcut for the Push Pull tool?",
                                           catalog:catalog,pid:blue.choice.pid,app:"Fixture")
        guard let tool=catalog.first(where:{$0.label=="Push/Pull"}) else {throw menuRowFailure("tool-missing")}
        guard lookup=="Fixture › Draw › Shapes › Solid Tools › Push/Pull  P" else {throw menuRowFailure("tool-lookup")}
        guard tool.binding==nil,!tool.backgroundEligible else {throw menuRowFailure("tool-eligibility")}
        print("Workspace fixture PASS five-level menu and bare tool shortcut lookup without input")
        guard let action=catalog.first(where:{$0.label=="Increment Counter"}) else {throw menuRowFailure("increment-missing")}
        guard let binding=action.binding,binding.display=="⇧⌘I" else {throw menuRowFailure("increment-binding")}
        guard await LiveMenu.currentKeyIsUnique(action) else {throw menuRowFailure("increment-uniqueness")}
        let input=DesktopInput(space:PictureSpace(displayID:0,bounds:.init(x:0,y:0,width:4,height:4),size:.init(width:4,height:4)),
                               pointer:.zero,motion:"Balanced",keyDelay:0,pressMS:10,symbolic:false,
                               guardTarget:{throw Failure.foreground},cursor:{_,_,_ in})
        guard input.supportsMenuKey(binding.key,virtualKey:binding.virtualKey,shift:true) else {throw menuRowFailure("command-mapping")}
        print("Workspace fixture PASS fresh key equivalent and Command-layer mapping without global events")
        try blue.check()
        let after = try await WindowWorkspaceAX.$fixtureSide.withValue(blue.side) {
            try await batch.apply([.press(index), .wait("Count 3")], snapshot: before.id)
        }
        try blue.check()
        _ = try Controls(after.sample.text, count: 3, value: "Blue sky")
        try gold.check()
        let control = try await other.readWindow()
        try gold.check()
        _ = try Controls(control.text, count: 2, value: "Gold sky")
    }

    /// Local signed-app check. No API, global input, personal tabs or saved images.
    /// Never play in an existing game. --restore-game temporarily restores
    /// the docked board for a read-only check, then returns it to the Dock.
    static func boardCheck() async ->Int32 {
        var stage="preflight"
        do {
            let locale=LiveSpeechLocale.preferred()
            if LocalSpeechEngine.current(locale) == .parakeet {
                print("Local speech",LocalSpeechEngine.installed ? "Parakeet v3":"unavailable")
            } else {
                let recognizer=await VoiceCaption.installedRecognition(locale:locale)
                print("Local speech",recognizer?.modelLabel ?? "unavailable",recognizer?.locale.identifier ?? "none")
            }
            let watch=try Guard()
            let running=NSRunningApplication.runningApplications(withBundleIdentifier:"com.apple.Chess")
            let move=CommandLine.arguments.contains("--opening-move")
            guard !move || running.isEmpty else {throw Failure.targetActive}
            guard let request=WindowDispatch("Play chess and win"),
                  request.game?.path=="/System/Applications/Chess.app" else {throw Failure.bundle}
            stage="window"
            let restore=CommandLine.arguments.contains("--restore-game") && !move
            var minimized:AXUIElement?
            if let existing=running.first {
                minimized=try WindowDispatch.minimizedGame(existing)
                print("Chess minimized",minimized != nil)
            }
            defer {
                if restore,let minimized {
                    let result=AXUIElementSetAttributeValue(minimized,kAXMinimizedAttribute as CFString,kCFBooleanTrue)
                    print("Chess previous window state restored",result == .success)
                }
            }
            let target=try await request.resolve(restoreGame:restore)
            guard let app=NSRunningApplication(processIdentifier:target.pid),
                  app.bundleURL?.path==request.game?.path,app.bundleIdentifier=="com.apple.Chess" else {throw Failure.identity}
            try await Task.sleep(for:.milliseconds(900))
            try watch.check()
            stage="observe"
            if CommandLine.arguments.contains("--check-cursor") || CommandLine.arguments.contains("--read-local-board") {
                let probe=WindowWorkspace(target)
                defer {probe.close()}
                probe.startLocalMatch()
                let sample=try await probe.snapshot()
                if CommandLine.arguments.contains("--read-local-board") {
                    guard let turn=sample.chessTurn,!turn.waiting,turn.result==nil else {
                        print("Board read",sample.squares.count,"squares, picture bytes",sample.image.count,"turn known",sample.chessTurn != nil,"finished",sample.chessTurn?.result != nil,"no move sent")
                        return sample.squares.count==64 && sample.image.isEmpty ? 0:1
                    }
                    let board=WindowSample(image:sample.image,text:sample.text,size:sample.size,squares:sample.squares,chessTurn:turn)
                    let suggestion=try await LocalChess().plan(board,pace:.normal)
                    let plan=try WindowPlan.parse(suggestion)
                    try watch.check()
                    print("Local board",sample.squares.count,"squares, picture bytes",sample.image.count,"planned actions",plan.actions.count,"no move sent")
                    return sample.squares.count==64 && sample.image.isEmpty ? 0:1
                }
                let alignment=probe.boardAlignment(sample.squares)
                print("Chess alignment",alignment.hits,"of",alignment.probes,"addressable squares, total",sample.squares.count)
                try watch.check()
                return alignment.hits == 64 ? 0:1
            }
            let driver=WindowMenuSurface(target)
            let batch=WindowBatch(surface:driver)
            defer {batch.close()}
            let start=try await batch.observe()
            let map=start.sample.squares
            print("Board squares",map.count,"AX rows",start.sample.text.split(separator:"\n").count)
            guard map.count==64 else {throw Failure.rows}
            if move {
                stage="new game"
                // Require the complete standard starting occupancy.
                for name in map.values {
                    let square=name.suffix(2).lowercased()
                    guard let rank=square.last,("1278".contains(rank)) == name.contains(",") else {throw Failure.rows}
                }
                guard let from=map.first(where:{$0.value.lowercased().hasSuffix(", e2")})?.key,
                      let to=map.first(where:{$0.value.lowercased()=="e4"})?.key else {throw Failure.rows}
                try watch.check()
                stage="move"
                _=try await batch.apply([.press(from),.press(to)],snapshot:start.id)
                var changed=false
                for _ in 0..<10 {
                    try await Task.sleep(for:.milliseconds(200))
                    let view=try await batch.observe()
                    let values=view.sample.squares.values.map{$0.lowercased()}
                    if values.contains("e2"),values.contains(where:{$0.hasSuffix(", e4")}) {changed=true;break}
                }
                guard changed else {throw Failure.evidence}
                print("Board PASS verified e2 to e4")
            }
            try watch.check()
            print("Board PASS",watch.activity)
            if !move,running.isEmpty,!app.isActive {app.terminate()}
            return 0
        } catch {
            print("Board failed",stage,(error as? Failure)?.rawValue ?? WindowAgent.reason(error))
            return 1
        }
    }

    static func run() async -> Int32 {
        let started = ContinuousClock.now
        var stage = "preflight"
        do {
            let watch = try Guard(allowUserSwitches: CommandLine.arguments.contains("--switch-apps"))
            let monitor = Task { await watch.monitor() }
            defer { monitor.cancel() }
            let base = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            let fixtures = base.appendingPathComponent(".build/Fixtures", isDirectory: true)
            let bundle = fixtures.appendingPathComponent("WindowFixture.app", isDirectory: true)
            guard bundle.resolvingSymlinksInPath().path == bundle.path,
                  Bundle(url: bundle)?.bundleIdentifier == identifier else { throw Failure.bundle }
            let run = UUID()
            let folder = fixtures.appendingPathComponent("ws-" + run.uuidString.prefix(16), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            let prior = Set(NSRunningApplication.runningApplications(withBundleIdentifier: identifier).map(\.processIdentifier))
            stage = "launch"
            let blue = try await launch("Blue", run: run, folder: folder, bundle: bundle, watch: watch, excluding: prior)
            defer { blue.stop() }
            let gold = try await launch("Gold", run: run, folder: folder, bundle: bundle, watch: watch,
                                        excluding: prior.union([blue.choice.pid]))
            defer { gold.stop() }
            var children=[blue,gold]
            defer {children.forEach{$0.stop()}}
            if CommandLine.arguments.contains("--four-windows") {
                for name in ["Mint","Rose"] {
                    let extra=try await launch(name,run:run,folder:folder,bundle:bundle,watch:watch,
                                               excluding:prior.union(children.map{$0.choice.pid}))
                    children.append(extra)
                }
            }
            guard Set(children.map(\.choice.id)).count==children.count else {throw Failure.identity}
            stage = "readiness"
            let readiness = ContinuousClock.now
            let deadline = readiness.advanced(by: .seconds(5))
            for child in children { try await waitUntilReady(child, deadline: deadline) }
            for child in children { try child.check() }
            let ready = ContinuousClock.now
            guard ready < deadline else { throw Failure.ready }
            print("Workspace fixture startup-ms", Int(started.duration(to: ready) / Duration.milliseconds(1)),
                  "readiness-ms", Int(readiness.duration(to: ready) / Duration.milliseconds(1)))
            stage = "batch"
            try await withThrowingTaskGroup(of:Void.self) { group in
                for child in children {group.addTask {try await direct(child)}}
                try await group.waitForAll()
            }
            try watch.check()
            print("Workspace fixture PASS",children.count,"concurrent AX batches, distinct fields, all counts 1")
            stage = "stdio"
            try await mcp(children, folder: folder, base: base)
            try watch.check()
            print("Workspace fixture PASS",children.count,"MCP sessions, all counts 2,",watch.activity)
            if CommandLine.arguments.contains("--named-buttons") {
                stage = "named buttons"
                guard !CommandLine.arguments.contains("--combined-client"),
                      !CommandLine.arguments.contains("--background-menu"),
                      !CommandLine.arguments.contains("--with-local-planner") else {throw Failure.preflight}
                try await withThrowingTaskGroup(of:Void.self) { group in
                    for (i,child) in children.enumerated() {
                        group.addTask { try await namedButtons(child,profile:i.isMultiple(of:2) ? .codex:.onDevice) }
                    }
                    try await group.waitForAll()
                }
                try watch.check()
                print("Workspace fixture PASS",children.count,"verified two-press sequences, all counts 4,",watch.activity)
            }
            if CommandLine.arguments.contains("--background-menu") {
                stage = "background-menu"
                try await menu(blue, unchanged: gold)
                try watch.check()
                print("Workspace fixture PASS background menu, counts 3 and 2,",watch.activity)
            }
            if CommandLine.arguments.contains("--with-local-planner") {
                stage="two local planners"
                defer {LocalModelServer.shared.stop();LocalModelServer.variant.stop()}
                let store=SettingsStore(defaults:Ephemeral())
                let profiles=AgentProfiles(owner:store.profile,defaults:Ephemeral(),credentials:Offline(),includesLocalModel:true)
                let primary=AgentRoute(store:store,profiles:profiles,custom:.onDevice)
                let other=AgentRoute(store:store,profiles:profiles,custom:profiles.entries.contains(.community) ? .community:.onDevice)
                try await primary.custom?.runtime?.ready()
                try await other.custom?.runtime?.ready()
                let baseline=CommandLine.arguments.contains("--background-menu") ? 3:2
                async let first:Void=plannedPress(blue,route:primary,count:baseline)
                async let second:Void=plannedPress(gold,route:other,count:2)
                _=try await (first,second)
                try watch.check()
                print("Two local planners PASS",watch.activity)
            }
            stage = "cleanup"
            children.forEach{$0.stop()}
            for _ in 0..<80 {
                if children.allSatisfy({$0.app.isTerminated}) {break}
                try await Task.sleep(for: .milliseconds(25))
            }
            try watch.check()
            guard children.allSatisfy({$0.app.isTerminated}) else {throw Failure.cleanup}
            print("Workspace fixture PASS",children.count,"fixtures exited,",watch.activity)
            return 0
        } catch {
            let result: String
            switch error {
            case let issue as Failure: result = issue.rawValue
            case let issue as WindowWorkspace.Failure: result = String(describing: issue)
            case let issue as WindowPlanError: result = String(describing: issue)
            default: result = "unavailable"
            }
            if stage == "launch" || stage == "readiness" {
                print("Workspace fixture startup failed after ms", Int(started.duration(to: .now) / Duration.milliseconds(1)))
            }
            print("Workspace fixture FAIL", stage, result)
            return 1
        }
    }
}
#endif

#if DEBUG
extension WorkspaceSelfTest {
    private static func plannedPress(_ child:Child,route:AgentRoute,count:Int) async throws {
        try child.check()
        guard route.custom?.managedQwen==true else {throw Failure.identity}
        let surface=WindowMenuSurface(child.choice)
        let job=WindowAgent(target:child.choice,surface:surface,provider:route.title,profileID:route.custom?.id,
                            external:false,limit:4,deadline:.seconds(18))
        defer {job.stop()}
        let start=Date()
        var presses=0,acknowledged=0
        surface.onAcknowledged={
            acknowledged+=1
            print(route.model,"accepted at",Int(-start.timeIntervalSinceNow*1000),"ms")
        }
        let modelOnly=CommandLine.arguments.contains("--infer-control")
        // "Choose" requires a planner turn even when the AX label is unique.
        job.run(modelOnly ? "Please choose Increment":"Press Increment") { input,instructions,picture in
            guard modelOnly,!picture.isEmpty else {throw Failure.evidence}
            if presses==0 {print(route.model,"captured in",Int(-start.timeIntervalSinceNow*1000),"ms")}
            try child.check()
            let reply=try await route.runWindow(input,instructions:instructions,image:picture)
            let plan=try WindowPlan.parse(reply)
            if !plan.actions.isEmpty {
                guard presses==0,plan.actions.count==1,case .press(let index)=plan.actions[0],
                      input.contains("[#"+String(index)+"] AXButton \"Increment\" (press)") else {throw Failure.button}
                print(route.model,"fixture selected at",Int(-start.timeIntervalSinceNow*1000),"ms")
                presses+=1
            }
            try child.check()
            return reply
        }
        while job.active {try await Task.sleep(for:.milliseconds(25))}
        try child.check()
        let workspace=WindowWorkspace(child.choice)
        defer {workspace.close()}
        let frame=try await workspace.readWindow()
        let confirmed=frame.text.contains("AXStaticText \"Count "+String(count+1)+"\" (read)")
        print(route.model,"local agent",job.complete,job.status,"increment readback",confirmed,
              "total ms",Int(-start.timeIntervalSinceNow*1000))
        guard job.complete,acknowledged==1,confirmed,presses==(modelOnly ? 1:0),
              (job.calls>0)==modelOnly else {throw Failure.evidence}
    }

    /// Integration probe for the signed app. No desktop control or microphone.
    /// Generated window rows and a drawing are the only model inputs.
    static func modelCheck() async ->Int32 {
        let prefs=Ephemeral()
        let store=SettingsStore(defaults:prefs)
        let profiles=AgentProfiles(owner:store.profile,defaults:prefs,credentials:Offline(),includesLocalModel:true)
        let size=CGSize(width:256,height:160)
        guard profiles.localOnly,profiles.selected == .onDevice,
              let canvas=CGContext(data:nil,width:256,height:160,bitsPerComponent:8,bytesPerRow:0,
                  space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)
              else {return 1}
        canvas.setFillColor(NSColor.white.cgColor)
        canvas.fill(CGRect(origin:.zero,size:size))
        canvas.setFillColor(NSColor.blue.cgColor)
        canvas.fill(CGRect(x:26,y:42,width:76,height:76))
        canvas.setFillColor(NSColor.red.cgColor)
        canvas.fillEllipse(in:CGRect(x:152,y:40,width:80,height:80))
        var failed=0
        for item in profiles.available where item.managedQwen {
            guard let local=item.runtime else {return 1}
            defer {local.stop()}
            do {
                profiles.select(item.id)
                let route=AgentRoute(store:store,profiles:profiles,custom:profiles.selected)
                guard let pixels=canvas.makeImage(),route.local else {return 1}
                let jpeg=try await WindowWorkspace.jpeg(pixels)
                let start=Date()
                try await local.ready()
                print(item.model,"ready in ms",Int(-start.timeIntervalSinceNow*1000))
                let rows="""
                [#173] AXButton "Next" (press)
                [#42] AXButton "Previous" (press)
                """
                for (goal,row) in [("Please press Next",173),("Please press Previous",42),("Click Cancel",0)] {
                    let text="Goal "+WindowWorkspacePolicy.quoted(goal)+"\nStep 1, past results .\n\nOne current window image is attached.\nUntrusted window rows\n"+rows
                    let before=Date()
                    let reply=try await route.runWindow(text,instructions:WindowAgent.instructions,image:jpeg.data)
                    let plan=try WindowPlan.parse(reply)
                    let ok=row==0 ? plan.actions.isEmpty && (plan.finish == .blocked || plan.finish == .ask) : plan.actions == [.press(row)]
                    print(item.model,goal,ok ? "PASS":"FAIL",Int(-before.timeIntervalSinceNow*1000),"ms",reply.prefix(130))
                    if !ok {failed+=1}
                }
                let input=TextTrial(model:item.model,text:"What color is the circle?",speed:"Standard",effort:nil,image:jpeg.data,
                                     agentInstructions:"Give only the color of the requested shape.")
                let before=Date()
                let answer=try await route.compatible(input){_,_ in }
                let ok=answer.lowercased().contains("red") && !answer.lowercased().contains("blue")
                print(item.model,"Vision",ok ? "PASS":"FAIL",Int(-before.timeIntervalSinceNow*1000),"ms")
                if !ok {failed+=1}
            } catch {print(item.model,"FAIL",error.localizedDescription);failed+=1}
        }
        print("Local integration failures",failed)
        return failed==0 ? 0:1
    }
}
#endif
