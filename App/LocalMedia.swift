import AssistantCore
import AppKit
import SwiftUI
import AVFAudio
import AVFoundation
#if CLOUDY_RUST_AUDIO
import CloudyPCM
#endif

/// Cloudy's two original, short sine chimes, synthesized in memory.
@MainActor final class LocalMedia {
    static let shared = LocalMedia()
    private var player:AVAudioPlayer?
    func cue(starting:Bool) {
        let sampleRate = 24000
        let frames = 3840
        var bytes = Data("RIFF".utf8)
        func word<T:FixedWidthInteger>(_ v:T) {
            withUnsafeBytes(of:v.littleEndian) { bytes.append(contentsOf:$0) }
        }
        word(UInt32(36+frames*2))
        bytes.append(Data("WAVEfmt ".utf8))
        word(UInt32(16)); word(UInt16(1)); word(UInt16(1)); word(UInt32(sampleRate))
        word(UInt32(sampleRate*2)); word(UInt16(2)); word(UInt16(16))
        bytes.append(Data("data".utf8)); word(UInt32(frames*2))
        for i in 0..<frames {
            let t = Double(i)/Double(sampleRate)
            let f = (i < frames/2) == starting ? 659.255 : 987.767
            let envelope = pow(sin(Double.pi*Double(i%(frames/2))/Double(frames/2)),2)
            word(Int16(3200*envelope*sin(2*Double.pi*f*t)))
        }
        player = try? AVAudioPlayer(data:bytes)
        player?.play()
    }
}

@MainActor final class CursorPreview {
    private var panel: NSPanel?
    private var dismissal: Task<Void,Never>?
    func close() {
        dismissal?.cancel()
        dismissal = nil
        panel?.orderOut(nil)
        panel = nil
    }
    func show(mode: String) {
        close()
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let width = min(680, visible.width - 24)
        let frame = NSRect(x: visible.midX - width / 2, y: visible.maxY - 245, width: width, height: 130)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.canJoinAllApplications,.ignoresCycle]
        panel.contentView = NSHostingView(rootView: PreviewFlight(width: width, mode: mode))
        panel.orderFrontRegardless()
        self.panel = panel
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2.4)) } catch { return }
            self?.close()
        }
    }
}

/// A visual sample. The cursor never moves the user's mouse or clicks a real target.
private struct PreviewFlight: View {
    let width: CGFloat
    let mode: String
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var cursor = false
    @State private var landed = false
    @State private var pressed = false
    @State private var ring = false
    var body: some View {
        let distance = max(0,width - 150)
        let instant = CursorFlight.departureSeconds(from:.zero,to:.init(x:distance,y:30),fast:false)
        let duration = reduced ? 0 : mode == "Instant" ? instant : distance / (mode == "Deliberate" ? 2600 : 5200)
        ZStack {
            if cursor {
                Circle().stroke(.white.opacity(ring ? 0 : 0.9),lineWidth: 2)
                    .frame(width: ring && !reduced ? 44 : 18, height: ring && !reduced ? 44 : 18)
                    .offset(x: distance / 2, y: 9).opacity(landed ? 1 : 0)
                CloudPointer(cue: ring ? .done : .working,motion:!reduced,level:0,stop:{},demo:true)
                .allowsHitTesting(false)
                .scaleEffect(pressed ? 0.85 : 1)
                .offset(x: (landed ? 1 : -1) * distance / 2, y: landed ? 24 : -6)
            } else {
                CloudyActivityMark(level:0.3,motion:!reduced).offset(x: -distance / 2, y: -12)
            }
        }
        .frame(width: width,height: 130)
        .task {
            do {
                try await Task.sleep(for: .milliseconds(450))
                withAnimation(reduced ? nil : .easeOut(duration: 0.12)) { cursor = true }
                try await Task.sleep(for: .milliseconds(270))
                withAnimation(duration > 0 ? .easeInOut(duration: duration) : nil) { landed = true }
                try await Task.sleep(for: .seconds(duration + 0.08))
                withAnimation(reduced ? nil : .easeIn(duration: 0.065)) { pressed = true }
                withAnimation(reduced ? nil : .easeOut(duration: 0.34)) { ring = true }
                try await Task.sleep(for: .milliseconds(80))
                withAnimation(reduced ? nil : .spring(response: 0.18, dampingFraction: 0.8)) { pressed = false }
            } catch {}
        }
    }
}

/// In-memory, bounded PCM recording for opt-in voice trials.
final class VoiceSample: @unchecked Sendable {
    private let lock = NSLock()
    private var pcm = [Int16]()
    private var sent = 0
    private var rolling = false
    private var overrun = false
    func useRollingBuffer() { lock.withLock { rolling = true } }
    // A newly opened hands-free mic can be delivering samples while Core ML
    // and the input device are still starting. That backlog predates the
    // listening cue. A held shortcut has an explicit earlier start boundary.
    @discardableResult func beginListening() -> Int {
        lock.withLock {
            guard !ended,!rolling else {return 0}
            let discarded=(pcm.count-sent)*1000/Int(rate)
            pcm.removeAll(keepingCapacity:true)
            sent=0
            volume=0
            overrun=false
            rolling=true
            return discarded
        }
    }
    var lostAudio:Bool { lock.withLock { overrun } }
    // A manual stop cuts the rolling stream under the same lock as append.
    // A later microphone callback belongs entirely to the next request.
    func discardRollingInput() {
        lock.withLock {
            guard rolling, !ended else { return }
            pcm.removeAll(keepingCapacity: true)
            sent = 0
            overrun = false
            volume = 0
        }
    }
    private let updates = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
    var available:AsyncStream<Void> { updates.stream }
    private var ended = false
    func finishInput(discard:Bool = false) {
        lock.withLock {
            ended = true
            if discard {
                pcm.removeAll()
                sent = 0
                volume = 0
            }
        }
        updates.continuation.yield(())
        updates.continuation.finish()
    }
    func nextBlock() -> (Data,UInt32)? {
        lock.withLock {
            let count = min(pcm.count-sent,Int(rate)/4)
            guard count > 0 else { return nil }
            let block = pcm[sent..<(sent+count)].withUnsafeBytes { Data($0) }
            sent += count
            if rolling && sent >= Int(rate) {
                pcm.removeFirst(sent)
                sent = 0
            }
            return (block,rate)
        }
    }
    private var volume: Double = 0
    private let rate: UInt32
    private let processed:Bool
    init(rate: UInt32,processed:Bool = false) { self.rate = rate;self.processed = processed }
    var level: Double { lock.withLock { volume } }
    func append(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
        // A multi-input audio interface can have a silent first channel.
        var input = channels[0]
        var best:Float = -1
        if !processed && buffer.format.channelCount > 1 {
            for ch in 0..<min(8,Int(buffer.format.channelCount)) {
                var peak:Float = 0
                for i in stride(from:0,to:Int(buffer.frameLength),by:4) {
                    peak = max(peak,abs(channels[ch][i]))
                }
                if peak > best { best = peak; input = channels[ch] }
            }
        }
        let ready = lock.withLock {
            guard !ended else { return false }
            let n = min(Int(buffer.frameLength), max(0, Int(rate) * (rolling ? 3 : 45) - pcm.count))
            if rolling && n < Int(buffer.frameLength) { overrun = true }
            #if CLOUDY_RUST_AUDIO
            // Optional native kernel. Account for the existing unsent prefix.
            let base=pcm.count
            pcm.append(contentsOf:repeatElement(Int16.zero,count:n))
            let power:Double=pcm.withUnsafeMutableBufferPointer { output in
                guard n>0,let address=output.baseAddress else {return 0}
                return cloudy_pcm(input,address.advanced(by:base),n)
            }
            #else
            var power: Double = 0
            for i in 0..<n {
                let value = input[i].isFinite ? max(-1, min(1, input[i])) : 0
                pcm.append(Int16(value * 32767).littleEndian)
                power += Double(value * value)
            }
            #endif
            volume = min(1, sqrt(power / Double(max(n,1))) * 12)
            // Notify the consumer on the first block, then about every 50 ms.
            return n > 0 && (sent == 0 || pcm.count - sent >= Int(rate)/20)
        }
        if ready { updates.continuation.yield(()) }
    }
    func wav() -> Data {
        lock.withLock {
            var out = Data("RIFF".utf8)
            func append<T: FixedWidthInteger>(_ number: T) {
                withUnsafeBytes(of: number.littleEndian) { out.append(contentsOf: $0) }
            }
            let size = UInt32(pcm.count * 2)
            append(size + 36)
            out.append(Data("WAVEfmt ".utf8))
            append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
            append(rate); append(rate * 2); append(UInt16(2)); append(UInt16(16))
            out.append(Data("data".utf8)); append(size)
            pcm.withUnsafeBytes { out.append(contentsOf: $0) }
            pcm.removeAll()
            return out
        }
    }
}

/// The audio driver can take seconds to create or release a voice-processing
/// device. Order engine transitions without blocking the UI or allowing a
/// replacement to start while a previous shutdown is still in progress.
@MainActor final class AudioHardwareLane {
    private var last:Task<Void,Never>?
    func run<T:Sendable>(_ work:@escaping @Sendable () throws -> T) -> Task<T,Error> {
        let prior = last
        let task = Task.detached(priority:.userInitiated) {
            await prior?.value
            try Task.checkCancellation()
            return try work()
        }
        last = Task { _ = await task.result }
        return task
    }
}

/// One stopped, tap-free device configuration. The serial hardware lane
/// exclusively owns this slot. A change to either side of the echo path
/// requires a fresh engine. Stored values have no sample or transcript.
struct VoiceRouteKey:Equatable,Sendable {
    let input:UInt32
    let uid:String
    let systemInput:UInt32
    let output:UInt32
    static func current(_ target:MicrophoneRoute)->Self {
        .init(input:target.id,uid:target.uid,systemInput:MicrophoneRoute.defaultID,output:MicrophoneRoute.outputID)
    }
}
final class StoppedInputSlot<Value>: @unchecked Sendable {
    private var item:(key:VoiceRouteKey,value:Value,expires:ContinuousClock.Instant)?
    private let lifetime:Duration
    init(lifetime:Duration = .seconds(90)) { self.lifetime=lifetime }
    func contains(_ route:VoiceRouteKey,at now:ContinuousClock.Instant = .now)->Bool {
        lock.withLock {
            guard let item else {return false}
            return item.key==route && item.expires>now
        }
    }
    private let lock=NSLock()
    func put(_ value:Value,for key:VoiceRouteKey,at now:ContinuousClock.Instant = .now) {
        lock.withLock {item=(key,value,now.advanced(by:lifetime))}
    }
    func take(_ route:VoiceRouteKey?,at now:ContinuousClock.Instant = .now)->Value? {
        lock.withLock {
            defer {item=nil}
            guard let item,item.key==route,item.expires>now else {return nil}
            return item.value
        }
    }
    func expire(at now:ContinuousClock.Instant = .now) {
        lock.withLock {if let item,item.expires<=now {self.item=nil}}
    }
}

/// Tap callbacks access only the locked sample. The owner seals it before
/// releasing the engine to the audio worker, even when switching devices.
final class VoiceRecorder: @unchecked Sendable {
    @MainActor private static let hardware = AudioHardwareLane()
    static let standbyTime:Duration = .seconds(15*60)
    private static let stopped=StoppedInputSlot<AVAudioEngine>(lifetime:standbyTime)
    @MainActor private static var preparing=false
    @MainActor private static var opening=0
    @MainActor private static weak var activeRecorder:VoiceRecorder?
    @MainActor static func prepareStoppedInput() {
        guard !preparing,opening==0,activeRecorder?.sample==nil,
              AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {return}
        preparing=true
        let uid=UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
        let job=hardware.run {
            let target=MicrophoneRoute.preferred(uid)
            // Never touch an external headset's Bluetooth routing ahead of a request.
            guard target.id != 0,target.builtIn,uid.isEmpty || target.uid==uid else {return}
            let key=VoiceRouteKey.current(target)
            guard !stopped.contains(key),AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {return}
            _=stopped.take(nil)
            let setup=VoiceRecorder(engine:AVAudioEngine())
            try setup.configureEcho(target)
            guard !setup.engine.isRunning,setup.engine.inputNode.isVoiceProcessingEnabled,
                  AVCaptureDevice.authorizationStatus(for:.audio) == .authorized,
                  key==VoiceRouteKey.current(target) else {return}
            park(setup.engine,for:key)
        }
        Task { _=await job.result; preparing=false }
    }
    private static func park(_ engine:AVAudioEngine,for key:VoiceRouteKey) {
        stopped.put(engine,for:key)
        Task { @MainActor in
            try? await Task.sleep(for:standbyTime)
            _ = hardware.run {stopped.expire()}
        }
    }
    private var engine:AVAudioEngine
    private var configured:VoiceRouteKey?
    private init(engine:AVAudioEngine) {self.engine=engine}
    @MainActor static func discardStoppedEngine() {
        _ = hardware.run { _ = stopped.take(nil) }
    }
    private(set) var inputTitle = "Default microphone"
    private(set) var selectedDevice:String?
    private var sample: VoiceSample?
    var level: Double { sample?.level ?? 0 }
    var liveSample: VoiceSample? { sample }
    private(set) var echoEnabled = false
    @MainActor static func open(live:Bool,preferred:String,reconnecting:Bool=false) async throws -> VoiceRecorder {
        opening+=1
        defer {opening-=1}
        let worker = hardware.run {
            let target = live ? MicrophoneRoute.preferred(preferred) : MicrophoneRoute(MicrophoneRoute.defaultID)
            if reconnecting && target.uid != preferred {throw ComposerFailure.paused}
            if live {MicTrace.shared.event("input_selected")}
            let route = live ? VoiceRouteKey.current(target) : nil
            let parked=stopped.take(reconnecting ? nil:route)
            let recorder = VoiceRecorder(engine:parked ?? AVAudioEngine())
            if parked != nil {
                do {
                    try Task.checkCancellation()
                    guard !recorder.engine.isRunning else {throw ComposerFailure.paused}
                    let input=recorder.engine.inputNode
                    guard input.isVoiceProcessingEnabled,!input.isVoiceProcessingBypassed,
                          !input.isVoiceProcessingInputMuted,
                          MicrophoneRoute.active(input,requested:target).id == target.id
                    else {throw ComposerFailure.paused}
                    try recorder.beginCapture(live:true,target:target)
                    guard recorder.echoEnabled else {throw ComposerFailure.paused}
                    MicTrace.shared.event("input_reused")
                } catch {
                    recorder.abortStart()
                    try Task.checkCancellation()
                    MicTrace.shared.event("input_rebuild")
                    recorder.engine=AVAudioEngine()
                    try recorder.start(live:true,target:target)
                }
            } else {
                try recorder.start(live:live,target:target)
            }
            if recorder.echoEnabled {recorder.configured=route}
            if reconnecting && recorder.selectedDevice != preferred {
                recorder.abortStart()
                throw ComposerFailure.paused
            }
            if Task.isCancelled {
                recorder.abortStart()
                throw CancellationError()
            }
            return recorder
        }
        let active = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {worker.cancel()}
        if Task.isCancelled {
            _ = active.finish(keep:false)
            throw CancellationError()
        }
        activeRecorder=active
        return active
    }
    private func choose(_ target:MicrophoneRoute) throws {
        let unit = engine.inputNode.auAudioUnit
        guard target.id != 0 else {throw ComposerFailure.paused}
        if target.id != unit.deviceID {try unit.setDeviceID(target.id)}
    }
    // This configures only the stopped audio graph. No tap or buffer
    // exists until the user asks to listen and open() calls beginCapture.
    private func configureEcho(_ target:MicrophoneRoute) throws {
        guard target.id != 0 else {throw ComposerFailure.paused}
        let node = engine.inputNode
        MicTrace.shared.event("input_node_ready")
        if target.id != MicrophoneRoute.defaultID {try choose(target)}
        MicTrace.shared.event("input_bound")
        try Task.checkCancellation()
        try node.setVoiceProcessingEnabled(true)
        MicTrace.shared.event("processing_ready")
        try Task.checkCancellation()
        if target.id != MicrophoneRoute.defaultID && MicrophoneRoute.active(node,requested:target).id != target.id {
            try choose(target)
        }
        if node.isVoiceProcessingEnabled {
            node.isVoiceProcessingBypassed = false
            node.isVoiceProcessingAGCEnabled = true
            var duck = node.voiceProcessingOtherAudioDuckingConfiguration
            duck.enableAdvancedDucking = false
            duck.duckingLevel = .min
            node.voiceProcessingOtherAudioDuckingConfiguration = duck
        }
    }
    private func start(live:Bool,target:MicrophoneRoute) throws {
        try Task.checkCancellation()
        if live {
            do {
                try configureEcho(target)
                try beginCapture(live:true,target:target)
                return
            } catch {
                try Task.checkCancellation()
                MicTrace.shared.event("echo_fallback",(error as NSError).code)
                abortStart()
                engine = AVAudioEngine()
                try choose(target)
            }
        }
        try beginCapture(live:live,target:target)
    }
    private func beginCapture(live:Bool,target:MicrophoneRoute) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate >= 8000, format.sampleRate <= 192000, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw ComposerFailure.paused }
        try Task.checkCancellation()
        let clip = VoiceSample(rate: UInt32(format.sampleRate),processed:input.isVoiceProcessingEnabled)
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.receiver(clip))
        sample = clip
        do {try engine.start()} catch {abortStart();throw error}
        if live {
            let route = MicrophoneRoute.active(input,requested:target)
            if route.id != target.id && target.id != MicrophoneRoute.defaultID {
                abortStart()
                throw ComposerFailure.paused
            }
            inputTitle = route.title
            selectedDevice = route.uid
            let echo = input.isVoiceProcessingEnabled && !input.isVoiceProcessingBypassed
            echoEnabled = echo
            MicTrace.shared.route(route.id,category:route.type,hz:Int(format.sampleRate),channels:Int(format.channelCount),
                                  echo:echo,muted:echo && input.isVoiceProcessingInputMuted)
        }
    }
    private nonisolated static func receiver(_ sample: VoiceSample) -> AVAudioNodeTapBlock {
        { buffer, _ in sample.append(buffer) }
    }
    private func stopHardware() {
        engine.stop()
        engine.inputNode.removeTap(onBus:0)
    }
    private func abortStart() {
        guard let clip = sample else {return}
        clip.finishInput(discard:true)
        sample = nil
        stopHardware()
    }
    @MainActor func finish(keep: Bool,reuse:Bool = false,drainLive:Bool=false) -> Data? {
        guard let clip = sample else { return nil }
        clip.finishInput(discard:!keep && !drainLive)
        sample = nil
        let key = reuse && !keep ? configured : nil
        _ = Self.hardware.run { [self] in
            stopHardware()
            guard let key,!engine.isRunning,
                  AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {return}
            engine.reset()
            Self.park(engine,for:key)
        }
        return keep ? clip.wav() : nil
    }
}

/// A short, quiet pair of decaying sinusoidal tones. Synthesized once locally,
/// independent of the mic and of the system's alert or output volume.
@MainActor final class SelectionAudio {
    static let shared = SelectionAudio()
    enum Note: CaseIterable { case change, confirm }
    private var players: [Note: AVAudioPlayer] = [:]
    private var lastPlay: TimeInterval = 0
    private init() {
        for note in Note.allCases {
            if let player = try? AVAudioPlayer(data: Self.tone(note)) {
                players[note] = player
            }
        }
    }
    static func tone(_ note: Note) -> Data {
        let rate = 24000, n = note == .change ? 2100 : 5200
        var wav = Data()
        func text(_ v:String) { wav.append(contentsOf:v.utf8) }
        func number<T:FixedWidthInteger>(_ value:T) {
            withUnsafeBytes(of:value.littleEndian) { wav.append(contentsOf:$0) }
        }
        text("RIFF"); number(UInt32(36+n*2)); text("WAVEfmt ")
        number(UInt32(16)); number(UInt16(1)); number(UInt16(1))
        number(UInt32(rate)); number(UInt32(rate*2)); number(UInt16(2)); number(UInt16(16))
        text("data"); number(UInt32(n*2))
        let pitch:Double = note == .change ? 720 : 660
        for i in 0..<n {
            let t = Double(i)/Double(rate)
            let theta = 2 * Double.pi * pitch * t
            let envelope = min(1,t*310) * exp(-t * (note == .change ? 61 : 26))
            let wave = sin(theta) + 0.24 * sin(1.5 * theta)
            let second = max(0,t-0.061)
            let chime = note == .confirm ? min(1,second*240) * exp(-second*30) * sin(2*Double.pi*990*second) : 0
            number(Int16(2500*(envelope*wave+0.8*chime)))
        }
        return wav
    }
    func play(_ note:Note, enabled:Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard enabled, now - lastPlay > 0.07, let player = players[note] else { return }
        lastPlay = now
        player.currentTime = 0
        player.play()
    }
}
