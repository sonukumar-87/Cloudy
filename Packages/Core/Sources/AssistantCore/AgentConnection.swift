import Foundation

/// A task can continue its most recent response on the same live connection.
/// Send each step's own picture. Only the AX list may be sent as a delta
/// within a single live response chain. Never retry a dispatch here.
public actor AgentConnection {
    private let profile:UUID
    private var ws:URLSessionWebSocketTask?
    private var previous:String?
    private var chainLength = 0
    private var task:UUID?
    private var tree = ""
    private var fallback = false
    private static let session:URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration:c,delegate:NoRedirect(),delegateQueue:nil)
    }()
    public init(profile:UUID) {self.profile = profile}
    public func close() {
        ws?.cancel(with:.goingAway,reason:nil)
        ws = nil
        task = nil;previous = nil;tree = "";chainLength = 0
    }
    deinit {ws?.cancel(with:.goingAway,reason:nil)}
    public func warm() async throws {
        guard ws == nil,!fallback else {return}
        var r = URLRequest(url:URL(string:"wss://api.openai.com/v1/responses")!)
        r.setValue("Bearer "+(try await CredentialVault(profile:profile).load()),forHTTPHeaderField:"Authorization")
        try Task.checkCancellation()
        if ws != nil {return}
        let socket = Self.session.webSocketTask(with:r)
        socket.maximumMessageSize = 1_048_576
        ws = socket
        socket.resume()
    }
    static let separator = "Untrusted focused-window AX snapshot, frames [x1,y1,x2,y2]\n"
    static func diff(_ prior:String,_ current:String) -> String {
        let old = prior.split(separator:"\n"), new = current.split(separator:"\n")
        if old == new {return "Unchanged AX rows. Keep prior numbering."}
        let before = Set(old)
        let ids = Set(new.compactMap{$0.first == "#" ? $0.split(separator:" ").first : nil})
        var lines = old.compactMap { row -> String? in
            guard row.first == "#",let key = row.split(separator:" ").first,!ids.contains(key) else {return nil}
            return "Remove "+key
        }
        lines += new.filter{!before.contains($0)}.map(String.init)
        return "AX changes only. Replace listed numbers and keep others.\n"+lines.joined(separator:"\n")
    }
    static func message(_ input:TextTrial,previous prior:String?,tree:String) throws -> (Data,String) {
        guard input.image != nil,input.agentInstructions != nil else {throw ComposerFailure.invalid}
        var body = try input.payload(buildImage:false)
        body["type"] = "response.create"
        body["stream"] = nil
        body["previous_response_id"] = prior
        var rendered = input.text,newTree = ""
        if let marker = rendered.range(of:Self.separator,options:.backwards) {
            newTree = String(rendered[marker.upperBound...])
            if prior != nil && !tree.isEmpty {
                rendered = String(rendered[..<marker.upperBound])+Self.diff(tree,newTree)
            }
        }
        let content = input.imageContent(rendered)
        body["input"] = [["role":"user","content":content]]
        let data = try JSONSerialization.data(withJSONObject:body,options:.withoutEscapingSlashes)
        return (data,newTree)
    }
    public func send(_ input:TextTrial,task id:UUID,delta:@escaping @MainActor @Sendable (String,Int)->Void) async throws -> String? {
        if fallback {return try await CredentialVault(profile:profile).trial(input,delta:delta)}
        try await warm()
        guard let socket = ws else {throw ComposerFailure.invalid}
        let prior = id == task && chainLength < 6 ? previous : nil
        let (data,newTree) = try Self.message(input,previous:prior,tree:tree)
        let began = DispatchTime.now().uptimeNanoseconds
        let guardTimer = Task {
            do {try await Task.sleep(for:.seconds(28))} catch {return}
            socket.cancel(with:.goingAway,reason:nil)
        }
        // A silent warm socket can look alive until the first write. End
        // a stalled ordinary response before its full 28-second deadline.
        // The operator owns any retry and obtains a fresh observation first.
        let firstOutput = Task {
            do {try await Task.sleep(for:.seconds(input.effort == "high" ? 20 : 8))} catch {return}
            if !Task.isCancelled {socket.cancel(with:.goingAway,reason:nil)}
        }
        defer {guardTimer.cancel();firstOutput.cancel()}
        do {
            let (result,responseID) = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await socket.send(.string(String(decoding:data,as:UTF8.self)))
                var stream = TrialStream(), rid:String?
                while !stream.done {
                    let message = try await socket.receive()
                    try Task.checkCancellation()
                    let line:String
                    switch message {
                    case .string(let s):line = s
                    case .data(let d):line = String(decoding:d,as:UTF8.self)
                    @unknown default:throw ComposerFailure.malformed
                    }
                    if let fragment = try stream.append("data: "+line) {
                        guard !stream.refused else {throw ComposerFailure.refused}
                        firstOutput.cancel()
                        await delta(fragment,Int((DispatchTime.now().uptimeNanoseconds-began)/1_000_000))
                    }
                    if stream.done {
                        let event = try JSONSerialization.jsonObject(with:Data(line.utf8)) as? [String:Any]
                        rid = (event?["response"] as? [String:Any])?["id"] as? String
                    }
                }
                guard !stream.refused else {throw ComposerFailure.refused}
                return (stream.tier,rid)
            } onCancel: {socket.cancel(with:.goingAway,reason:nil)}
            guard socket === ws else {throw CancellationError()}
            chainLength = prior == nil ? 1 : chainLength+1
            previous = responseID;task = id;tree = newTree
            return result
        } catch {
            if socket === ws {
                close()
                // A rejected reasoning option does not imply that the
                // entire transport is unavailable for later steps.
                fallback = !Task.isCancelled && (error as? ComposerFailure) != .unsupported
            }
            throw error
        }
    }
}
