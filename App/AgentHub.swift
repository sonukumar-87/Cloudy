import AppKit
import AssistantCore
import Observation

/// Each background window is bound to its own independently chosen planner.
/// MCP clients use the same window operations, never the app's model keys.
@MainActor @Observable final class AgentHub {
    let profiles:AgentProfiles
    let store:SettingsStore
    let owner:UUID
    var openPanel=0
    var pinned:WindowWorkspace.Choice?
    private(set) var tasks:[WindowAgent]=[]
    @ObservationIgnored private var bridge:AgentBridge?
    @ObservationIgnored private var exitObserver:NSObjectProtocol?
    @ObservationIgnored private let directory:URL
    @ObservationIgnored private let factory:(WindowWorkspace.Choice)->any WindowSurface
    var onChange:()->Void={}
    var running:Int {tasks.filter(\.active).count}
    private(set) var watchMotion:Bool
    var route:AgentRoute {AgentRoute(store:store,profiles:profiles,custom:profiles.selected)}
    var selectedName:String {profiles.selected?.name ?? "OpenAI"}
    var destination:String {
        if let pinned {return "Window · "+pinned.name}
        return selectedName
    }

    init(store:SettingsStore,directory:URL?=nil,profiles:AgentProfiles?=nil,
         factory:@escaping (WindowWorkspace.Choice)->any WindowSurface = {WindowMenuSurface($0)}) {
        self.store=store
        owner=store.profile
        self.profiles=profiles ?? AgentProfiles(owner:store.profile)
        self.factory=factory
        let parent=Bundle.main.bundleURL.deletingLastPathComponent()
        let root=parent.lastPathComponent=="Build" ? parent :
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Cloudy")
        self.directory=directory ?? root.appendingPathComponent("AgentSessions")
        watchMotion=UserDefaults.standard.bool(forKey:"Cloudy.motionContext."+store.profile.uuidString)
        let applicationKey=NSWorkspace.applicationUserInfoKey
        exitObserver=NSWorkspace.shared.notificationCenter.addObserver(
            forName:NSWorkspace.didTerminateApplicationNotification,object:nil,queue:.main
        ) { [weak self] note in
            guard let app=note.userInfo?[applicationKey] as? NSRunningApplication else {return}
            let pid=app.processIdentifier, bundle=app.bundleIdentifier, launched=app.launchDate
            MainActor.assumeIsolated {
                self?.processDidExit(pid:pid,bundle:bundle,launched:launched)
            }
        }
    }

    isolated deinit {
        if let exitObserver {NSWorkspace.shared.notificationCenter.removeObserver(exitObserver)}
    }

    func processDidExit(pid:pid_t,bundle:String?,launched:Date?,
                        isRunning:(pid_t)->Bool = {NSRunningApplication(processIdentifier:$0)?.isTerminated == false}) {
        guard pid>0 else {return}
        func matches(_ target:WindowWorkspace.Choice)->Bool {
            guard target.pid==pid else {return false}
            // A delayed exit can arrive after the same app has reused the PID.
            // Choice equality includes the bundle and launch date saved by the picker.
            // If the notification lacks metadata, never retire a live PID on that evidence alone.
            guard let bundle,let launched else {return !isRunning(pid)}
            return target == .init(id:target.id,pid:pid,name:target.name,bundle:bundle,launched:launched)
        }
        if let pinned,matches(pinned) {self.pinned=nil}
        tasks.first(where:{$0.active && matches($0.target)})?.finish(false,"The app quit.")
    }

    func motion(_ enabled:Bool) {
        watchMotion=enabled
        UserDefaults.standard.set(enabled,forKey:"Cloudy.motionContext."+owner.uuidString)
    }
    func active(for target:WindowWorkspace.Choice)->WindowAgent? {
        tasks.first {$0.active && $0.target.pid==target.pid}
    }
    var pinnedTask:WindowAgent? {
        guard let pinned,let item=active(for:pinned),item.target==pinned,!item.external else {return nil}
        return item
    }

    func submit(_ goal:String,to target:WindowWorkspace.Choice,using id:UUID?) throws -> WindowAgent {
        let request=goal.trimmingCharacters(in:.whitespacesAndNewlines)
        guard store.profile==owner,!request.isEmpty,request.utf8.count<=8192,LogRedactor.clean(request)==request else {
            throw WindowPlanError.invalid
        }
        let profile=profiles.entries.first {$0.id==id}
        guard id==nil || profile != nil else {throw WindowPlanError.missing}
        let route=AgentRoute(store:store,profiles:profiles,custom:profile)
        let job=try attach(target,name:route.title,profile:id,external:false,vision:route.vision)
        job.run(request) { text,instructions,image in
            try await route.runWindow(text,instructions:instructions,image:image)
        }
        return job
    }
    func share(_ target:WindowWorkspace.Choice) throws -> WindowAgent {
        guard store.profile==owner,active(for:target)==nil else {throw WindowPlanError.inUse}
        guard running<4 else {throw WindowPlanError.capacity}
        if bridge==nil {
            bridge=try AgentBridge(directory:directory) { [weak self] request in
                guard let self, self.owner==self.store.profile,
                      let agent=self.tasks.first(where:{$0.id==request.arguments.workspace && $0.external && $0.active})
                else {return .failed}
                return await agent.call(request)
            }
        }
        let job=try attach(target,name:"MCP",profile:nil,external:true,vision:true)
        if sharedWindows.count==2 {
            // Warm the lazy lookup while the user reviews the group, outside SwiftUI rendering.
            DispatchQueue.global(qos:.utility).async { _=AgentHub.nodePath }
        }
        return job
    }

    private func attach(_ target:WindowWorkspace.Choice,name:String,profile:UUID?,external:Bool,vision:Bool) throws -> WindowAgent {
        guard active(for:target)==nil else {throw WindowPlanError.inUse}
        guard running<4 else {throw WindowPlanError.capacity}
        let task=WindowAgent(target:target,surface:factory(target),provider:name,profileID:profile,external:external,
                             vision:vision,limit:Int(Double(store.value("steps")) ?? 100))
        task.ended={ [weak self] in
            guard let self else {return}
            if !tasks.contains(where:{$0.external && $0.active}) {bridge?.stop();bridge=nil}
            onChange()
        }
        while tasks.count>=8,let prior=tasks.lastIndex(where:{!$0.active}) {tasks.remove(at:prior)}
        tasks.insert(task,at:0)
        onChange()
        return task
    }
    func config(_ item:WindowAgent)->String? {
        guard store.profile==owner,tasks.contains(where:{$0 === item}),
              item.active,item.external,let socket=bridge?.url.path else {return nil}
        let app=Bundle.main.bundleURL
        let tool=Bundle.main.url(forResource:"cloudy-mcp",withExtension:nil) ??
                app.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tools/cloudy-mcp")
        let object:[String:Any]=["mcpServers":["cloudy-"+String(item.id.uuidString.prefix(6)).lowercased():[
            "command":"/usr/bin/python3","args":["-I",tool.path,"--workspace",item.id.uuidString,"--socket",socket]]]]
        guard let data=try? JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else {return nil}
        return String(data:data,encoding:.utf8)
    }
    var sharedWindows:[WindowAgent] {tasks.reversed().filter{$0.external && $0.active}}
    #if DEBUG
    func previewSharedWindows(_ targets:[WindowWorkspace.Choice]) throws {
        guard CommandLine.arguments.contains("--preview-agent-controls"),tasks.isEmpty else {throw WindowPlanError.invalid}
        for target in targets {
            _=try attach(target,name:"MCP",profile:nil,external:true,vision:true)
        }
    }
    #endif

    /// The aliases are descriptive enough to select an app without putting
    /// its document title in a process argument or the client's tool schema.
    static func alias(_ item:WindowAgent,at index:Int)->String {
        let app=item.target.name.components(separatedBy:" · ").first ?? ""
        let title=app.unicodeScalars.filter {CharacterSet.letters.contains($0)
            || CharacterSet.decimalDigits.contains($0) || " ._-".unicodeScalars.contains($0)}
        let short=String(String.UnicodeScalarView(title.prefix(48))).trimmingCharacters(in:.whitespaces)
        return "\(index+1) "+(short.isEmpty ? "Window":short)
    }
    nonisolated static let nodePath:String? = {
        let home=FileManager.default.homeDirectoryForCurrentUser
        let candidates=["/opt/homebrew/bin/node","/usr/local/bin/node",
                        home.appendingPathComponent(".local/node/bin/node").path]
        return supportedNode(in:candidates,version:nodeVersion)
    }()

    nonisolated static func supportedNode(in candidates:[String],version:(String)->String?)->String? {
        candidates.first { path in
            guard let output=version(path)?.trimmingCharacters(in:.whitespacesAndNewlines),
                  let match=output.wholeMatch(of: /v([0-9]+)\.[0-9]+\.[0-9]+/),
                  let major=Int(match.1) else {return false}
            return major>=20
        }
    }

    private nonisolated static func nodeVersion(_ path:String)->String? {
        guard FileManager.default.isExecutableFile(atPath:path) else {return nil}
        let process=Process(), output=Pipe(), exited=DispatchSemaphore(value:0)
        process.executableURL=URL(fileURLWithPath:path)
        process.arguments=["--version"]
        process.environment=["PATH":"/usr/bin:/bin"]
        process.standardInput=FileHandle.nullDevice
        process.standardError=FileHandle.nullDevice
        process.standardOutput=output
        process.terminationHandler={ _ in exited.signal() }
        do {try process.run()} catch {return nil}
        guard exited.wait(timeout:.now()+1) == .success else {
            if process.isRunning {process.terminate()}
            return nil
        }
        guard process.terminationReason == .exit,process.terminationStatus==0,
              let data=try? output.fileHandleForReading.read(upToCount:64) else {return nil}
        return String(data:data,encoding:.utf8)
    }

    /// Capture only previously shared windows. Reject any change between the
    /// copy dialog opening and confirmation. New sessions need a new config.
    func groupedConfig(_ ids:[UUID],node:@autoclosure ()->String?=AgentHub.nodePath)->String? {
        let items=sharedWindows
        guard store.profile==owner,(2...4).contains(items.count),items.map(\.id)==ids,
              let socket=bridge?.url.path else {return nil}
        var servers=[String:Any]()
        if let node=node() {
            let resource=Bundle.main.url(forResource:"cloudy-windows",withExtension:"mjs")
            #if SWIFT_PACKAGE
            let checkout=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent()
            let path=resource ?? checkout.appendingPathComponent("tools/WindowMCP/cloudy-windows.mjs")
            #else
            guard let path=resource else {return nil}
            #endif
            var args=[path.path,"--socket",socket]
            for (index,item) in items.enumerated() {
                args+=["--app",Self.alias(item,at:index),item.id.uuidString]
            }
            servers["cloudy-windows"]=["command":node,"args":args]
        } else {
            // Without a supported Node, emit independent stdio entries in one config.
            for (i,item) in items.enumerated() {
                guard let json=config(item),let base=try? JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any],
                      let entries=base["mcpServers"] as? [String:Any],let single=entries.values.first else {return nil}
                servers["cloudy-window-\(i+1)"]=single
            }
        }
        guard let data=try? JSONSerialization.data(withJSONObject:["mcpServers":servers],
                                  options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else {return nil}
        return String(data:data,encoding:.utf8)
    }
    func remove(_ job:WindowAgent) {
        job.stop()
        tasks.removeAll{$0.id==job.id}
    }
    func shutdown() {
        pinned=nil
        for task in tasks {task.stop()}
        bridge?.stop()
        bridge=nil
    }
}
