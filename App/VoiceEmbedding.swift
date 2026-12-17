import Foundation
import CoreML
import Accelerate

/// An on-device speaker comparison, never an authentication credential.
/// Only an explicitly saved reference leaves session memory.
struct VoiceVector:Sendable,Equatable,CustomStringConvertible,CustomDebugStringConvertible {
    var description:String {"<local voice reference>"}
    var debugDescription:String {description}
    let coordinates:[Float]
    init?(_ raw:[Float]) {
        guard raw.count==256,raw.allSatisfy(\.isFinite) else {return nil}
        let length=sqrt(vDSP.sumOfSquares(raw))
        guard length.isFinite,length>0.00001 else {return nil}
        coordinates=vDSP.divide(raw,length)
    }
    func similarity(_ other:Self)->Float {
        guard coordinates.count==256,other.coordinates.count==256 else {return -1}
        return vDSP.dot(coordinates,other.coordinates)
    }
    static func center(_ vectors:[Self])->Self? {
        guard !vectors.isEmpty,vectors.allSatisfy({$0.coordinates.count==256}) else {return nil}
        var total=[Float](repeating:0,count:256)
        for v in vectors {vDSP.add(total,v.coordinates,result:&total)}
        return Self(total)
    }
}

struct VoiceFeatures:Sendable {
    let whole:VoiceVector
    let leading:VoiceVector?
    let trailing:VoiceVector?
    let seconds:Double
    var consistency:Float? {
        guard let leading,let trailing else {return nil}
        return leading.similarity(trailing)
    }
}

struct VoiceExcerpt:Sendable,CustomStringConvertible,CustomDebugStringConvertible {
    var description:String {"<session audio>"}
    var debugDescription:String {description}
    static let rate=16_000
    static let maximum=10*rate
    static let minimumSamples=rate*3/10
    static let minimumVoicedBlocks=12
    let samples:[Float]
    let voicedSeconds:Double
    var duration:Double {Double(samples.count)/Double(Self.rate)}
    /// The speech detector has already closed this phrase. A very soft
    /// voice can clear the live detector yet fall below the speaker model's
    /// fixed energy floor. Retry that measurement only for a varying signal
    /// within 6 dB of the floor. Do not extend the cut or add any samples.
    static func committedSpeech(_ input:[Float]) -> Self? {
        if let original=Self(input) {return original}
        let block=320
        guard input.count>=minimumSamples,input.count<=maximum else {return nil}
        let powers=stride(from:0,through:input.count-block,by:block)
            .map {vDSP.meanSquare(input[$0..<($0+block)])}.sorted()
        let low=powers[powers.count/5],high=powers[powers.count*9/10]
        guard high.isFinite,high>=0.0000005,high<0.000008,high>=low*5 else {return nil}
        // A level lift affects only the ranking of quiet windows. The
        // speaker comparison, minimum speech time and ASR input stay intact.
        return Self(vDSP.multiply(Float(2),input))
    }
    /// Work in twenty millisecond windows. Remove only quiet margins.
    /// Keep internal breaths and a short tail for final consonants.
    init?(_ input:[Float]) {
        let block=320
        let source=input.suffix(Self.maximum)
        guard source.count>=Self.minimumSamples else {return nil}
        let powers:[Float]=stride(from:source.startIndex,through:source.endIndex-block,by:block)
            .map {vDSP.meanSquare(source[$0..<($0+block)])}
        let sorted=powers.sorted()
        let peak=sorted[sorted.count*9/10]
        guard peak.isFinite,peak>=0.000002 else {return nil}
        let threshold=max(0.000001,peak*0.008)
        guard let first=powers.firstIndex(where:{$0>=threshold}),
              let last=powers.lastIndex(where:{$0>=threshold}) else {return nil}
        let count=powers.count(where:{$0>=threshold})
        guard count>=Self.minimumVoicedBlocks else {return nil}
        let a=source.startIndex + max(0,first-3)*block
        let b=min(source.endIndex,source.startIndex+(last+5)*block)
        samples=Array(source[a..<b])
        voicedSeconds=Double(count)*0.02
    }
}

enum VoiceModelIssue:Error {case missing, invalid, insufficient}

/// One local prediction returns the turn plus two local views.
/// The two views help reject a change of speaker partway through a turn.
actor VoiceEncoder {
    static let shared=VoiceEncoder()
    private var model:MLModel?
    private var primed=false
    private let explicitURL:URL?
    init(url:URL?=nil) {explicitURL=url}
    private func open() throws -> MLModel {
        if let model {return model}
        guard let url=explicitURL ?? Bundle.main.url(forResource:"wespeaker_v2",withExtension:"mlmodelc",subdirectory:"VoiceMatch")
        else {throw VoiceModelIssue.missing}
        let config=MLModelConfiguration()
        config.computeUnits = .all
        let loaded=try MLModel(contentsOf:url,configuration:config)
        model=loaded
        return loaded
    }
    func prepare() throws { _=try open() }
    /// Core ML may specialize the network at first prediction. Do this
    /// during device setup. No live audio or transcript is involved.
    func prime() throws {
        if primed {return}
        let model=try open()
        let blank=try MLMultiArray(shape:[3,160000],dataType:.float32)
        let mask=try MLMultiArray(shape:[3,589],dataType:.float32)
        blank.dataPointer.assumingMemoryBound(to:Float.self).update(repeating:0,count:blank.count)
        mask.dataPointer.assumingMemoryBound(to:Float.self).update(repeating:1,count:mask.count)
        let input=try MLDictionaryFeatureProvider(dictionary:["waveform":blank,"mask":mask])
        _=try model.prediction(from:input)
        primed=true
    }
    func extract(_ excerpt:VoiceExcerpt) throws -> VoiceFeatures {
        try Task.checkCancellation()
        let model=try open()
        let capacity=VoiceExcerpt.maximum
        let waveform=try MLMultiArray(shape:[3,NSNumber(value:capacity)],dataType:.float32)
        let mask=try MLMultiArray(shape:[3,589],dataType:.float32)
        let input=waveform.dataPointer.assumingMemoryBound(to:Float.self)
        let weights=mask.dataPointer.assumingMemoryBound(to:Float.self)
        let x=excerpt.samples
        let end=x.count,side=min(end,max(9_600,Int((0.45*Double(end)).rounded())))
        // This model computes a single mono filter bank and pools it with
        // three 589-frame time masks. Each mask must follow the tiling
        // of the *same* recording, including a partial last repetition.
        x.withUnsafeBufferPointer { buffer in
            guard let start=buffer.baseAddress else {return}
            var i=0
            while i<capacity {
                let length=min(end,capacity-i)
                input.advanced(by:i).update(from:start,count:length)
                i+=length
            }
        }
        for row in 1...2 {input.advanced(by:row*capacity).update(from:input,count:capacity)}
        for frame in 0..<589 {
            let at=((2*frame+1)*capacity/(2*589)) % end
            weights[frame]=1
            weights[589+frame]=at < side ? 1 : 0
            weights[1178+frame]=at >= end-side ? 1 : 0
        }
        let provider=try MLDictionaryFeatureProvider(dictionary:["waveform":waveform,"mask":mask])
        try Task.checkCancellation()
        let result=try model.prediction(from:provider)
        guard let embedding=result.featureValue(for:"embedding")?.multiArrayValue,
              embedding.count==3*256 else {throw VoiceModelIssue.invalid}
        func vector(_ n:Int)->VoiceVector? {
            VoiceVector((0..<256).map{embedding[n*256+$0].floatValue})
        }
        guard let whole=vector(0) else {throw VoiceModelIssue.invalid}
        let split=side < end && excerpt.voicedSeconds>=1.0
        return VoiceFeatures(whole:whole,leading:split ? vector(1) : nil,trailing:split ? vector(2) : nil,
                             seconds:excerpt.voicedSeconds)
    }
}

/// A session reference comes from a single clear instruction. Explicit
/// enrollment combines three readings and tolerates less ambiguity.
struct VoiceReference:Sendable {
    let center:VoiceVector
    let enrolled:Bool
    let whisper:VoiceVector?
    init(center:VoiceVector,enrolled:Bool,whisper:VoiceVector?=nil) {
        self.center=center
        self.enrolled=enrolled
        self.whisper=enrolled ? whisper:nil
    }
    private static let enrollmentFloor:Float = 0.35
    private static let clearMatch:Float = 0.44
    private static let whisperMatch:Float = 0.65
    private static let minimumAgreement:Float = 0.21
    enum Verdict:String,Sendable,Equatable {
        case accepted, different, mixed, unclear
    }

    /// A second clear request can corroborate the original session voice.
    /// Check the full request and both ends against the same fixed reference.
    static func clearSessionMatch(_ clip:VoiceFeatures?,to reference:VoiceVector)->Bool {
        guard let clip,clip.seconds>=1.25,let a=clip.leading,let b=clip.trailing,
              let consistency=clip.consistency,consistency>=minimumAgreement else {return false}
        return clip.whole.similarity(reference)>=clearMatch &&
            a.similarity(reference)>=clearMatch && b.similarity(reference)>=clearMatch
    }

    // Supplemental evidence belongs to this microphone session only.
    // The saved match always wins, even on the third or later command.
    func compare(_ clip:VoiceFeatures?,witnesses:[VoiceVector] = []) -> Verdict {
        let initial=compareSaved(clip)
        guard enrolled,initial != .accepted,initial != .unclear,let clip else {return initial}
        // Whispering changes the speaker embedding, even when the words
        // are clear. Only the user's separately enrolled quiet readings
        // can supply this match. Never relax the normal voice threshold.
        if let whisper,clip.whole.similarity(whisper)>=Self.whisperMatch {
            if let a=clip.leading,let b=clip.trailing {
                if a.similarity(b)>=Self.minimumAgreement,
                   min(a.similarity(whisper),b.similarity(whisper))>=Self.enrollmentFloor,
                   VoiceReference(center:whisper,enrolled:true).compareSaved(clip) == .accepted {return .accepted}
            } else if clip.leading==nil,clip.trailing==nil {return .accepted}
        }
        guard witnesses.count==2,witnesses[0] != witnesses[1],
              witnesses[0].similarity(witnesses[1])>=Self.enrollmentFloor,
              witnesses.allSatisfy({$0.similarity(center)>=Self.clearMatch}) else {return initial}
        let original=clip.whole.similarity(center)
        if initial == .mixed {
            // Keep a split with a genuinely different voice out. Both ends
            // must match the owner and independently match both witnesses.
            guard let first=clip.leading,let last=clip.trailing,
                  min(first.similarity(center),last.similarity(center),original)>=Self.enrollmentFloor,
                  witnesses.allSatisfy({Self.clearSessionMatch(clip,to:$0)}) else {return initial}
            return .accepted
        }
        guard clip.seconds<1,clip.leading==nil,clip.trailing==nil else {return initial}
        // Short answers have no separate leading and trailing views.
        // Corroborate a narrow miss independently on two clear commands.
        let a=clip.whole.similarity(witnesses[0]),b=clip.whole.similarity(witnesses[1])
        if clip.seconds<0.8 {
            guard original>=0.30,min(a,b)>=Self.clearMatch else {return initial}
        } else {
            guard original>=Self.enrollmentFloor,min(a,b)>=Self.enrollmentFloor,
                  max(a,b)>=Self.clearMatch else {return initial}
        }
        return .accepted
    }

    private func compareSaved(_ clip:VoiceFeatures?) -> Verdict {
        guard let clip,clip.seconds>=0.24 else {return .unclear}
        if let stability=clip.consistency,stability<0.32 {
            // The two views can disagree on tone even for a single speaker.
            // Keep the whole-turn and average owner score requirements.
            // Neither end may fall below the agreement required at enrollment.
            guard enrolled,let a=clip.leading,let b=clip.trailing,
                  clip.whole.similarity(center)>=Self.clearMatch else {return .mixed}
            let first=a.similarity(center),last=b.similarity(center)
            guard min(first,last)>=Self.enrollmentFloor,(first+last)/2>=0.40 else {return .mixed}
            return .accepted
        }
        if let a=clip.leading,let b=clip.trailing,
           min(a.similarity(center),b.similarity(center)) < Self.minimumAgreement {return .different}
        let threshold:Float
        switch clip.seconds {
        case ..<0.8:threshold=0.325
        case ..<1.35:threshold=enrolled ? 0.40 : 0.35
        default:threshold=enrolled ? Self.clearMatch : 0.40
        }
        return clip.whole.similarity(center)>=threshold ? .accepted : .different
    }
    static func consistent(_ sample:VoiceFeatures,with readings:[VoiceVector]) -> Bool {
        sample.seconds>=1.25 && (sample.consistency ?? 0)>=0.32 &&
            readings.allSatisfy{$0.similarity(sample.whole)>=enrollmentFloor}
    }
    static func enrolled(_ readings:[VoiceVector]) -> Self? {
        guard readings.count==3,let center=VoiceVector.center(readings) else {return nil}
        for i in readings.indices {
            guard readings.dropFirst(i+1).allSatisfy({$0.similarity(readings[i])>=enrollmentFloor}) else {return nil}
        }
        return Self(center:center,enrolled:true)
    }
}
