import Foundation

enum LocalSpeechEngine:String {
    case automatic, parakeet, apple
    static let key="Cloudy.localRecognitionEngine"
    static var directory:URL {InstallLocations.current.speechFolder}
    static var installed:Bool { installed(in: directory) }
    // Older verified installations have no marker. Only an incomplete update opts out.
    static func setupPending(in root: URL) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(".setup-pending").path)
    }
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

/// One worker per mic session. Only mono PCM crosses stdin. Neither words
/// nor audio are put in arguments, environment, diagnostics or temp files.
final class SpeechPipe:@unchecked Sendable {
    enum Failure:Error {case closed,protocolError}
    private let queue=DispatchQueue(label:"Cloudy.local-recognition",qos:.userInitiated)
    private let launcher:URL
    private let process=Process()
    private let input=Pipe(),output=Pipe()
    private let lock=NSLock()
    private var ended=false
    init(directory:URL=LocalSpeechEngine.directory) {launcher=directory.appendingPathComponent("start")}
    func stop() {
        lock.withLock {
            ended=true
            if process.isRunning {process.terminate()}
        }
    }
    private func read(_ size:Int)throws->Data {
        var result=Data()
        while result.count<size {
            guard let more=try output.fileHandleForReading.read(upToCount:size-result.count),!more.isEmpty else {throw Failure.closed}
            result.append(more)
        }
        return result
    }
    private func exchange(_ pcm:Data?)throws->String {
        guard !lock.withLock({ended}) else {throw Failure.closed}
        if !process.isRunning {
            guard pcm == nil, !LocalSpeechEngine.setupPending(in: launcher.deletingLastPathComponent()) else {
                throw Failure.closed
            }
            process.executableURL=launcher
            process.environment=["PATH":"/usr/bin:/bin"]
            process.currentDirectoryURL=launcher.deletingLastPathComponent()
            process.standardInput=input
            process.standardOutput=output
            process.standardError=FileHandle.nullDevice
            try process.run()
            if lock.withLock({ended}) {stop();throw Failure.closed}
            guard try read(4)==Data("PAR3".utf8) else {throw Failure.protocolError}
            return ""
        }
        guard let pcm else {return ""}
        guard !pcm.isEmpty,pcm.count<=512000,pcm.count%2==0 else {throw Failure.protocolError}
        var size=UInt32(pcm.count).littleEndian
        var frame=withUnsafeBytes(of:&size){Data($0)}
        frame.append(pcm)
        try input.fileHandleForWriting.write(contentsOf:frame)
        let length=try read(4).withUnsafeBytes{Int(UInt32(littleEndian:$0.loadUnaligned(as:UInt32.self)))}
        guard length<=16384,let result=String(data:try read(length),encoding:.utf8) else {throw Failure.protocolError}
        return result.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    func request(_ pcm:Data?=nil) async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    let watchdog=DispatchWorkItem { [weak self] in self?.stop() }
                    DispatchQueue.global().asyncAfter(deadline:.now()+10,execute:watchdog)
                    defer {watchdog.cancel()}
                    do {continuation.resume(returning:try exchange(pcm))}
                    catch {stop();continuation.resume(throwing:error)}
                }
            }
        } onCancel: {self.stop()}
    }
    deinit {stop()}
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
    private struct Job {
        let id:Int
        let range:Range<Int>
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
    private var work:Task<Void,Never>?
    private var failureTask:Task<Void,Never>?
    private var requests:[Job]=[]
    private var running=false,loaded=false
    private var start:Int?,onset=0,through=0,lastPreview=0,id=0
    private var latestSignalEnd=0
    private var preview:Preview?
    private var prefix=""
    private var missingPart=false
    private let rate=VoiceExcerpt.rate

    init(decode:@escaping Decode,shutdown:@escaping ()->Void={}) {
        self.decode=decode;self.shutdown=shutdown
    }
    convenience init(directory:URL=LocalSpeechEngine.directory) {
        let pipe=SpeechPipe(directory:directory)
        self.init(decode:{try await pipe.request($0)},shutdown:{pipe.stop()})
    }
    func prepare() {
        guard !running else {return}
        failureTask?.cancel()
        failureTask=nil
        running=true
        process()
    }
    func begin(_ sample:Int) {
        guard running,start==nil else {return}
        id+=1
        // A soft first syllable can precede the sustained VAD onset by more
        // than 200 ms. Recover it from the existing ring without delaying
        // the final or crossing a previous committed phrase.
        onset=max(through,sample-rate*2/5)
        start=onset
        lastPreview=sample
    }
    func discard(through end:Int) {
        guard start != nil else {return}
        start=nil
        through=end
        preview=nil
        requests.removeAll{$0.id==id && $0.kind.provisional}
    }
    // Include 210 ms past the last voiced frame for soft consonants. The
    // adaptive gate can miss a quieter word, so also inspect every 10 ms
    // of the trailing room tone, including any incomplete last window.
    private var padding:Int {rate*210/1000}
    private func quietTail(_ audio:CaptionAudio,signalEnd:Int)->Bool {
        // Leave the first 100 ms for the voice to decay.
        guard let tail=audio.pcm(signalEnd+rate/10..<audio.end) else {return false}
        let step=rate/100*2
        for i in stride(from:0,to:tail.count,by:step) {
            if VoiceSession.rms(tail[i..<min(i+step,tail.count)])>0.0025 {return false} // -52 dBFS
        }
        return true
    }
    private func matchingPreview(_ range:Range<Int>,signalEnd:Int,audio:CaptionAudio)->Preview? {
        guard let preview,preview.range.lowerBound==range.lowerBound else {return nil}
        // Key release reports the entire submitted buffer as voiced.
        if preview.range==range {return preview}
        // For a pause the speech interval must be unchanged, and only
        // verified quiet may follow the padded preview.
        guard preview.signalEnd==signalEnd,preview.range.upperBound<range.upperBound,
              preview.range.upperBound-signalEnd>=padding,quietTail(audio,signalEnd:signalEnd) else {return nil}
        return preview
    }
    func advance(_ audio:inout CaptionAudio,signalEnd:Int,final:Bool=false) {
        guard running,let from=start,audio.end>from else {return}
        let end=audio.end
        latestSignalEnd=max(latestSignalEnd,signalEnd)
        if !final,preview?.signalEnd != signalEnd {preview=nil}
        let kind:Kind
        let cut:Int
        if final {
            kind = .final;cut=end
        } else if end-from>=rate*21/2 {
            // Split on a low-energy frame and join the text in memory. Never
            // dispatch a long utterance just because an inference chunk ended.
            // Leave at least 1.5 s, longer than the longest pause. A tiny
            // final chunk can lose the last words or contain silence alone.
            kind = .part
            cut=audio.quietest(in:from+rate*7..<from+rate*9)
        } else if end-lastPreview >= min(rate*2/3, max(rate*2/5,(end-from)/5)),
                  signalEnd>lastPreview,end-signalEnd<rate/4,requests.isEmpty,preview==nil {
            kind = .preview;cut=end
        } else {
            // Use idle time inside the existing pause. A speculative decode
            // must not change the displayed caption or the gate's deadline.
            guard work==nil,signalEnd>from,end-signalEnd>=padding,end-signalEnd<LiveSpeechGate.pauseSamples,
                  (preview?.range.upperBound ?? from)<signalEnd+padding,
                  quietTail(audio,signalEnd:signalEnd) else {return}
            kind = .early;cut=end
        }
        guard let data=audio.pcm(from..<cut) else {fail();return}
        let range=from..<cut
        let result:Preview?
        if kind.provisional {
            result=Preview(range,signalEnd:signalEnd)
            preview=result
        } else {
            result=final ? matchingPreview(range,signalEnd:signalEnd,audio:audio):nil
            preview=nil
        }
        let evidence=kind == .early ? nil:audio.excerpt(samples:onset..<cut,final:final)
        if kind != .early {lastPreview=cut}
        requests.removeAll{$0.kind.provisional}
        guard requests.count<12 else {fail();return}
        requests.append(Job(id:id,range:range,pcm:data,excerpt:evidence,kind:kind,preview:result))
        if final {start=nil;through=cut}
        else if kind == .part {start=cut}
        process()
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
                    let began=DispatchTime.now().uptimeNanoseconds
                    // The serial queue also covers an in-flight preview.
                    // Empty guesses fall back to the full committed PCM.
                    let words:String
                    if let cached=item.preview?.words {words=cached}
                    else {words=try await decode(item.pcm)}
                    guard running,!Task.isCancelled else {return}
                    let elapsed=Int((DispatchTime.now().uptimeNanoseconds-began)/1_000_000)
                    if item.kind.provisional {
                        if words.contains(where:{$0.isLetter || $0.isNumber}) {item.preview?.words=words}
                        if item.kind == .early {continue}
                    }
                    if item.kind == .preview && (item.id != id || start != item.range.lowerBound) {continue}
                    let final=item.kind == .final
                    // Losing a middle or last chunk must not turn the
                    // surviving words into a different instruction.
                    let recognized=words.contains(where:{$0.isLetter || $0.isNumber})
                    // A missed split must block execution, but a long
                    // stretch of fan noise can cross a split without
                    // producing any words. Keep learning its level.
                    if item.kind == .preview,!recognized,!prefix.contains(where:{$0.isLetter || $0.isNumber}),
                       latestSignalEnd-item.range.upperBound<rate {
                        emptyPreview(item.range.upperBound)
                    }
                    if item.kind == .part && !recognized {missingPart=true}
                    let line=[prefix,words].filter{!$0.isEmpty}.joined(separator:" ")
                    if item.kind == .part {prefix=line}
                    if final {
                        MicTrace.shared.event("parakeet_final_ms",elapsed)
                        prefix=""
                        if missingPart || !recognized {
                            missingPart=false
                            empty(item.range.upperBound)
                            continue
                        }
                    }
                    guard !missingPart,recognized else {continue}
                    // Match LiveSpeechGate's one-second limit after the async
                    // decode. A stale prefix still belongs in the final, but
                    // must not update the display or hold a running task.
                    if !final,latestSignalEnd-item.range.upperBound>=rate {continue}
                    if final || (item.id==id && start != nil) {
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
    func stop() {
        failureTask?.cancel()
        failureTask=nil
        guard running else {return}
        running=false
        work?.cancel()
        requests.removeAll()
        start=nil;prefix="";preview=nil;missingPart=false
        ready={};failure={};empty={_ in};emptyPreview={_ in};output={_,_,_,_ in}
        shutdown()
    }
}
