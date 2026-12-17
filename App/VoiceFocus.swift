import Foundation

/// State belongs to a single listening session. The reference is frozen
/// once selected. Rejected or ambiguous turns can never retrain it.
struct VoiceFocus {
    enum Result:Equatable {case pass, otherSpeaker, multipleSpeakers, unclearSpeaker, conversation}
    private let owner:VoiceReference?
    private(set) var guest=false
    private(set) var reference:VoiceReference?
    // One corroborating vector from a different accepted final. Never
    // persisted, averaged into the reference or updated by a tentative match.
    private var corroboration:VoiceVector?
    // These two independent, accepted commands describe this microphone
    // and room. Never replace the saved reference or train on a recovery.
    private var verifiedOwnerTurns=[VoiceVector]()
    private mutating func resetEvidence() {
        corroboration=nil
        verifiedOwnerTurns.removeAll()
    }
    init(_ saved:VoiceReference? = nil, guest:Bool = false) {
        owner=saved?.enrolled == true ? saved : nil
        self.guest=guest && owner != nil
        reference=self.guest ? nil : saved
    }
    var awaitingGuest:Bool {guest && reference == nil}
    /// Only an explicit handoff can replace a locked voice. Returning to
    /// the owner never needs another Keychain read or enrollment.
    mutating func setGuest(_ enabled:Bool)->Bool {
        guard let owner,enabled != guest else {return false}
        guest=enabled
        resetEvidence()
        reference=enabled ? nil : owner
        return true
    }
    var description:String {
        if guest {return awaitingGuest ? "Guest · Say a full request" : "Guest voice · This session"}
        guard let reference else {return "Listening for your first request"}
        return reference.enrolled ? "My voice" : "Session voice"
    }
    func assess(_ words:String,features:VoiceFeatures?,personal:Bool,answering:Bool=false)->Result {
        let spoken=SpokenInstruction(words)
        // Let anyone turn the microphone off. A clipped "stop" can halt
        // work without authorizing a new action or a replacement task.
        if spoken.plan == .end {return .pass}
        if let reference {
            // Only a reply to Cloudy's outstanding question can use
            // supplemental evidence. New commands use the original filter.
            let reply=answering && !spoken.direct && !spoken.reported && SpeechPhrase.identifiesChoice(words)
            switch reference.compare(features,witnesses:reply ? verifiedOwnerTurns : []) {
            case .accepted:break
            case .mixed:
                guard !guest,!reference.enrolled,let corroboration,
                      VoiceReference.clearSessionMatch(features,to:reference.center),
                      VoiceReference.clearSessionMatch(features,to:corroboration) else {return .multipleSpeakers}
            case .different:return .otherSpeaker
            case .unclear:return spoken.plan == .cancel ? .pass : .unclearSpeaker
            }
        } else if let consistency=features?.consistency,consistency<0.32 {
            return .multipleSpeakers
        }
        if personal && !spoken.addressed {return .conversation}
        // A short or incomplete first turn must not start work with an
        // unbound guest. Stop controls remain available during handoff.
        if awaitingGuest,spoken.plan != .cancel,spoken.plan != .clear,
           !Self.canLearn(spoken,features) {return .unclearSpeaker}
        return .pass
    }
    private static func canLearn(_ spoken:SpokenInstruction,_ features:VoiceFeatures?) -> Bool {
        guard let features,features.seconds>=0.68,(features.consistency ?? 1)>=0.32,
              spoken.direct,!spoken.reported,spoken.body.count>=2,!SpeechPhrase.unfinished(spoken.raw) else {return false}
        switch spoken.plan {
        case .ordinary,.replace:return true
        default:return false
        }
    }
    mutating func learn(_ words:String,features:VoiceFeatures?) -> Bool {
        if let reference {
            // The first reference stays fixed. Never learn from a guest,
            // a preview, a short fragment, or the recovery path itself.
            if !guest,reference.enrolled,verifiedOwnerTurns.count<2,let features,
               features.seconds>=1,(features.consistency ?? 0)>=0.32,
               features.whole.similarity(reference.center)>=0.44,
               reference.compare(features) == .accepted,
               Self.canLearn(SpokenInstruction(words),features) {
                if verifiedOwnerTurns.allSatisfy({$0 != features.whole && $0.similarity(features.whole)>=0.35}) {
                    verifiedOwnerTurns.append(features.whole)
                }
            }
            if !guest,!reference.enrolled,corroboration==nil,let features,
               Self.canLearn(SpokenInstruction(words),features),
               features.whole != reference.center,
               VoiceReference.clearSessionMatch(features,to:reference.center) {
                corroboration=features.whole
            }
            return false
        }
        guard let features,Self.canLearn(SpokenInstruction(words),features) else {return false}
        reference=VoiceReference(center:features.whole,enrolled:false)
        return true
    }
    mutating func changeInput() {
        // Changing microphones in the same guest session isn't permission
        // to let a different person take over.
        resetEvidence()
        if !guest && reference?.enrolled != true {reference=nil}
    }
}
