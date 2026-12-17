import Foundation
import Darwin

/// Local only. Starts on an explicit window share, never at app launch.
/// The stdio adapter holds one window capability. It never receives a key.
struct AgentBridgeRequest:Decodable,Sendable {
    enum Tool:String,Decodable {case observe,act}
    struct Arguments:Decodable,Sendable {
        let workspace:UUID
        let snapshot:UUID?
        let actions:[WindowOperation]?
    }
    let tool:Tool
    let arguments:Arguments
    static func decode(_ data:Data) throws -> Self {
        guard data.count<=65_536,
              let body=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              Set(body.keys)==["tool","arguments"],let fields=body["arguments"] as? [String:Any] else {throw WindowPlanError.invalid}
        let request=try JSONDecoder().decode(Self.self,from:data)
        switch request.tool {
        case .observe: guard Set(fields.keys)==["workspace"] else {throw WindowPlanError.invalid}
        case .act:
            guard Set(fields.keys)==["workspace","snapshot","actions"],request.arguments.snapshot != nil,
                  let actions=request.arguments.actions else {throw WindowPlanError.invalid}
            try WindowPlan.checkWireShape(actions)
        }
        return request
    }
}

struct AgentBridgeReply:Encodable,Sendable {
    let ok:Bool
    let text:String
    let jpeg:String?
    var receipt:WindowActionReceipt?
    init(ok:Bool,text:String,jpeg:@autoclosure () -> String? = nil) {
        self.ok=ok
        self.text=text
        // Only observe returns pixels to the MCP client. Defer base64 work
        // until we know that the caller needs the image.
        self.jpeg=WindowActionReceipt.current == nil ? jpeg() : nil
    }
    static let failed=Self(ok:false,text:"No window access. Check the session in Cloudy.")
}

/// Listens on a user-owned, private Unix socket. Each request is bounded,
/// handled once and closed. No port, remote hosts or launched programs.
final class AgentBridge:Sendable {
    typealias Handler = @MainActor @Sendable (AgentBridgeRequest) async -> AgentBridgeReply
    enum Failure:LocalizedError {
        case unavailable, pathTooLong
        var errorDescription:String? {
            switch self {
            case .unavailable: "Cloudy couldn’t open the local MCP connection."
            case .pathTooLong: "The private MCP socket path is too long for macOS."
            }
        }
    }
    let url:URL
    private let source:DispatchSourceRead
    private let queue=DispatchQueue(label:"cloudy.localAgents.connections",qos:.utility,attributes:.concurrent)
    private let permits=DispatchSemaphore(value:6)

    // Keep the same private directory and random token. Darwin also needs
    // one byte for the trailing NUL, even for a multibyte home directory.
    static func socketURL(in directory:URL) throws -> URL {
        let token=String(UUID().uuidString.prefix(10))
        let limit=MemoryLayout.size(ofValue:sockaddr_un().sun_path)
        for name in ["agent-"+token+".sock",token] {
            let candidate=directory.appendingPathComponent(name,isDirectory:false)
            if candidate.path.utf8.count < limit {return candidate}
        }
        throw Failure.pathTooLong
    }

    init(directory:URL,handler:@escaping Handler)throws {
        let fm=FileManager.default
        try fm.createDirectory(at:directory,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var info=stat()
        guard lstat(directory.path,&info)==0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid==getuid(),info.st_mode & 0o077 == 0 else {throw Failure.unavailable}
        url=try Self.socketURL(in:directory)
        let path=url.path
        var address=sockaddr_un()
        address.sun_family=sa_family_t(AF_UNIX)
        address.sun_len=UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of:&address.sun_path) { bytes in
            bytes.copyBytes(from:path.utf8CString.map {UInt8(bitPattern:$0)})
        }
        let fd=socket(AF_UNIX,SOCK_STREAM,0)
        guard fd>=0 else {throw Failure.unavailable}
        var bound=false
        do {
            _=fcntl(fd,F_SETFD,FD_CLOEXEC)
            guard fcntl(fd,F_SETFL,O_NONBLOCK)>=0 else {throw Failure.unavailable}
            let length=socklen_t(MemoryLayout<sockaddr_un>.size)
            let status=withUnsafePointer(to:&address) { ptr in
                ptr.withMemoryRebound(to:sockaddr.self,capacity:1) { Darwin.bind(fd,$0,length) }
            }
            guard status==0 else {throw Failure.unavailable}
            bound=true
            guard chmod(path,0o600)==0,listen(fd,6)==0 else {throw Failure.unavailable}
        } catch {
            Darwin.close(fd)
            if bound {unlink(path)}
            throw error
        }
        let reader=DispatchSource.makeReadSource(fileDescriptor:fd,queue:DispatchQueue(label:"cloudy.localAgents.accept"))
        source=reader
        reader.setCancelHandler {Darwin.close(fd);unlink(path)}
        reader.setEventHandler { [permits,queue] in
            let client=accept(fd,nil,nil)
            guard client>=0 else {return}
            guard permits.wait(timeout:.now()) == .success else {Darwin.close(client);return}
            queue.async {
                guard let request=Self.read(client) else {
                    Darwin.close(client)
                    permits.signal()
                    return
                }
                Task {
                    let answer=await Self.respond(to:request,handler:handler)
                    queue.async {
                        defer {Darwin.close(client);permits.signal()}
                        Self.write(client,answer)
                    }
                }
            }
        }
        reader.resume()
    }

    func stop() {source.cancel()}
    deinit {source.cancel()}

    @MainActor static func respond(to request:AgentBridgeRequest,handler:Handler) async -> AgentBridgeReply {
        guard request.tool == .act else {return await handler(request)}
        let progress=WindowActionReceipt.Progress()
        var reply=await WindowActionReceipt.$current.withValue(progress) {
            await handler(request)
        }
        if !reply.ok {reply.receipt=progress.failure}
        return reply
    }

    private static func read(_ fd:Int32)->AgentBridgeRequest? {
        var uid=uid_t.max,gid=gid_t.max
        guard getpeereid(fd,&uid,&gid)==0,uid==getuid() else {return nil}
        var one:Int32=1, timeout=timeval(tv_sec:3,tv_usec:0)
        _=fcntl(fd,F_SETFD,FD_CLOEXEC)
        guard setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&one,socklen_t(MemoryLayout.size(ofValue:one)))==0,
              setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&timeout,socklen_t(MemoryLayout.size(ofValue:timeout)))==0,
              setsockopt(fd,SOL_SOCKET,SO_SNDTIMEO,&timeout,socklen_t(MemoryLayout.size(ofValue:timeout)))==0,
              fcntl(fd,F_SETFL,0)>=0 else {return nil}
        var data=Data(),bytes=[UInt8](repeating:0,count:4096)
        let stop=ContinuousClock.now.advanced(by:.seconds(4))
        while data.count<65_537 && .now<stop {
            let count=Darwin.read(fd,&bytes,bytes.count)
            guard count>0 else {return nil}
            data.append(contentsOf:bytes.prefix(count))
            if let index=data.firstIndex(of:10) {
                guard index+1==data.count else {return nil}
                return try? AgentBridgeRequest.decode(data.prefix(index))
            }
        }
        return nil
    }
    private static func write(_ fd:Int32,_ reply:AgentBridgeReply) {
        guard var data=try? JSONEncoder().encode(reply),data.count<=6_000_000 else {return}
        data.append(10)
        data.withUnsafeBytes { raw in
            guard let base=raw.baseAddress else {return}
            var pos=0
            while pos<raw.count {
                let n=Darwin.write(fd,base.advanced(by:pos),raw.count-pos)
                guard n>0 else {return}
                pos+=n
            }
        }
    }
}
