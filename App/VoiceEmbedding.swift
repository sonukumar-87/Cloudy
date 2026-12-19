import Foundation
import Accelerate

struct VoiceExcerpt:Sendable,CustomStringConvertible,CustomDebugStringConvertible {
    var description:String {"<session audio>"}
    var debugDescription:String {description}
    static let rate=16_000
    static let maximum=10*rate
    static let minimumSamples=rate*3/10
    static let minimumVoicedBlocks=12
    private static let block=320
    private static let peakFloor:Float=0.000002
    private static func threshold(_ peak:Float)->Float {max(0.000001,peak*0.008)}
    let samples:[Float]
    let voicedSeconds:Double
    var duration:Double {Double(samples.count)/Double(Self.rate)}
    /// Recheck only a complete phrase. Never extend the cut or add samples.
    static func committedSpeech(_ input:[Float]) -> Self? {
        if let original=Self(input) {return original}
        guard input.count>=minimumSamples,input.count<=maximum else {return nil}
        let powers=stride(from:0,through:input.count-block,by:block)
            .map {vDSP.meanSquare(input[$0..<($0+block)])}.sorted()
        let low=powers[powers.count/5],high=powers[powers.count*9/10]
        // Keep the existing gain retry for varying signals within 6 dB of
        // the floor. Never combine that gain with the alternate alignment.
        if high.isFinite,high>=0.0000005,high<0.000008,high>=low*5,
           let soft=Self(vDSP.multiply(Float(2),input)) {return soft}

        // A short final can miss one 20 ms block at a 10 ms detector boundary.
        // Require 240 ms of support on the original detector grid so splitting
        // a loud edge across two blocks cannot manufacture voiced time.
        guard input.count<rate*4/5,high.isFinite,high>=peakFloor else {return nil}
        let floor=threshold(high),half=block/2
        guard powers.count(where:{$0>=floor})==minimumVoicedBlocks-1 else {return nil}
        let support=stride(from:0,through:input.count-half,by:half).count(where:{
            vDSP.meanSquare(input[$0..<($0+half)])>=floor
        })
        guard support>=2*minimumVoicedBlocks else {return nil}
        return Self(input,offset:half,priorPeak:high)
    }
    /// Work in twenty millisecond windows. Remove only quiet margins.
    /// Keep internal breaths and a short tail for final consonants.
    init?(_ input:[Float]) {
        self.init(input,offset:0,priorPeak:0)
    }
    private init?(_ input:[Float],offset:Int,priorPeak:Float) {
        let block=Self.block
        let source=input.suffix(Self.maximum)
        guard source.count>=Self.minimumSamples else {return nil}
        let origin=source.startIndex+offset
        let powers:[Float]=stride(from:origin,through:source.endIndex-block,by:block)
            .map {vDSP.meanSquare(source[$0..<($0+block)])}
        let sorted=powers.sorted()
        let peak=sorted[sorted.count*9/10]
        guard peak.isFinite,peak>=Self.peakFloor else {return nil}
        let threshold=Self.threshold(max(peak,priorPeak))
        guard let first=powers.firstIndex(where:{$0>=threshold}),
              let last=powers.lastIndex(where:{$0>=threshold}) else {return nil}
        let count=powers.count(where:{$0>=threshold})
        guard count>=Self.minimumVoicedBlocks else {return nil}
        let a=max(source.startIndex,origin+(first-3)*block)
        let b=min(source.endIndex,origin+(last+5)*block)
        samples=Array(source[a..<b])
        voicedSeconds=Double(count)*0.02
    }
}
