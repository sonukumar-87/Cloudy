import Foundation
import Darwin

enum LocalSpeechEngine:String {
    case automatic, parakeet, apple
    static let key="Cloudy.localRecognitionEngine"
    static var directory:URL {InstallLocations.current.speechFolder}
    static var installed:Bool { ready(in: directory) }

    static func ready(in root:URL) -> Bool {
        SpeechSetupLocks(directory:root).ready { installed(in:root) }
    }

    // Older verified installations have no marker. Only an incomplete update opts out.
    static func setupPending(in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(".setup-pending").path)
    }

    // Metadata only. The installer uses this while holding the writer locks.
    // Decoder selection and worker checkout must use ready(in:) instead.
    static func installed(in root: URL) -> Bool {
        !setupPending(in: root) &&
            FileManager.default.isExecutableFile(atPath:root.appendingPathComponent("start").path) &&
            FileManager.default.isExecutableFile(atPath:root.appendingPathComponent("runtime/bin/python").path) &&
            ["recognize.py","parakeet/encoder-model.int8.onnx","parakeet/decoder_joint-model.int8.onnx",
             "parakeet/config.json","parakeet/vocab.txt"].allSatisfy{FileManager.default.fileExists(atPath:root.appendingPathComponent($0).path)}
    }
    static func resolved(_ selection:String,locale:Locale,installed:Bool)->LocalSpeechEngine {
        switch LocalSpeechEngine(rawValue:selection) {
        case .parakeet:return .parakeet
        case .apple:return .apple
        default:return installed && locale.language.languageCode?.identifier=="en" ? .parakeet:.apple
        }
    }
    static func current(_ locale:Locale)->LocalSpeechEngine {
        resolved(UserDefaults.standard.string(forKey:key) ?? "",locale:locale,installed:installed)
    }
}

/// Exclusive to one decoder at a time. Mono PCM crosses stdin. Words and
/// audio stay out of arguments, environment, diagnostics and temp files.
final class SpeechPipe:@unchecked Sendable {
    enum Failure:Error {case closed,protocolError,timeout}
    static let startupLimit:Duration = .seconds(30)
    static let decodeLimit:Duration = .seconds(10)
    private enum State {case cold,ready,closed}
    private let queue=DispatchQueue(label:"Cloudy.local-recognition",qos:.userInitiated)
    private let process:Process?
    private let writer:FileHandle,reader:FileHandle
    private let timeout:Duration
    private let startupTimeout:Duration
    private let lock=NSLock()
    private var state=State.cold
    private var released=false // Only the exchange queue or deinit touches the handles.
    var available:Bool {lock.withLock {state == .ready} && process?.isRunning != false}

    init(directory:URL=LocalSpeechEngine.directory) {
        let worker=Process(),input=Pipe(),output=Pipe()
        worker.executableURL=directory.appendingPathComponent("start")
        worker.environment=["PATH":"/usr/bin:/bin"]
        worker.currentDirectoryURL=directory
        worker.standardInput=input
        worker.standardOutput=output
        worker.standardError=FileHandle.nullDevice
        process=worker
        writer=input.fileHandleForWriting
        reader=output.fileHandleForReading
        // Match the installer's allowance for loading the model from disk.
        // A warm decoder keeps its smaller deadline for each utterance.
        startupTimeout = Self.startupLimit
        timeout = Self.decodeLimit
    }
    #if SWIFT_PACKAGE
    // A test peer owns the opposite ends. Exercise the real handshake and
    // exchange queue without launching a recognizer or storing a fixture.
    init(writer:FileHandle,reader:FileHandle,timeout:Duration,startupTimeout:Duration?=nil) {
        process=nil
        self.writer=writer
        self.reader=reader
        self.timeout=timeout
        self.startupTimeout=startupTimeout ?? timeout
    }
    #endif

    func stop() {
        let first=lock.withLock {
            guard state != .closed else {return false}
            state = .closed
            return true
        }
        // Never close a descriptor under a poll/read/write on another thread.
        if first {queue.async { [self] in releaseHandles() }}
    }
    private func releaseHandles() {
        guard !released else {return}
        released=true
        try? writer.close()
        try? reader.close()
        // Process normally closes the other ends at launch. Cover a failed
        // or cancelled launch too. Never wait for child exit to finish I/O.
        try? (process?.standardInput as? Pipe)?.fileHandleForReading.close()
        try? (process?.standardOutput as? Pipe)?.fileHandleForWriting.close()
        if let process,process.isRunning {process.terminate()}
    }
    private func configure(_ fd:Int32) throws {
        let flags=fcntl(fd,F_GETFL,0)
        guard flags != -1,fcntl(fd,F_SETFL,flags | O_NONBLOCK) != -1 else {throw Failure.closed}
    }
    private func check(_ deadline:ContinuousClock.Instant) throws {
        guard lock.withLock({state != .closed}) else {throw Failure.closed}
        guard ContinuousClock.now<deadline else {throw Failure.timeout}
    }
    // One absolute budget covers every fragment, including backpressure on
    // stdin. Poll only after EAGAIN and recheck cancellation at least every
    // 20 ms even when a peer keeps its end open without making progress.
    private func transfer(_ fd:Int32,event:Int16,count:Int,until deadline:ContinuousClock.Instant,
                          _ attempt:(Int)->Int) throws {
        var offset=0
        var descriptor=pollfd(fd:fd,events:event,revents:0)
        while offset<count {
            try check(deadline)
            let n=attempt(offset)
            if n>0 {offset+=n;continue}
            guard n<0 else {throw Failure.closed}
            if errno==EINTR {continue}
            guard errno==EAGAIN || errno==EWOULDBLOCK else {throw Failure.closed}
            let ready=Darwin.poll(&descriptor,1,20)
            if ready==0 || (ready<0 && errno==EINTR) {continue}
            guard ready>0,descriptor.revents & event != 0 else {throw Failure.closed}
        }
        try check(deadline)
    }
    private func read(_ size:Int,until deadline:ContinuousClock.Instant)throws->Data {
        if size==0 {return Data()}
        var result=Data(count:size)
        let fd=reader.fileDescriptor
        try result.withUnsafeMutableBytes { (bytes:UnsafeMutableRawBufferPointer) in
            try transfer(fd,event:Int16(POLLIN),count:size,until:deadline) { offset in
                Darwin.read(fd,bytes.baseAddress!.advanced(by:offset),size-offset)
            }
        }
        return result
    }
    private func exchange(_ pcm:Data?)throws->String {
        let phase=lock.withLock {state}
        let deadline=ContinuousClock.now.advanced(by:phase == .cold ? startupTimeout:timeout)
        switch phase {
        case .closed:throw Failure.closed
        case .cold:
            guard pcm == nil else {throw Failure.closed}
            // Leave the worker's ends blocking. Suppress SIGPIPE only on
            // our private writer if the peer exits during a large frame.
            guard fcntl(writer.fileDescriptor,F_SETNOSIGPIPE,1) != -1 else {throw Failure.closed}
            try configure(writer.fileDescriptor)
            try configure(reader.fileDescriptor)
            func start() throws {
                try check(deadline)
                try process?.run()
                guard try read(4,until:deadline)==Data("PAR3".utf8) else {throw Failure.protocolError}
            }
            if let process {
                guard let directory=process.currentDirectoryURL else {throw Failure.closed}
                // Selection may have happened before setup started. Keep the
                // shared locks through the worker's model-loading handshake.
                try SpeechSetupLocks(directory:directory).withReader(checking:{
                    LocalSpeechEngine.installed(in:directory)
                },start)
            } else {
                try start()
            }
            try lock.withLock {
                guard state != .closed else {throw Failure.closed}
                state = .ready
            }
            return ""
        case .ready:
            guard process?.isRunning != false else {throw Failure.closed}
            // A parked process also receives a new handshake on checkout.
            // Do not perform filesystem checks on individual audio frames.
            if pcm == nil,let process {
                guard let directory=process.currentDirectoryURL,
                      LocalSpeechEngine.ready(in:directory) else {throw Failure.closed}
            }
        }
        guard let pcm else {return ""}
        guard !pcm.isEmpty,pcm.count<=512000,pcm.count%2==0 else {throw Failure.protocolError}
        var size=UInt32(pcm.count).littleEndian
        var frame=withUnsafeBytes(of:&size){Data($0)}
        frame.append(pcm)
        let fd=writer.fileDescriptor
        try frame.withUnsafeBytes { bytes in
            try transfer(fd,event:Int16(POLLOUT),count:bytes.count,until:deadline) { offset in
                Darwin.write(fd,bytes.baseAddress!.advanced(by:offset),bytes.count-offset)
            }
        }
        let length=try read(4,until:deadline).withUnsafeBytes{Int(UInt32(littleEndian:$0.loadUnaligned(as:UInt32.self)))}
        guard length<=16384,let result=String(data:try read(length,until:deadline),encoding:.utf8) else {throw Failure.protocolError}
        return result.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    func request(_ pcm:Data?=nil) async throws -> String {
        let reply:String
        do {
            reply=try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    queue.async { [self] in
                        do {continuation.resume(returning:try exchange(pcm))}
                        catch {
                            lock.withLock {state = .closed}
                            releaseHandles()
                            continuation.resume(throwing:error)
                        }
                    }
                }
            } onCancel: {self.stop()}
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
        return reply
    }
    deinit {releaseHandles()}
}

/// Reuse only a drained Parakeet process across nearby push-to-talk requests.
/// A worker has no audio device or network access. Each checkout creates
/// an entirely new stream, with independent jobs, buffers and callbacks.
@MainActor final class SpeechStandby {
    static let shared=SpeechStandby(directory:LocalSpeechEngine.directory)
    private let directory:URL
    private let lifetime:Duration
    private var idle:SpeechPipe?
    private var expiry:Task<Void,Never>?
    private var warming:Task<Void,Never>?
    // Start only the local process. Its first exchange has no audio.
    // A click while it starts checks out that same serialized pipe.
    func prewarm() {
        guard warming==nil,!hasIdleWorker,LocalSpeechEngine.ready(in:directory) else {return}
        clear()
        let pipe=SpeechPipe(directory:directory)
        launches+=1
        idle=pipe
        warming=Task { [weak self] in
            do {
                _=try await pipe.request()
                guard let self,self.idle===pipe else {return}
                self.warming=nil
                self.storeIdle(pipe)
            } catch {
                guard let self,self.idle===pipe else {return}
                self.clear()
            }
        }
    }

    private func storeIdle(_ pipe:SpeechPipe) {
        idle=pipe
        let end=ContinuousClock.now.advanced(by:lifetime)
        until=end
        expiry=Task { @MainActor [weak self,weak pipe] in
            do {try await Task.sleep(until:end,clock:.continuous)} catch {return}
            guard let self,self.idle===pipe else {return}
            self.clear()
        }
    }
    private var generation=UUID()
    private var until=ContinuousClock.Instant.now
    private(set) var launches=0
    var hasIdleWorker:Bool { idle?.available==true && .now<until }

    init(directory:URL,lifetime:Duration = .seconds(60)) {
        self.directory=directory
        self.lifetime=lifetime
    }

    func discard() {
        generation=UUID()
        clear()
    }

    private func clear() {
        expiry?.cancel()
        expiry=nil
        warming?.cancel()
        warming=nil
        idle?.stop()
        idle=nil
    }

    func open() -> LocalCaptionStream {
        guard LocalSpeechEngine.ready(in:directory) else {
            clear()
            return LocalCaptionStream(decode:{_ in throw SpeechPipe.Failure.closed})
        }
        let pipe:SpeechPipe
        if let current=idle,hasIdleWorker || warming != nil {
            idle=nil
            warming=nil
            expiry?.cancel()
            expiry=nil
            pipe=current
        } else {
            clear()
            launches+=1
            pipe=SpeechPipe(directory:directory)
        }
        let epoch=generation
        return LocalCaptionStream(decode:{try await pipe.request($0)},shutdown:{pipe.stop()},
                                  park:{ [weak self] in
            guard let self,self.generation==epoch,pipe.available,
                  LocalSpeechEngine.ready(in:self.directory) else {pipe.stop();return}
            self.clear()
            self.storeIdle(pipe)
        })
    }
}

/// Snapshot the audio for each irrevocable cut. Coalesce previews while
/// the model is busy, keep finals ordered and never act on a partial.
@MainActor final class LocalCaptionStream {
    private enum Kind {
        case preview,early,part,final
        var provisional:Bool {self == .preview || self == .early}
    }
    // The ring is append-only within a turn. Share just the decode result,
    // never an extra copy of the PCM, speaker evidence or assembled prefix.
    private final class Preview {
        let range:Range<Int>
        let signalEnd:Int
        var words:String?
        init(_ range:Range<Int>,signalEnd:Int) {
            self.range=range;self.signalEnd=signalEnd
        }
    }
    // Jobs for one utterance share its assembly, even after its final has
    // been queued and a newer utterance has begun. Only an open turn can
    // be withdrawn as noise. Its ID is not a cutoff for earlier finals.
    private final class Turn {
        let id:Int,onset:Int,signalStart:Int
        var start:Int,lastPreview:Int
        var preview:Preview?
        var prefix=""
        var missingPart=false
        var withdrawn=false
        init(id:Int,onset:Int,sample:Int) {
            self.id=id;self.onset=onset;signalStart=sample
            start=onset;lastPreview=sample
        }
    }
    private struct Job {
        let turn:Turn
        let range:Range<Int>
        let signalEnd:Int
        let pcm:Data
        let excerpt:VoiceExcerpt?
        let kind:Kind
        let preview:Preview?
    }
    typealias Decode = @Sendable (Data?) async throws -> String
    var ready:()->Void = {}
    var failure:()->Void = {}
    var empty:(Int)->Void = {_ in}
    var emptyPreview:(Int)->Void = {_ in}
    var output:(String,Bool,VoiceExcerpt?,Int)->Void = {_,_,_,_ in}
    private let decode:Decode
    private let shutdown:()->Void
    private let park:(()->Void)?
    private var retired=false
    private var work:Task<Void,Never>?
    private var failureTask:Task<Void,Never>?
    private var requests:[Job]=[]
    private var running=false,loaded=false
    private var current:Turn?
    private var through=0,id=0
    private var latestSignalEnd=0
    private(set) var retryRevision=0
    private(set) var completedParts=0
    private var retiredID=0
    private let rate=VoiceExcerpt.rate

    init(decode:@escaping Decode,shutdown:@escaping ()->Void={},park:(()->Void)?=nil) {
        self.decode=decode;self.shutdown=shutdown;self.park=park
    }
    convenience init(directory:URL=LocalSpeechEngine.directory) {
        let pipe=SpeechPipe(directory:directory)
        self.init(decode:{try await pipe.request($0)},shutdown:{pipe.stop()})
    }
    func prepare() {
        guard !running,!retired else {return}
        failureTask?.cancel()
        failureTask=nil
        running=true
        process()
    }
    func begin(_ sample:Int) {
        guard running,current==nil else {return}
        id+=1
        // A soft first syllable can precede the sustained VAD onset by more
        // than 200 ms. Recover it from the existing ring without delaying
        // the final or crossing a previous committed phrase.
        current=Turn(id:id,onset:max(through,sample-rate*2/5),sample:sample)
    }
    func discard(through end:Int) {
        guard let turn=current else {return}
        turn.withdrawn=true
        current=nil
        through=max(through,end)
        requests.removeAll{$0.turn === turn}
    }
    // Manual Stop also owns sealed jobs and any split already being decoded.
    // Let the worker finish its current exchange so the pipe stays in sync.
    func retireSpeech(through sample:Int) {
        retiredID=id
        through=max(through,sample)
        requests.removeAll()
        current=nil
    }
    // Include 210 ms past the last voiced frame for soft consonants. The
    // adaptive gate can miss a quieter word, so also inspect every 10 ms
    // of the trailing room tone, including any incomplete last window.
    private var padding:Int {rate*210/1000}
    private static let quietRMS=0.0025 // -52 dBFS
    private func quietTail(_ audio:CaptionAudio,signalEnd:Int)->Bool {
        // Leave the first 100 ms for the voice to decay.
        guard let tail=audio.pcm(signalEnd+rate/10..<audio.end) else {return false}
        let step=rate/100*2
        for i in stride(from:0,to:tail.count,by:step) {
            if VoiceSession.rms(tail[i..<min(i+step,tail.count)])>Self.quietRMS {return false}
        }
        return true
    }
    private func matchingPreview(_ range:Range<Int>,signalEnd:Int,audio:CaptionAudio)->Preview? {
        guard let preview=current?.preview,preview.range.lowerBound==range.lowerBound,
              preview.signalEnd==signalEnd else {return nil}
        if preview.range==range {return preview}
        // Only verified quiet may follow the padded preview.
        guard preview.range.upperBound<range.upperBound,
              preview.range.upperBound-signalEnd>=padding,quietTail(audio,signalEnd:signalEnd) else {return nil}
        return preview
    }
    func advance(_ audio:inout CaptionAudio,signalEnd:Int,final:Bool=false) {
        guard running,let turn=current,audio.end>turn.start else {return}
        let from=turn.start
        let end=audio.end
        latestSignalEnd=max(latestSignalEnd,signalEnd)
        if !final,turn.preview?.signalEnd != signalEnd {turn.preview=nil}
        let kind:Kind
        let cut:Int
        if final {
            kind = .final;cut=end
        } else if end-from>=rate*21/2 &&
                    (signalEnd<=from || end-signalEnd<rate/10 || end-from>=rate*12) {
            // If we're already in the end-of-speech pause, keep one complete
            // utterance. A split here can turn a perfectly good full decode
            // into a blank trailing fragment. Resume splitting on new speech
            // or by 12 s, before the 14 s ring wraps. Never delay a final.
            // Split on a low-energy frame and join the text in memory. Never
            // dispatch a long utterance just because an inference chunk ended.
            // Leave at least 1.5 s, longer than the longest pause. A tiny
            // final chunk can lose the last words or contain silence alone.
            kind = .part
            cut=audio.quietest(in:from+rate*7..<from+rate*9)
        } else if end-turn.lastPreview >= min(rate*2/3, max(rate*2/5,(end-from)/5)),
                  signalEnd>turn.lastPreview,end-signalEnd<rate/4,requests.isEmpty,turn.preview==nil {
            kind = .preview;cut=end
        } else {
            // Use idle time inside the existing pause. A speculative decode
            // must not change the displayed caption or the gate's deadline.
            guard work==nil,signalEnd>from,end-signalEnd>=padding,end-signalEnd<LiveSpeechGate.pauseSamples,
                  (turn.preview?.range.upperBound ?? from)<signalEnd+padding,
                  quietTail(audio,signalEnd:signalEnd) else {return}
            kind = .early;cut=end
        }
        guard let data=audio.pcm(from..<cut) else {fail();return}
        let range=from..<cut
        let result:Preview?
        if kind.provisional {
            result=Preview(range,signalEnd:signalEnd)
            turn.preview=result
        } else {
            result=final ? matchingPreview(range,signalEnd:signalEnd,audio:audio):nil
            turn.preview=nil
        }
        let evidence=kind == .early ? nil:audio.excerpt(samples:turn.onset..<cut,final:final)
        if kind != .early {turn.lastPreview=cut}
        requests.removeAll{$0.kind.provisional}
        guard requests.count<12 else {fail();return}
        requests.append(Job(turn:turn,range:range,signalEnd:signalEnd,pcm:data,excerpt:evidence,kind:kind,preview:result))
        if final {current=nil;through=cut}
        else if kind == .part {turn.start=cut}
        process()
    }
    /// A brief word can fill the detector's 120 ms minimum without producing
    /// a speaker excerpt. Count only its own 10 ms windows. The surrounding
    /// room can raise the noise floor but can never supply a voiced window.
    static func supportsShortRetry(in range:Range<Int>,onset:Int,signalEnd:Int,
                                   rms:(Range<Int>)->Double)->Bool {
        let hop=VoiceExcerpt.rate/100
        guard range.contains(onset),signalEnd<=range.upperBound,signalEnd-onset>=12*hop else {return false}
        // Leave 100 ms for consonants and decay. A key release may have
        // no trailing room, in which case use the distant pre-roll if present.
        let tail=signalEnd+10*hop
        let hasTail=range.upperBound-tail>=5*hop
        let first=hasTail ? tail:range.lowerBound
        let last=hasTail ? range.upperBound:onset-10*hop
        let room=stride(from:first,through:last-hop,by:hop).map{rms($0..<($0+hop))}.sorted()
        let levels=stride(from:onset,through:signalEnd-hop,by:hop).map{rms($0..<($0+hop))}
        // A hold can start and end inside the word. With no room sample,
        // require contrast for faint levels rather than boosting flat hiss.
        let noise=room.count>=5 ? room[room.count/2] : min(quietRMS,levels.sorted()[levels.count/10])
        let floor=max(0.001,noise*1.5)

        // Require 100 ms of support within 160 ms. Allow syllable gaps
        // without pooling isolated ticks across the entire recording.
        var supported=0
        for i in levels.indices {
            if levels[i]>=floor {supported+=1}
            if i>=16,levels[i-16]>=floor {supported-=1}
            if supported>=10 {return true}
        }
        return false
    }

    /// Give a blank committed cut one different acoustic framing. Parakeet
    /// can return words for the preview yet miss either side of a split.
    /// Never substitute that preview, drop a piece or retry provisional text.
    private func retryPCM(_ item:Job) -> Data? {
        guard !item.kind.provisional,!item.turn.missingPart else {return nil}
        let pcm=item.pcm
        let brief=item.kind == .final && item.range.lowerBound==item.turn.onset && item.range.count<=rate*5/2
        // The int8 recognizer can emit a blank only at certain frame edges.
        // Change both edges in memory on this single retry. A short isolated
        // word benefits from extra context. Do not wait on the microphone,
        // replay a preview, or change the original signal and final cursors.
        let clipped=brief && item.range.count<rate/2
        let lead=rate*(clipped ? 300 : 200)/1000
        let tail=rate*(clipped ? 600 : 350)/1000
        guard item.range.count+lead+tail<=rate*16 else {return nil}
        if brief {
            let supported=Self.supportsShortRetry(in:item.range,onset:item.turn.signalStart,
                                                  signalEnd:item.signalEnd) { window in
                let start=pcm.startIndex+(window.lowerBound-item.range.lowerBound)*2
                return VoiceSession.rms(pcm[start..<(start+window.count*2)])
            }
            guard supported else {return nil}
        } else {
            // A long utterance's speaker excerpt can include earlier words.
            // Check for voice in this piece itself before retrying silence.
            let voiced=pcm.withUnsafeBytes { raw in
                VoiceExcerpt(raw.bindMemory(to:Int16.self).map {Float(Int16(littleEndian:$0))/32768})
            }
            guard let voiced,voiced.voicedSeconds>=0.24 else {return nil}
        }
        let peak=pcm.withUnsafeBytes { bytes in
            bytes.bindMemory(to:Int16.self).reduce(0) {max($0,abs(Int(Int16(littleEndian:$1))))}
        }
        guard peak>0 else {return nil}
        let gain=min(8.0,max(1.0,12000.0/Double(peak)))
        var padded=Data(count:lead*2)
        if gain>1 {
            var boosted=pcm
            boosted.withUnsafeMutableBytes { bytes in
                let samples=bytes.bindMemory(to:Int16.self)
                for i in samples.indices {
                    let x=Double(Int16(littleEndian:samples[i]))*gain
                    samples[i]=Int16(clamping:Int(x.rounded())).littleEndian
                }
            }
            padded.append(boosted)
        } else {padded.append(pcm)}
        padded.append(Data(count:tail*2))
        // The int8 model can stay blank when the first voiced sample
        // shifts by only a few milliseconds relative to the feature frames.
        // Dither this temporary, speech-verified retry only. Keep the raw
        // recording, VAD input, caption boundaries and ordinary path intact.
        if !clipped { Self.ditherRetry(&padded, brief:brief) }
        return padded
    }
    static func ditherRetry(_ pcm:inout Data,brief:Bool) {
        let amplitude=brief ? 64:16
        var state:UInt32=751
        pcm.withUnsafeMutableBytes { bytes in
            let samples=bytes.bindMemory(to:Int16.self)
            for index in samples.indices {
                state = state &* 1664525 &+ 1013904223
                let offset=(Int(state>>16)-32768)*amplitude/32768
                samples[index]=Int16(clamping:Int(Int16(littleEndian:samples[index]))+offset).littleEndian
            }
        }
    }
    private func isStale(_ item:Job)->Bool {
        latestSignalEnd-item.range.upperBound>=rate
    }
    private func process() {
        guard running,work==nil else {return}
        work=Task { [weak self] in
            guard let self else {return}
            defer {work=nil}
            guard running,!Task.isCancelled else {return}
            do {
                if !loaded {
                    _=try await decode(nil)
                    guard running,!Task.isCancelled else {return}
                    loaded=true
                    ready()
                }
                while running,!Task.isCancelled,!requests.isEmpty {
                    let item=requests.removeFirst()
                    let turn=item.turn
                    // A packet batch can outrun this serial worker. Skip unusable
                    // previews before they can block a final. A silent guess
                    // is only useful while its cache entry still belongs to us.
                    if item.kind == .preview && isStale(item) {continue}
                    if item.kind == .early && item.preview !== turn.preview {continue}
                    let began=DispatchTime.now().uptimeNanoseconds
                    // The serial queue also covers an in-flight preview.
                    // Empty guesses fall back to the full committed PCM.
                    var words:String
                    if let cached=item.preview?.words {words=cached}
                    else {words=try await decode(item.pcm)}
                    guard running,!Task.isCancelled else {return}
                    guard !turn.withdrawn,turn.id>retiredID else {continue}
                    if !words.contains(where:{$0.isLetter || $0.isNumber}),let pcm=retryPCM(item) {
                        retryRevision &+= 1
                        MicTrace.shared.event("parakeet_empty_retry",turn.id)
                        words=try await decode(pcm)
                        guard running,!Task.isCancelled else {return}
                        guard !turn.withdrawn,turn.id>retiredID else {continue}
                        if words.contains(where:{$0.isLetter || $0.isNumber}) {
                            MicTrace.shared.event("parakeet_empty_recovered",turn.id)
                        }
                    }
                    let elapsed=Int((DispatchTime.now().uptimeNanoseconds-began)/1_000_000)
                    if item.kind.provisional {
                        if words.contains(where:{$0.isLetter || $0.isNumber}) {item.preview?.words=words}
                        if item.kind == .early {continue}
                    }
                    if item.kind == .preview && (turn !== current || turn.start != item.range.lowerBound) {continue}
                    let final=item.kind == .final
                    // Losing a middle or last chunk must not turn the
                    // surviving words into a different instruction.
                    let recognized=words.contains(where:{$0.isLetter || $0.isNumber})
                    // A missed split must block execution, but a long
                    // stretch of fan noise can cross a split without
                    // producing any words. Keep learning its level.
                    if item.kind == .preview,!recognized,!turn.prefix.contains(where:{$0.isLetter || $0.isNumber}),
                       !isStale(item) {
                        emptyPreview(item.range.upperBound)
                    }
                    let line=[turn.prefix,words].filter{!$0.isEmpty}.joined(separator:" ")
                    if item.kind == .part {
                        completedParts &+= 1
                        if !recognized {turn.missingPart=true}
                        turn.prefix=line
                    }
                    if final {
                        MicTrace.shared.event("parakeet_final_ms",elapsed)
                        if turn.missingPart || !recognized {
                            empty(item.range.upperBound)
                            continue
                        }
                    }
                    guard !turn.missingPart,recognized else {continue}
                    // Match LiveSpeechGate's one-second limit after the async
                    // decode. A stale prefix still belongs in the final, but
                    // must not update the display or hold a running task.
                    if !final,isStale(item) {continue}
                    if final || turn === current {
                        output(line,final,item.excerpt,item.range.upperBound)
                    }
                }
            } catch {if running && !Task.isCancelled {fail()}}
        }
    }
    func drain() async throws {
        while let work {await work.value}
        await failureTask?.value
        guard running,loaded,!Task.isCancelled else {throw CancellationError()}
    }
    private func fail() {
        let callback=failure
        stop()
        // advance still has exclusive access to the caption buffer. Stop
        // decoding now, but let its owner reset the buffer after we return.
        failureTask=Task { @MainActor [weak self] in
            guard let self,!Task.isCancelled else {return}
            self.failureTask=nil
            callback()
        }
    }
    func finishHeld() {
        guard park != nil,running,loaded,work==nil,requests.isEmpty,failureTask==nil,!Task.isCancelled else {return}
        close(reuse:true)
    }
    func stop() {close(reuse:false)}
    private func close(reuse:Bool) {
        failureTask?.cancel()
        failureTask=nil
        guard running else {return}
        running=false
        retired=true
        work?.cancel()
        requests.removeAll()
        current=nil
        ready={};failure={};empty={_ in};emptyPreview={_ in};output={_,_,_,_ in}
        if reuse,let park {park()} else {shutdown()}
    }
}
