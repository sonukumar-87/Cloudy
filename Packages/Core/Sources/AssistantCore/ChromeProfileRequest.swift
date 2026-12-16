import Foundation

/// Only a direct instruction can request a local profile selection. Its scope
/// distinguishes a continuation from an explicit request to launch Chrome.
public struct ChromeProfileRequest: Equatable, Sendable {
    public enum Scope: Equatable, Sendable { case recent, frontmost, launch }
    public let name: String
    public let scope: Scope

    static func parse(_ text: String, recentChrome: Bool) -> Self? {
        var s = text
        var scope = Scope.recent
        func remove(_ expression: String) -> Bool {
            guard let range = s.range(of: expression, options: [.regularExpression, .caseInsensitive]) else { return false }
            s.removeSubrange(range)
            return true
        }
        let launch = remove(#"^(?:open|launch|start) (?:google )?chrome(?:,? and (?:then )?|, | (?:using|with) )"#)
        if launch { scope = .launch }
        else if remove(#"^(?:in|on) (?:google )?chrome,? "#) || remove(#" (?:in|on) (?:google )?chrome$"#) {
            scope = .frontmost
        }
        let verb = remove(#"^(?:use|choose|select|switch to|go with|pick|open|click on) "#)
        guard verb || launch else { return nil }
        if launch && (!verb || text.range(of:#"(?i) and (?:then )?open "#,options:.regularExpression) != nil),
           text.range(of:#"(?i) (?:using|with) "#,options:.regularExpression) == nil { return nil }
        _ = remove(#"^(?:my|the) "#)
        if remove(#"^(?:google )?chrome "#), !launch { scope = .frontmost }
        let prefix = remove(#"^(?:profile|account) (?:called |named )?"#)
        let suffix = !prefix && remove(#" (?:profile|account)$"#)
        if suffix, remove(#" (?:google )?chrome$"#), !launch { scope = .frontmost }
        guard prefix || suffix || (launch && verb) || (recentChrome && text.range(of:#"(?i)^(?:choose|pick|select|switch to) "#,options:.regularExpression) != nil) else { return nil }
        s = s.trimmingCharacters(in:CharacterSet(charactersIn:" \"“”"))
        // Keep unsupported and ambiguous account commands local. Never pass
        // the label through public home-page resolution or a text completion.
        let valid = (1...64).contains(s.count) &&
            s.range(of:#"^[\p{L}\p{N}][\p{L}\p{M}\p{N} '’._()\-]*$"#,options:.regularExpression) != nil &&
            s.range(of:#"(?i)\b(?:and|then|instead|or|not|create|add|delete|remove|sign in|log in|password|account|profile)\b"#,options:.regularExpression) == nil
        return Self(name:valid ? s : "",scope:scope)
    }
}
