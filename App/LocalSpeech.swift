import Foundation

enum LocalSpeechEngine:String {
    case automatic, parakeet, apple
    static let key="Cloudy.localRecognitionEngine"
    static var directory:URL {Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("LocalSpeech")}
    static var installed:Bool {
        let root=directory
        return FileManager.default.isExecutableFile(atPath:root.appendingPathComponent("start").path) &&
            ["runtime/bin/python","recognize.py","parakeet/encoder-model.int8.onnx","parakeet/decoder_joint-model.int8.onnx",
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
            guard pcm==nil else {throw Failure.closed}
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
    enum Kind {case preview,part,final}
    struct Job {
        let id:Int
        let range:Range<Int>
        let pcm:Data
        let excerpt:VoiceExcerpt?
        let kind:Kind
    }
    typealias Decode = @Sendable (Data?) async throws -> String
    var ready:()->Void = {}
    var failure:()->Void = {}
    var empty:(Int)->Void = {_ in}
    var output:(String,Bool,VoiceExcerpt?,Int)->Void = {_,_,_,_ in}
    private let decode:Decode
    private let shutdown:()->Void
    private var work:Task<Void,Never>?
    private var requests:[Job]=[]
    private var running=false,loaded=false
    private var start:Int?,onset=0,through=0,lastPreview=0,id=0
    private var prefix=""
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
        requests.removeAll{$0.id==id && $0.kind == .preview}
    }
    func advance(_ audio:inout CaptionAudio,signalEnd:Int,final:Bool=false) {
        guard running,let from=start,audio.end>from else {return}
        let end=audio.end
        let kind:Kind
        let cut:Int
        if final {
            kind = .final;cut=end
        } else if end-from>=rate*10 {
            // Split on a low-energy frame and join the text in memory. Never
            // dispatch a long utterance just because an inference chunk ended.
            kind = .part
            cut=audio.quietest(in:from+rate*7..<min(end,from+rate*10))
        } else {
            guard end-lastPreview >= min(rate*2/3, max(rate*2/5,(end-from)/5)),
                  signalEnd>lastPreview,end-signalEnd<rate/4,requests.isEmpty else {return}
            kind = .preview;cut=end
        }
        guard let data=audio.pcm(from..<cut) else {fail();return}
        let evidence=audio.excerpt(samples:onset..<cut,final:final)
        lastPreview=cut
        requests.removeAll{$0.kind == .preview}
        guard requests.count<12 else {fail();return}
        requests.append(Job(id:id,range:from..<cut,pcm:data,excerpt:evidence,kind:kind))
        if final {start=nil;through=cut}
        else if kind == .part {start=cut}
        process()
    }
    private func process() {
        guard running,work==nil else {return}
        work=Task { [weak self] in
            guard let self else {return}
            defer {work=nil}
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
                    let words=try await decode(item.pcm)
                    guard running,!Task.isCancelled else {return}
                    let elapsed=Int((DispatchTime.now().uptimeNanoseconds-began)/1_000_000)
                    if item.kind == .preview && (item.id != id || start != item.range.lowerBound) {continue}
                    let line=[prefix,words].filter{!$0.isEmpty}.joined(separator:" ")
                    if item.kind == .part {prefix=line}
                    let final=item.kind == .final
                    if final {
                        MicTrace.shared.event("parakeet_final_ms",elapsed)
                        prefix=""
                    }
                    guard line.contains(where:{$0.isLetter || $0.isNumber}) else {
                        // An empty decode still retires the cut. Never use
                        // a provisional guess as the missing instruction.
                        if final {empty(item.range.upperBound)}
                        continue
                    }
                    if final || (item.id==id && start != nil) {
                        output(line,final,item.excerpt,item.range.upperBound)
                    }
                }
            } catch {if running && !Task.isCancelled {fail()}}
        }
    }
    func drain() async throws {
        while let work {await work.value}
        guard running,loaded,!Task.isCancelled else {throw CancellationError()}
    }
    private func fail() {
        let callback=failure
        stop()
        callback()
    }
    func stop() {
        running=false
        work?.cancel()
        requests.removeAll()
        start=nil;prefix=""
        ready={};failure={};empty={_ in};output={_,_,_,_ in}
        shutdown()
    }
}
