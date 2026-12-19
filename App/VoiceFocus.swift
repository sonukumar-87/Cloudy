/// Decide whether speech was directed at Cloudy using language only.
/// The caller still applies wake-name, reported speech and intent policy.
enum VoiceFocus {
    enum Result:Equatable {case pass, conversation}
    static func assess(_ words:String,personal:Bool)->Result {
        guard personal else {return .pass}
        let intent=SpokenInstruction(words)
        return intent.addressed || intent.plan == .end ? .pass : .conversation
    }
}
