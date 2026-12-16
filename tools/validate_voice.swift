// Offline evaluation against LibriSpeech test-clean, CC BY 4.0.
// The executable never opens a mic, transcribes speech or contacts any service.
// Give it the path to the public data folder. It prints only aggregate numbers.
import AVFoundation
import Foundation

@main struct CheckSpeaker {
    static func read(_ file:URL,seconds:Double)throws -> VoiceExcerpt? {
        let src=try AVAudioFile(forReading:file)
        let format=src.processingFormat
        guard format.channelCount==1,format.sampleRate==16000,let b=AVAudioPCMBuffer(pcmFormat:format,frameCapacity:160000) else {return nil}
        try src.read(into:b,frameCount:min(160000,AVAudioFrameCount(src.length)))
        guard let x=b.floatChannelData?[0] else {return nil}
        let samples=Array(UnsafeBufferPointer(start:x,count:Int(b.frameLength)))
        guard let clipped=VoiceExcerpt(samples) else {return nil}
        return VoiceExcerpt(Array(clipped.samples.prefix(Int(16000*seconds))))
    }
    static func quantile(_ a:[Double],_ p:Double)->String {
        a.isEmpty ? "-" : String(format:"%.3f",a.sorted()[Int(Double(a.count-1)*p)])
    }
    static func describe(_ a:[Double])->String {
        [0,0.01,0.05,0.1,0.5,0.9,0.95,0.99,1].map {quantile(a,$0)}.joined(separator:" ")
    }
    static func main() async throws {
        let args=CommandLine.arguments
        guard args.count>=2 else {print("Expected a folder of public LibriSpeech FLACs");return}
        let directory=URL(fileURLWithPath:args[1])
        let files=try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil)
            .filter{$0.pathExtension=="flac"}.sorted{$0.lastPathComponent<$1.lastPathComponent}
        let grouped=Dictionary(grouping:files){$0.lastPathComponent.split(separator:"-")[0]}
        let ids=grouped.keys.sorted()
        let model=VoiceEncoder(url:URL(fileURLWithPath:"App/Resources/VoiceMatch/wespeaker_v2.mlmodelc"))
        let config=DispatchTime.now().uptimeNanoseconds
        try await model.prepare()
        print("Model open ms",(DispatchTime.now().uptimeNanoseconds-config)/1_000_000)
        let n=args.count>2 ? Int(args[2]) ?? 40 : 40
        let offset=args.count>3 ? Int(args[3]) ?? 0 : 0
        var timing=[Double](), ignored=0
        var turns=[[VoiceFeatures?]]()
        for key in ids.dropFirst(offset).prefix(n) {
            guard let group=grouped[key],group.count>=8 else {continue}
            var row=[VoiceFeatures?]()
            for i in 0..<8 {
                let s:[Double]=[4,4,4,0.55,0.8,1.3,2.0,4]
                guard let excerpt=try read(group[i],seconds:s[i]) else {ignored+=1;row.append(nil);continue}
                let t=DispatchTime.now().uptimeNanoseconds
                let v=try await model.extract(excerpt)
                timing.append(Double(DispatchTime.now().uptimeNanoseconds-t)/1e6)
                row.append(v)
            }
            if row.prefix(3).allSatisfy({$0 != nil}) {turns.append(row)}
        }
        print("Speakers",turns.count,"measurements",timing.count,"unusable",ignored)
        print("Min / p1 / p5 / p10 / median / p90 / p95 / p99 / max")
        print("Prediction ms",describe(timing))
        print("Split same",describe(turns.flatMap{$0.compactMap{$0?.consistency.map(Double.init)}}))
        var switches=[VoiceFeatures]()
        for (i,key) in ids.dropFirst(offset).prefix(n).enumerated() {
            guard let first=grouped[key]?[4],let second=grouped[ids[offset+(i+1)%n]]?[5] else {continue}
            for length in [0.8,1.5,2.5] {
                if let a=try read(first,seconds:length),let b=try read(second,seconds:length),
                   let turn=VoiceExcerpt(a.samples+b.samples) {switches.append(try await model.extract(turn))}
            }
        }
        print("Switch pairs",describe(switches.compactMap{$0.consistency.map(Double.init)}))
        for size in [1,3] {
            let centers=turns.map{VoiceVector.center($0.prefix(size).compactMap{$0?.whole})!}
            let references=centers.map{VoiceReference(center:$0,enrolled:size==3)}
            let eligible=turns.map{ clips in
                let examples=clips.prefix(3).compactMap{$0}
                return examples.enumerated().allSatisfy{ index,item in
                    VoiceReference.consistent(item,with:examples.prefix(index).map(\.whole))
                }
            }
            let ready=eligible.count(where:{$0})
            var ownPass=0,otherPass=0,switchedPass=0
            var good=0, impostors=0, short=0, mixed=0, all=0, shortTotal=0
            for (reader,clips) in turns.enumerated() {
                for i in 3..<8 {
                    all+=1
                    if i<5 {shortTotal+=1}
                    for (target,ref) in references.enumerated() {
                        if ref.compare(clips[i]) == .accepted {
                            if eligible[target] {if reader==target {ownPass+=1} else {otherPass+=1}}
                            if reader==target {
                                good+=1
                                if i<5 {short+=1}
                            } else {impostors+=1}
                        }
                    }
                }
                for excerpt in switches.dropFirst(3*reader).prefix(3) {
                    if references[reader].compare(excerpt) == .accepted {mixed+=1;if eligible[reader] {switchedPass+=1}}
                }
            }
            print("Final policy",size,"ref. consistent enrollments",ready,"/",turns.count,"same",good,"/",all,"short",short,"/",shortTotal,"other",impostors,"/",all*(turns.count-1),"changed",mixed,"/",switches.count)
            if size==3 {print("Eligible enrollments, same",ownPass,"/",ready*5,"other",otherPass,"/",ready*5*(turns.count-1),"mixed",switchedPass,"/",ready*3)}
            var enrollments=[Double]()
            for group in turns {
                for i in 1...2 {enrollments.append(Double(group[i]!.whole.similarity(group[0]!.whole)))}
            }
            if size==1 {print("Enrollment pairs",describe(enrollments))}
            for i in 3..<8 {
                var own=[Double](),others=[Double](),lengths=[Double]()
                for (reader,clips) in turns.enumerated() {
                    guard let clip=clips[i] else {continue}
                    lengths.append(clip.seconds)
                    for (candidate,ref) in centers.enumerated() {
                        let score=Double(clip.whole.similarity(ref))
                        if reader==candidate {own.append(score)} else {others.append(score)}
                    }
                }
                print("Templates",size,"length",quantile(lengths,0.5),"same",own.count,describe(own))
                print("Other",others.count,describe(others))
                print("At .20 .25 .30 .35 .40 .45, same accepted / other accepted",
                      [0.2,0.25,0.3,0.35,0.4,0.45].map{t in "\(own.filter{$0>=t}.count)/\(others.filter{$0>=t}.count)"}.joined(separator:" "))
            }
        }
    }
}
