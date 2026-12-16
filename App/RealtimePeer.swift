import AssistantCore
import Foundation
import WebKit

private final class MediaSurface:WKWebView {
    override func hitTest(_ point:NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder:Bool { false }
}

/// One audio track and one ordered event channel. No remote scripts, files,
/// cookies, page navigation, camera permissions or credential access.
@MainActor final class RealtimePeer:NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    enum Event {
        case ready, start(String), end(String), partial(String,String), final(String,String), rejected(String)
        case disconnected(String), denied(String)
    }
    private var view:WKWebView?
    private var handshaking:Task<Void,Never>?
    private var timeout:Task<Void,Never>?
    private var stage = "WebRTC startup"
    private var open = false
    private var configured = false
    private var channel = false
    private var mediaRunning = false
    private struct BridgeFailure:LocalizedError { let errorDescription:String? }
    var event:(Event)->Void = {_ in}
    private let profile:UUID
    init(profile:UUID) { self.profile = profile }
    func start() {
        guard view == nil else { return }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isFraudulentWebsiteWarningEnabled = true
        config.userContentController.add(self,name:"signal")
        let web = MediaSurface(frame:CGRect(x:0,y:0,width:1,height:1),configuration:config)
        web.setAccessibilityElement(false)
        web.isInspectable = false
        // Keep WebKit's audio clock on a visible window. Detached pages can
        // receive data channel messages while Web Audio is suspended.
        let host = NSApp.windows.first { $0.isVisible && $0.identifier?.rawValue == "assistant.shortcutPanel" }
        (host ?? NSApp.keyWindow)?.contentView?.addSubview(web,positioned:.below,relativeTo:nil)
        web.navigationDelegate = self
        view = web
        timeout = Task { [weak self] in
            try? await Task.sleep(for:.seconds(18))
            guard let self,!Task.isCancelled,!open else { return }
            fail(stage+" timed out")
        }
        web.loadHTMLString(Self.page,baseURL:URL(string:"https://localhost/"))
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail("WebRTC process stopped") }
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error) { fail("WebRTC page unavailable") }
    func close() {
        let web = view
        view = nil
        open = false
        event = {_ in}
        timeout?.cancel()
        handshaking?.cancel()
        web?.configuration.userContentController.removeScriptMessageHandler(forName:"signal")
        web?.navigationDelegate = nil
        web?.evaluateJavaScript("window.endCall?.()",completionHandler:nil)
        web?.stopLoading()
        web?.removeFromSuperview()
    }
    private func fail(_ message:String,permanent:Bool = false) {
        guard view != nil else { return }
        let notify = event
        close()
        notify(permanent ? .denied(message) : .disconnected(message))
    }
    private func handshake(_ offer:String) {
        guard handshaking == nil else { return }
        stage = "OpenAI signaling"
        handshaking = Task { [weak self,profile] in
            do {
                let answer = try await CredentialVault(profile:profile).answerRTC(offer)
                guard let self,let web = view,!Task.isCancelled else { return }
                stage = "WebRTC connection"
                try await Self.run(web,"return await window.connectPeer(answer)",["answer":answer])
                guard !Task.isCancelled,view === web else { return }
                mediaRunning = true
                signalReady()
            } catch {
                guard let self,!Task.isCancelled else { return }
                if let failure = error as? BridgeFailure {
                    fail(stage+" · "+failure.localizedDescription)
                } else if let failure = error as? VoiceSignalingFailure {
                    fail(failure.localizedDescription,permanent:true)
                } else if let failure = error as? ComposerFailure {
                    fail(stage+" · "+failure.localizedDescription, permanent:![.network,.service,.limited].contains(failure))
                } else if error is CredentialIssue { fail("Check the API key in Settings",permanent:true) }
                else { fail(stage+" failed") }
            }
        }
    }
    func append(_ data:Data,rate:UInt32) async throws {
        guard open,let web = view,!data.isEmpty else { throw ComposerFailure.interrupted }
        try await Self.run(web,"return await window.playBlock(b,r)",["b":data.base64EncodedString(),"r":Int(rate)])
    }
    private static func run(_ web:WKWebView,_ script:String,_ args:[String:Any]) async throws {
        try await withCheckedThrowingContinuation { (result:CheckedContinuation<Void,Error>) in
            web.callAsyncJavaScript(script,arguments:args,in:nil,in:.page) { outcome in
                switch outcome {
                case .success(let value) where value as? Bool == true: result.resume()
                case .success(let value):
                    let status = value as? String ?? ""
                    let safe = ["running","closed","suspended","interrupted","audio error","SDP rejected"].contains(status)
                    result.resume(throwing:BridgeFailure(errorDescription:"WebRTC media · "+(safe ? status : "audio unavailable")))
                case .failure(let error):
                    result.resume(throwing:BridgeFailure(errorDescription:"WebRTC bridge error \((error as NSError).code)"))
                }
            }
        }
    }
    func userContentController(_ controller:WKUserContentController,didReceive message:WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.webView === view,view != nil,
              let body = message.body as? [String:Any],let kind = body["type"] as? String else { return }
        let id = body["item_id"] as? String ?? ""
        switch kind {
        case "offer": if let sdp = body["sdp"] as? String { handshake(sdp) }
        case "channel": channel = true
        case "unavailable": fail("WebRTC audio is unavailable on this Mac",permanent:true)
        case "lost": fail("WebRTC connection lost")
        case "session.created","session.updated","transcription_session.created":
            guard let session = body["session"] as? [String:Any],
                  let audio = session["audio"] as? [String:Any],let input = audio["input"] as? [String:Any],
                  let vad = input["turn_detection"] as? [String:Any], vad["type"] as? String == "server_vad" else {
                fail("Server voice detection was not enabled",permanent:true)
                return
            }
            configured = true
        case "error": fail("Realtime rejected the session",permanent:true)
        default:
            guard !id.isEmpty,id.utf8.count <= 256,open else { return }
            switch kind {
            case "input_audio_buffer.speech_started": event(.start(id))
            case "input_audio_buffer.speech_stopped": event(.end(id))
            case "conversation.item.input_audio_transcription.delta":
                if let delta = body["delta"] as? String { event(.partial(id,String(delta.prefix(2048)))) }
            case "conversation.item.input_audio_transcription.completed":
                if let text = body["transcript"] as? String { event(.final(id,String(text.prefix(8192)))) }
            case "conversation.item.input_audio_transcription.failed": event(.rejected(id))
            default: break
            }
        }
        signalReady()
    }
    private func signalReady() {
        if !open && mediaRunning && configured && channel && view != nil {
            open = true
            timeout?.cancel()
            event(.ready)
        }
    }
    private static let page = #"""
    <!doctype html><meta charset="UTF-8"><meta http-equiv="Content-Security-Policy"
    content="default-src 'none'; script-src 'unsafe-inline'; connect-src 'none'; base-uri 'none'">
    <script>
    (async function(){
      const emit=packet=>window.webkit.messageHandlers.signal.postMessage(packet);
      try {
        const pc=new RTCPeerConnection({iceServers:[]});
        const ac=new AudioContext({latencyHint:"interactive"});
        const out=ac.createMediaStreamDestination();
        pc.addTrack(out.stream.getAudioTracks()[0],out.stream);
        const channel=pc.createDataChannel("oai-events",{ordered:true});
        let end=0, closed=false;
        const lost=()=>{if(!closed)emit({type:"lost"})};
        channel.onopen=()=>emit({type:"channel"});
        channel.onmessage=e=>{if(typeof e.data==="string" && e.data.length<262144) {
          try {emit(JSON.parse(e.data))} catch {lost()}
        }};
        channel.onclose=channel.onerror=lost;
        pc.onconnectionstatechange=()=>{if(["failed","closed","disconnected"].includes(pc.connectionState))lost()};
        window.endCall=()=>{closed=true;channel.close();pc.close();ac.close()};
        window.connectPeer=async answer=>{
          try {await pc.setRemoteDescription({type:"answer",sdp:answer})} catch {return "SDP rejected"}
          if(ac.state!=="running")await ac.resume();
          return ac.state==="running" || ac.state
        };
        window.playBlock=async(data,hz)=>{
          if(closed)return "closed";
          if(ac.state!=="running")await ac.resume();
          if(ac.state!=="running")return ac.state;
          const raw=atob(data), n=raw.length/2;
          const clip=ac.createBuffer(1,n,hz), f=clip.getChannelData(0);
          for(let i=0;i<n;i++) {
            const sample=raw.charCodeAt(i*2) | (raw.charCodeAt(i*2+1)<<8);
            f[i]=(sample>=32768?sample-65536:sample)/32768
          }
          const node=ac.createBufferSource();
          node.buffer=clip;node.connect(out);
          if(end<ac.currentTime+0.002)end=ac.currentTime+0.035;
          node.start(end);end+=clip.duration;
          node.onended=()=>node.disconnect();
          return true
        };
        const offer=await pc.createOffer();
        await pc.setLocalDescription(offer);
        emit({type:"offer",sdp:pc.localDescription.sdp})
      } catch { emit({type:"unavailable"}) }
    })();
    </script>
    """#
}

// Isolated RTC diagnostic ordering. Never part of live caption dispatch.
struct RecognitionOrder {
    struct Turn {
        let number:Int
        var partial = ""
        var final:String?
        var ended = false
    }
    private(set) var next = 1
    private var items:[String:Turn] = [:]
    private var order:[String] = []
    private var recentlyDone:[String] = []
    var pending:Int { order.count }
    func activeTurn(excluding early:Set<Int>) -> Int? {
        let remaining = order.compactMap{items[$0]?.number}.filter{!early.contains($0)}
        return remaining.count == 1 ? remaining.first : nil
    }
    var hearing:Bool { items.values.contains { !$0.ended } }
    var speakingTurn:Int? {order.last.flatMap{items[$0]}.flatMap{$0.ended ? nil : $0.number}}
    var draft:String { order.last.flatMap { items[$0]?.partial } ?? "" }
    mutating func clearInterrupted() -> Bool {
        let lost = !items.isEmpty
        items.removeAll()
        order.removeAll()
        return lost
    }
    mutating func consume(_ event:RealtimePeer.Event) -> [(Int,String)] {
        switch event {
        case .start(let id):
            guard items[id] == nil,!recentlyDone.contains(id) else { break }
            VoiceTimeline.mark(.speechStart,next)
            items[id] = Turn(number:next)
            order.append(id)
            next += 1
        case .end(let id):
            guard let item = items[id],!item.ended else { break }
            items[id]?.ended = true
            VoiceTimeline.mark(.speechEnd,item.number)
        case let .partial(id,text):
            if let t = items[id],t.partial.utf8.count < 4096 { items[id]?.partial += text }
        case let .final(id,value):
            guard let t = items[id],t.final == nil else { break }
            items[id]?.final = value
        case let .rejected(id): items[id]?.final = ""; items[id]?.ended = true
        default: break
        }
        var output:[(Int,String)] = []
        while let id = order.first,let turn = items[id],let words = turn.final,turn.ended {
            order.removeFirst()
            items.removeValue(forKey:id)
            recentlyDone.append(id)
            if recentlyDone.count > 64 { recentlyDone.removeFirst() }
            output.append((turn.number,words))
        }
        return output
    }
}

