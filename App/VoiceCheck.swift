import SwiftUI
import AVFoundation
import AssistantCore
import os

/// This level check uses the same input and echo path as the composer.
/// It never starts a transcriber or an agent session.
@MainActor enum VoiceDiagnostics {
    static func levels() async throws -> String {
        guard AVCaptureDevice.authorizationStatus(for:.audio) == .authorized else {throw VoiceFlowIssue.input}
        let uid = UserDefaults.standard.string(forKey:MicrophoneRoute.preference) ?? ""
        let recorder = try await VoiceRecorder.open(live:true,preferred:uid)
        defer {_ = recorder.finish(keep:false)}
        guard let sample = recorder.liveSample else {throw VoiceFlowIssue.input}
        sample.useRollingBuffer()
        var peak = 0.0, received = false
        for _ in 0..<100 {
            try await Task.sleep(for:.milliseconds(50))
            while let block = sample.nextBlock() {
                received = true
                peak = max(peak,VoiceSession.rms(block.0))
            }
        }
        guard received else {throw VoiceFlowIssue.input}
        let echo = recorder.echoEnabled ? "Echo cancellation on" : "Direct input"
        return recorder.inputTitle+" · "+echo+" · peak \(Int(20*log10(max(0.000001,peak)))) dBFS"
    }
}

#if CLOUDY_MEASURE
extension VoiceDiagnostics {
    static let phrases = ["Draw a star", "Open the camera", "Move the pointer to the middle"]
    private nonisolated static func collect(_ stream:AsyncStream<(Data,UInt32)>.Continuation) -> AVSpeechSynthesizer.BufferCallback {
        { buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer,pcm.frameLength > 0 else { stream.finish(); return }
            let clip = VoiceSample(rate:UInt32(pcm.format.sampleRate))
            clip.append(pcm)
            while let packet = clip.nextBlock() { stream.yield(packet) }
        }
    }
    static func synthesize(_ phrase:String) async throws -> (Data,UInt32) {
        let voice = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string:phrase)
        utterance.voice = AVSpeechSynthesisVoice(language:"en-US")
        let (stream,channel) = AsyncStream<(Data,UInt32)>.makeStream()
        let timer = Task { try? await Task.sleep(for:.seconds(6)); channel.finish() }
        defer { timer.cancel(); voice.stopSpeaking(at:.immediate) }
        voice.write(utterance,toBufferCallback:collect(channel))
        var bytes = Data(), rate:UInt32 = 0
        for await (data,hz) in stream {
            try Task.checkCancellation()
            guard rate == 0 || rate == hz else { throw VoiceFlowIssue.input }
            rate = hz
            bytes.append(data)
            if bytes.count > Int(hz)*12 { throw VoiceFlowIssue.longTurn }
        }
        guard rate > 0,!bytes.isEmpty else { throw VoiceFlowIssue.input }
        return (bytes,rate)
    }
    static func test(_ phrase:String,profile:UUID) async throws -> String {
        let (pcm,rate) = try await synthesize(phrase)
        var gate = SpeechSlicer(pause:10)
        let padded = Data(count:Int(rate))+pcm+Data(count:Int(rate)*2)
        let events = try gate.feed(padded,rate:rate)
        guard events.contains(where:{if case .end = $0 { true } else { false }}) else { return "Speech detector missed the generated phrase." }
        let started = DispatchTime.now().uptimeNanoseconds
        let socket = LiveTranscription(profile:profile)
        do {
            var committed = false
            for event in events {
                if case let .pcm(data) = event {
                    try await socket.append(data,rate:rate)
                }
                if case .end = event { committed = true; break }
            }
            guard committed else { throw VoiceFlowIssue.input }
            let words = try await socket.finish()
            let ms = (DispatchTime.now().uptimeNanoseconds-started)/1_000_000
            return "“\(words.prefix(100))” · \(ms) ms"
        } catch {
            await socket.cancel()
            throw error
        }
    }
    static func checkPeer(profile:UUID) async throws -> String {
        let peer = RealtimePeer(profile:profile)
        var recordings:[(Data,UInt32)] = []
        for phrase in phrases { recordings.append(try await synthesize(phrase)) }
        var started = 0, ended = 0, deltas = 0, results:[String] = []
        var ready = false, problem:String?
        let start = DispatchTime.now().uptimeNanoseconds
        peer.event = { event in
            switch event {
            case .ready: ready = true
            case .start: started += 1
            case .end: ended += 1
            case .partial: deltas += 1
            case let .final(_,words): results.append(words)
            case let .denied(reason),let .disconnected(reason): problem = reason
            case .rejected: problem = "A turn was rejected"
            }
        }
        peer.start()
        defer { peer.close() }
        while !ready && problem == nil { try await Task.sleep(for:.milliseconds(40)) }
        if let problem { return problem }
        let ms = (DispatchTime.now().uptimeNanoseconds-start)/1_000_000
        for (bytes,hz) in recordings {
            guard problem == nil else { break }
            try await peer.append(bytes,rate:hz)
            try await peer.append(Data(count:Int(hz)*2),rate:hz)
        }
        for _ in 0..<380 {
            if problem != nil || results.count == recordings.count { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        if let problem { return problem }
        func clean(_ s:String) -> String { String(s.lowercased().filter(\.isLetter)) }
        let matched = zip(results,phrases).filter { clean($0) == clean($1) }.count
        return "WebRTC \(ms) ms · VAD \(started)/\(ended) · \(deltas) deltas · \(matched)/3 matches · "+results.map{String($0.prefix(48))}.joined(separator:" / ")
    }
}

/// A clocked, memory-only input. No mic, playback loopback or microphone
/// permission. This exercises the same sample buffers as the real recorder.
@MainActor final class GeneratedVoice {
    let rate:UInt32
    let sample:VoiceSample
    private let block:AVAudioPCMBuffer
    private var audio = Data()
    private var cursor = 0
    private var pump:Task<Void,Never>?
    init(rate:UInt32) throws {
        self.rate = rate
        sample = VoiceSample(rate:rate)
        guard let format = AVAudioFormat(standardFormatWithSampleRate:Double(rate),channels:1),
              let packet = AVAudioPCMBuffer(pcmFormat:format,frameCapacity:rate/50) else { throw VoiceFlowIssue.input }
        block = packet
        block.frameLength = block.frameCapacity
    }
    func start() {
        pump = Task { [weak self] in
            var tick = ContinuousClock.now
            while !Task.isCancelled {
                guard let self else { return }
                fill()
                tick = tick.advanced(by:.milliseconds(20))
                do { try await Task.sleep(until:tick,clock:.continuous) } catch { return }
            }
        }
    }
    private func fill() {
        guard let samples = block.floatChannelData?[0] else { return }
        for i in 0..<Int(block.frameLength) {
            if cursor+1 < audio.count {
                let raw = UInt16(audio[cursor]) | UInt16(audio[cursor+1]) << 8
                samples[i] = Float(Int16(bitPattern:raw))/32768
                cursor += 2
            } else { samples[i] = 0 }
        }
        sample.append(block)
    }
    func speak(_ data:Data) async throws {
        guard cursor >= audio.count else { throw VoiceFlowIssue.input }
        cursor = 0
        audio = data
        while cursor < audio.count { try await Task.sleep(for:.milliseconds(10)) }
    }
    func stop() { pump?.cancel();pump = nil;sample.finishInput();audio = Data() }
}

extension VoiceDiagnostics {
    static func continuous(profile:UUID) async throws -> String {
        let script = ["Open the camera", "Draw a star", "Stop listening"]
        var clips:[Data] = [], rate:UInt32 = 0
        for phrase in script {
            let (audio,hz) = try await synthesize(phrase)
            guard rate == 0 || rate == hz else { throw VoiceFlowIssue.input }
            rate = hz; clips.append(audio)
        }
        let input = try GeneratedVoice(rate:rate)
        let live = VoiceSession()
        var ready = 0, starts = 0, updated = false, earlyText = false
        var turns:[VoiceIntent.Directive] = [], problem:String?
        var clock = [Int]()
        let begin = DispatchTime.now().uptimeNanoseconds
        func ms()->Int { Int((DispatchTime.now().uptimeNanoseconds-begin)/1_000_000) }
        var firstPreview:Int?
        live.onPreview = { if firstPreview == nil { firstPreview = ms() } }
        live.onReady = { ready += 1; clock.append(ms()) }
        live.onDisplay = { status,text,hearing in
            if !text.isEmpty && (hearing || status == "Transcribing") {
                updated = true
                if hearing { earlyText = true }
            }
        }
        live.onWords = { _,words in turns.append(VoiceIntent.check(words)); clock.append(ms()) }
        live.onBarge = { starts += 1 }
        live.onError = { problem = $0 }
        defer { live.stop(); input.stop() }
        live.start(sample:input.sample,permitted:{ true })
        input.start()
        let buffered = ms()
        try await input.speak(clips[0])
        try await Task.sleep(for:.milliseconds(800))
        try await input.speak(clips[1])
        for _ in 0..<360 where problem == nil && turns.count < 2 { try await Task.sleep(for:.milliseconds(50)) }
        if problem == nil && turns.count == 2 {
            try await Task.sleep(for:.milliseconds(200))
            try await input.speak(clips[2])
            for _ in 0..<330 where problem == nil && turns.count < 3 { try await Task.sleep(for:.milliseconds(50)) }
        }
        if let problem { return problem }
        let correct = zip(turns,script).filter { turn,phrase in
            if case .task(let text) = turn { return text.lowercased().filter(\.isLetter) == phrase.lowercased().filter(\.isLetter) }
            return turn == .end && phrase == script.last
        }.count
        return "Live \(correct)/3 · \(starts) starts · \(ready) decoder starts · text \(updated) · during speech \(earlyText) · buffer \(buffered) ms · first caption \(firstPreview ?? -1) ms · ready/finals \(clock) ms"
    }
}

extension VoiceDiagnostics {
    static func webcam(profile:UUID) async throws -> String {
        let (bytes,rate) = try await synthesize("Open webcam")
        let source = try GeneratedVoice(rate:rate), live = VoiceSession()
        var ready = false, problem:String?
        var command:InstantCommand?
        var finalized:UInt64 = 0
        live.onReady = { ready = true }
        live.onError = {problem = $0}
        live.onWords = { _,text in
            finalized = DispatchTime.now().uptimeNanoseconds
            guard case let .task(words) = VoiceIntent.check(text),
                  let value = InstantCommand.parse(words), value == .open("Photo Booth") else {
                problem = "Unexpected recognition. No action taken.";return
            }
            command = value
        }
        defer {live.stop();source.stop()}
        live.start(sample:source.sample,permitted:{true})
        source.start()
        for _ in 0..<900 where !ready && problem == nil {try await Task.sleep(for:.milliseconds(20))}
        guard ready else {return problem ?? "Voice timed out"}
        try await source.speak(bytes)
        let end = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<1600 where command == nil && problem == nil {try await Task.sleep(for:.milliseconds(5))}
        guard let command else {return problem ?? "No recognized request"}
        try Task.checkCancellation()
        let action = DispatchTime.now().uptimeNanoseconds
        _ = try await command.run()
        for _ in 0..<100 where NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.PhotoBooth" {try await Task.sleep(for:.milliseconds(15))}
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.PhotoBooth"
        let now = DispatchTime.now().uptimeNanoseconds
        return "Photo Booth frontmost \(front) · final to dispatch \((action-finalized)/1_000_000) ms · final to front \((now-finalized)/1_000_000) ms · audio end to front \(Int64(now/1_000_000)-Int64(end/1_000_000)) ms · 0 desktop calls"
    }
}

#endif

struct VoiceCheck:View {
    let profile:UUID
    let session:ComposerSession
    let preferences:SettingsStore
    @State private var job:Task<Void,Never>?
    @State private var result = "Ready"
    @State private var phrase = 0
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            Label("Voice check",systemImage:"waveform").font(.title2.bold())
            Text("Check the selected microphone locally for five seconds. No audio is saved or sent.")
            MicChooser()
            Button("Check input level") { run("Listening locally for five seconds…") { try await VoiceDiagnostics.levels() } }
                .disabled(session.autoAsk || session.preparingVoice)
            #if CLOUDY_MEASURE
            Text("Test live transcription with one generated phrase. Only this phrase goes to OpenAI. API charges apply.")
            Button("Test generated speech") {
                let example = VoiceDiagnostics.phrases[phrase]
                phrase = (phrase+1)%VoiceDiagnostics.phrases.count
                run("Testing \(example)…") { try await VoiceDiagnostics.test(example,profile:profile) }
            }
            Button("Test three phrases over WebRTC") {
                run("Opening WebRTC with generated audio…") { try await VoiceDiagnostics.checkPeer(profile:profile) }
            }
            Button("Test local continuous voice") {
                run("Testing local dictation…") { try await VoiceDiagnostics.continuous(profile:profile) }
            }
            Button("Test generated “Open webcam” and launch Photo Booth") {
                run("Testing voice launch…") { try await VoiceDiagnostics.webcam(profile:profile) }
            }
            VoiceBenchPanel(session:session,preferences:preferences)
            #endif
            Text(result).font(.callout.weight(.medium)).foregroundStyle(.secondary).accessibilityIdentifier("voice.result")
                .frame(maxWidth:.infinity,alignment:.leading)
        }.padding(24).disabled(job != nil).onDisappear { job?.cancel() }
    }
    private func run(_ label:String,_ block:@escaping @MainActor () async throws -> String) {
        guard job == nil else { return }
        result = label
        job = Task {
            defer { job = nil }
            do { result = try await block() }
            catch { result = (error as? LocalizedError)?.errorDescription ?? "Check failed. Try again." }
        }
    }
}
