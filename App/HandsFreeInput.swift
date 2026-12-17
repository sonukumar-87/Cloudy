import AssistantCore
import Foundation

/// Keep draining the three-second capture buffer even when the main actor
/// is busy. The timer and the normal low-latency poll share one read cursor.
/// Never splice across a gap or keep an unbounded backlog of instructions.
final class VoicePacketBuffer: @unchecked Sendable {
    typealias Packet = (Data,UInt32)
    private let sample:VoiceSample
    private let lock=NSLock()
    private let timer=DispatchSource.makeTimerSource(queue:.global(qos:.userInitiated))
    private var pending=[Packet]()
    private var frames=0
    private var stopped=false
    private var overflow=false

    init(_ sample:VoiceSample) {
        self.sample=sample
        sample.useRollingBuffer()
        timer.schedule(deadline:.now()+0.25,repeating:.milliseconds(250))
        timer.setEventHandler { [weak self] in self?.prefetch() }
        timer.resume()
    }
    deinit {timer.cancel()}
    func prefetch() {
        lock.withLock {collect()}
    }
    private func collect() {
        guard !stopped,!overflow else {return}
        while let packet=sample.nextBlock() {
            frames+=packet.0.count/2
            guard frames<=6*Int(packet.1) else {
                overflow=true
                pending.removeAll()
                return
            }
            pending.append(packet)
        }
    }
    func take() -> [Packet]? {
        lock.withLock {
            guard !stopped else {return nil}
            collect()
            defer {pending=[];frames=0}
            return overflow || sample.lostAudio ? nil : pending
        }
    }
    func discardPending() {
        lock.withLock {
            guard !stopped else {return}
            // Keep collect() out while both halves of the queue are retired.
            sample.discardRollingInput()
            pending.removeAll(keepingCapacity:true)
            frames=0
            overflow=false
        }
    }
    func stop() {
        timer.cancel()
        lock.withLock {
            stopped=true
            pending.removeAll()
        }
    }
}

/// Delimit turns from the actual audio clock, including blocks received while
/// the UI thread is busy. Keep at most 600ms of local pre-roll during silence.
struct SpeechSlicer {
    enum Event { case begin, pcm(Data), end }
    private var pending = Data()
    private var warm = [Data]()
    private var gate:SpeechPause
    private let pause:Int
    private(set) var speaking = false
    private var length = 0
    private var sampleRate:UInt32?
    init(pause:Int) {
        self.pause = pause
        gate = SpeechPause(pauseTicks:pause,warmup:2)
    }
    mutating func feed(_ block:Data,rate:UInt32) throws -> [Event] {
        guard (8000...192000).contains(rate),block.count.isMultiple(of:2),
              sampleRate == nil || sampleRate == rate else { throw VoiceFlowIssue.input }
        sampleRate = rate
        pending.append(block)
        let bytes = 2*(Int(rate)/20)
        var events:[Event] = []
        while pending.count >= bytes {
            let part = Data(pending.prefix(bytes))
            pending.removeFirst(bytes)
            let power:Double = part.withUnsafeBytes { raw in
                var sum:Double = 0
                for i in stride(from:0,to:raw.count,by:2) {
                    let x = Double(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:i,as:Int16.self)))/32768
                    sum += x*x
                }
                return sum/Double(bytes/2)
            }
            let endpoint = gate.advance(level:min(1,12*sqrt(power)))
            if !speaking {
                warm.append(part)
                if warm.count > 12 { warm.removeFirst() }
                if gate.heardSpeech {
                    speaking = true
                    events.append(.begin)
                    events.append(.pcm(warm.reduce(into:Data()) { $0.append($1) }))
                    warm.removeAll(keepingCapacity:true)
                }
            } else { events.append(.pcm(part)) }
            if speaking {
                length += 1
                guard length <= 875 else { throw VoiceFlowIssue.longTurn }
            }
            if endpoint {
                events.append(.end)
                speaking = false
                length = 0
                gate = SpeechPause(pauseTicks:pause,warmup:0)
            }
        }
        return events
    }
}

enum VoiceFlowIssue:LocalizedError {
    case input, longTurn, full, idle
    var errorDescription:String? {
        switch self {
        case .input: "Cloudy lost the microphone signal. Check the input device in Sound settings."
        case .longTurn: "I couldn’t find a pause. Try a shorter request or check background noise."
        case .full: "The voice queue filled up. I stopped before any more actions."
        case .idle: "Listening ended after 45 seconds of silence."
        }
    }
}

/// Only the microphone and transcription can run ahead of desktop actions.
/// Results from successive sockets are delivered in spoken order.
@MainActor final class HandsFreeInput {
    typealias Transcribe = @Sendable (AsyncStream<Data>,UInt32) async throws -> String
    private let transcribe:Transcribe
    private var audio:AsyncStream<Data>.Continuation?
    private var jobs:[Int:Task<Void,Never>] = [:]
    private var results:[Int:String] = [:]
    private var nextID = 0
    private var deliverID = 0
    private var stopped = false
    private var pump:Task<Void,Never>?
    var heard:(String)->Void = {_ in}
    var update:(Double,Bool,Int,Bool)->Void = {_,_,_,_ in}
    var failed:(Error)->Void = {_ in}
    init(transcribe:@escaping Transcribe) { self.transcribe = transcribe }
    convenience init(profile:UUID) {
        self.init { stream,rate in
            let socket = LiveTranscription(profile:profile)
            do {
                for await block in stream {
                    try Task.checkCancellation()
                    try await socket.append(block,rate:rate)
                }
                try Task.checkCancellation()
                return try await socket.finish()
            } catch {
                await socket.cancel()
                throw error
            }
        }
    }
    func start(sample:VoiceSample,pause:Int,permitted:@escaping ()->Bool) {
        sample.useRollingBuffer()
        pump = Task { [weak self] in
            var slicer = SpeechSlicer(pause:pause)
            var lastInput = ContinuousClock.now, activity = lastInput, lastSignal = lastInput
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for:.milliseconds(32))
                    guard let self, !self.stopped else { return }
                    guard permitted(),!sample.lostAudio else { throw VoiceFlowIssue.input }
                    while let (block,rate) = sample.nextBlock() {
                        lastInput = .now
                        for event in try slicer.feed(block,rate:rate) { try self.accept(event,rate:rate) }
                        if slicer.speaking { activity = lastInput }
                    }
                    if lastInput.duration(to:.now) > .seconds(2) { throw VoiceFlowIssue.input }
                    if activity.duration(to:.now) >= .seconds(45) && self.jobs.isEmpty { throw VoiceFlowIssue.idle }
                    let level = sample.level
                    if level > 0.0005 { lastSignal = .now }
                    self.update(level,slicer.speaking,self.nextID-self.deliverID,lastSignal.duration(to:.now) > .seconds(4))
                }
            } catch {
                if !Task.isCancelled { self?.abort(error) }
            }
        }
    }
    func accept(_ event:SpeechSlicer.Event,rate:UInt32) throws {
        guard !stopped else { throw CancellationError() }
        switch event {
        case .begin:
            guard nextID-deliverID < 4, audio == nil else { throw VoiceFlowIssue.full }
            let id = nextID
            nextID += 1
            let (stream,continuation) = AsyncStream<Data>.makeStream(bufferingPolicy:.bufferingOldest(240))
            audio = continuation
            jobs[id] = Task { [weak self,transcribe] in
                let words: String
                do {
                    words = try await transcribe(stream,rate)
                } catch ComposerFailure.noSpeech {
                    // A blank commit still owns its place between two requests.
                    words = ""
                } catch {
                    if !Task.isCancelled { self?.abort(error) }
                    return
                }
                guard !Task.isCancelled, let self, !stopped else { return }
                jobs.removeValue(forKey:id)
                results[id] = words
                while !stopped, let text = results.removeValue(forKey:deliverID) {
                    deliverID += 1
                    heard(text)
                }
            }
        case let .pcm(data):
            guard let audio, case .enqueued = audio.yield(data) else { throw VoiceFlowIssue.full }
        case .end:
            audio?.finish()
            audio = nil
        }
    }
    func stop() {
        stopped = true
        pump?.cancel()
        pump = nil
        jobs.values.forEach { $0.cancel() }
        jobs.removeAll()
        results.removeAll()
        audio?.finish()
        audio = nil
    }
    private func abort(_ error:Error) {
        guard !stopped else { return }
        stop()
        failed(error)
    }
}
