import Foundation

/// Only direct user requests enter this parser. Model output, screen text
/// and document contents never become requests.
public enum LocalRequest: Equatable, Sendable {
    case app(String), website(URL), search(String), youtube(String,play:Bool)
    case chromeProfile(ChromeProfileRequest)
    /// Shared by native search and the optional local action parser.
    /// Preserve the case and punctuation of any literal query.
    public static func directCommand(_ input:String)->String? {
        guard input.count < 360, LogRedactor.clean(input) == input else { return nil }
        let trim = commandTrim(input)
        var s = input.trimmingCharacters(in:trim)
        guard !s.contains(where:\.isNewline) else { return nil }
        s = s.replacingOccurrences(of:#"\h+"#,with:" ",options:.regularExpression)
        func strip(_ pattern:String) {
            s = s.replacingOccurrences(of:pattern,with:"",options:[.regularExpression,.caseInsensitive]).trimmingCharacters(in:trim)
        }
        strip(#"^(?:(?:hey|hi|hello|okay|ok|um|uh|assistant|cloudy|please|just|can you|would you|will you|could you|can we|could we|are you able to|go ahead and|i want you to|i['’]d like you to)[, ]+)+"#)
        strip(#"(?:[ ,]+(?:please|for me|right now))+$"#)
        return s.isEmpty ? nil:s
    }
    /// Preserve punctuation belonging to a path, query or fragment. Sentence
    /// punctuation following just a hostname is handled as dictation.
    private static func commandTrim(_ input:String) -> CharacterSet {
        if let last=input.split(whereSeparator:\.isWhitespace).last, last.contains(".") {
            let target = last.lowercased().hasPrefix("https://") ? last.dropFirst(8):last[...]
            if target.contains(where:{"/#?".contains($0)}), directAddress(String(last)) != nil {
                return .whitespacesAndNewlines
            }
        }
        return .whitespacesAndNewlines.union(CharacterSet(charactersIn:",.!?"))
    }

    public static func parse(_ input:String, recentChrome:Bool = false) -> Self? {
        guard var s=directCommand(input) else {return nil}
        let trim = commandTrim(s)
        func strip(_ pattern:String) {
            s = s.replacingOccurrences(of:pattern,with:"",options:[.regularExpression,.caseInsensitive]).trimmingCharacters(in:trim)
        }
        let prefixedBrowser = s.lowercased().hasPrefix("in ")
        strip(#"^(?:search(?: and)?|in (?:google )?chrome,?)\s+(?=open )"#)
        strip(#"^(?:hear|read) (?:me|my message)[,!.?]+\s+(?:please |can you )?"#)
        if let profile = ChromeProfileRequest.parse(s,recentChrome:recentChrome) {
            return .chromeProfile(profile)
        }
        guard let verb = s.range(of:#"^(?:open|launch|start|show me|go to|look up|search for|search|find|play)\s+"#,options:[.regularExpression,.caseInsensitive]) else { return nil }
        let action = s[verb].lowercased().trimmingCharacters(in:.whitespaces)
        s = String(s[verb.upperBound...]).trimmingCharacters(in:trim)
        let beforeRecipient = s
        strip(#"\s+(?:for me|please|(?:in|on|using|with) (?:my |the )?(?:browser|safari|(?:google )?chrome))$"#)
        let search = action.hasPrefix("search") || action == "look up" || action == "find"
        if !search {
            // Do not reinterpret a declined URL as a title or strip its
            // quotes or a conflicting destination in this fallback parser.
            if s.contains("."), s.split(separator:" ").contains(where:{ part in
                let candidate = String(part).trimmingCharacters(in:CharacterSet(charactersIn:"\"“”"))
                return directAddress(candidate) != nil
            }) {
                guard directAddress(s) != nil, !(prefixedBrowser && s != beforeRecipient) else {return nil}
            }
            if s.first=="\"" || s.first=="“" {s=s.trimmingCharacters(in:CharacterSet(charactersIn:"\"“”"))}
            guard !s.lowercased().contains(" and then "),
                  s.lowercased().range(of:#"\band (?:open|launch|go to|start|visit)\b"#,options:.regularExpression) == nil else {return nil}
        }
        guard !s.isEmpty else {return nil}
        let launch = ["open","start","launch"].contains(action)
        if launch {
            strip(#"^(?:up for me |up |me )"#)
            strip(#"(?:[ ,]+(?:on (?:my |this |the )?(?:mac|macbook|computer|desktop|screen)|for me|please|right now|using spotlight|through spotlight))+$"#)
            if s.range(of:#"^(?:(?:my|the|a|apple['’]s) )?(?:photo[ -]?booth|web[ -]?cam|camera)(?: app(?:lication)?)?$"#,options:[.regularExpression,.caseInsensitive]) != nil {
                return .app("Photo Booth")
            }
        }
        let target = s.lowercased()
        guard !looksLikeFile(target) else {return nil}
        if action != "find", ["youtube","you tube","youtube.com"].contains(target) {
            return .website(URL(string:"https://www.youtube.com/")!)
        }
        if !search, let url = directAddress(s) {
            return .website(url)
        }
        guard !s.contains("://"), !s.contains("@"), !s.contains("\\") else { return nil }
        let onVideo = target.range(of:#"\byou\s?tube\b"#,options:.regularExpression) != nil
        let videoSuffix = #"\s+(?:on|from|in|using)\s+you\s?tube(?:\.com)?$"#
        if search {
            let original = s
            // "Search Google Drive for payroll" targets Drive. Only a
            // provider immediately followed by "for" owns a scoped query.
            let sourceWords=target.split(separator:" ")
            if action=="search",let separator=sourceWords.firstIndex(of:"for"),
               !target.hasPrefix("“"),!target.hasPrefix("\""),
               !["google","the web","youtube","you tube","youtube.com"].contains(sourceWords[..<separator].joined(separator:" ")) {
                return nil
            }
            if action=="search" {strip(#"^(?:the web |google )(?:for )?"#)}
            strip(#"\s+on google$"#)
            let explicit = s != original
            // Find belongs to the current responder unless a provider is
            // explicit. A provider name inside a literal is just query text.
            if !explicit && onVideo && s.first != "\"" && s.first != "“" {
                if action != "find" {strip(#"^you\s?tube(?:\.com)? (?:for )?"#)}
                strip(videoSuffix)
                guard s != original, let query = searchSubject(s) else {return nil}
                return .youtube(query,play:false)
            }
            guard explicit || action != "find",
                  let query = searchSubject(s,bareSearch:!explicit && action=="search") else {return nil}
            return .search(query)
        }
        let song = target.range(of:#"\b(?:music|song|track|video|by)\b"#,options:.regularExpression) != nil
        if onVideo || (action == "play" && song) {
            let lookup = target.contains("and search") || target.contains("and find")
            strip(#"^(?:up |the |a )?you\s?tube(?:\.com)?\s*(?:and\s+)?(?:(?:search|find|play) )?(?:for )?"#)
            strip(#"^(?:(?:the |a )?(?:official )?(?:music )?(?:video|song|track) (?:for |called |of )?)"#)
            strip(videoSuffix)
            if lookup {
                guard let query = searchSubject(s) else {return nil}
                return .youtube(query,play:false)
            }
            guard !s.isEmpty else { return nil }
            let play = action == "play" || target.contains("and play ") ||
                (action == "open" && song && !target.hasPrefix("youtube "))
            return .youtube(s,play:play)
        }
        guard ["open","launch","start","go to"].contains(action) else { return nil }
        strip(#"^(?:the app |the application |the )"#)
        strip(#"\s+(?:app|application|website|site|homepage)$"#)
        let sites = ["google":"www.google.com","gmail":"mail.google.com","google maps":"maps.google.com",
                     "google drive":"drive.google.com","google docs":"docs.google.com","wikipedia":"www.wikipedia.org"]
        if let host = sites[s.lowercased()], let link = URL(string:"https://" + host + "/") { return .website(link) }
        // Unhandled tab requests (including counts and extra steps) need
        // browser context. Never pass them on as a possible app name.
        let words=s.lowercased().split(whereSeparator:{!$0.isLetter && !$0.isNumber})
        if let tab=words.firstIndex(where:{$0=="tab" || $0=="tabs"}) {
            let qualifiers:Set<Substring>=["a","new","another","blank","private","incognito","browser"]
            let continuations:Set<Substring>=["in","on","for","with","and","then","to"]
            if tab==words.count-1 || !qualifiers.isDisjoint(with:words[..<tab]) ||
                continuations.contains(words[tab+1]) {return nil}
        }
        guard (1...70).contains(s.count), s.range(of:#"^[\p{L}\p{N} +()\-]+$"#,options:.regularExpression) != nil else { return nil }
        return .app(s)
    }

    private static func looksLikeFile(_ target:String) -> Bool {
        target.trimmingCharacters(in:CharacterSet(charactersIn:"\"“”")).range(
            of:#"\.(?:pdf|jpe?g|docx?|pptx?|xlsx?|mp4|mov|png|txt|zip|dmg|csv|md|swift)$"#,
            options:[.regularExpression,.caseInsensitive]) != nil
    }

    /// Accept one subject. Whole quoted queries preserve literal connectors.
    /// An ambiguous clause or a local scope belongs to the contextual path.
    public static func searchSubject(_ text:String,bareSearch:Bool = false) -> String? {
        guard !text.isEmpty,text.count<360,!looksLikeFile(text),!text.contains(where:\.isNewline),
              !text.contains("://"),!text.contains("@"),!text.contains("\\"),LogRedactor.clean(text)==text else {return nil}
        let quotes="\"“”"
        if text.contains(where:quotes.contains) {
            guard text.count>2,
                  (text.first=="\"" && text.last=="\"") || (text.first=="“" && text.last=="”") else {return nil}
            let literal=text.dropFirst().dropLast()
            guard !literal.contains(where:quotes.contains),literal.contains(where:{!$0.isWhitespace}) else {return nil}
            return String(literal)
        }
        guard !text.contains(where:{",;!?".contains($0)}),!text.contains(". ") else {return nil}
        let words = text.lowercased().split(whereSeparator:{!$0.isLetter && !$0.isNumber})
        let connectors:Set<Substring> = ["and","or","then","also","before","after","without","instead","but","if"]
        let references:Set<Substring> = ["my","our","this","that","these","those"]
        let scope:Set<Substring> = ["on","in","inside","within","from"]
        let localScope:Set<Substring> = ["notes","mail","finder","messages","calendar","files","safari","chrome",
            "firefox","edge","brave","chromium","slack","photos","pages","numbers","preview","textedit","sheets",
            "background","clipboard","selection","profile","tab","window","browser","document","folder","history",
            "screen","desktop","inbox","drive","outlook","gmail","downloads","keychain"]
        guard let first=words.first,connectors.isDisjoint(with:words),references.isDisjoint(with:words),
              !scope.contains(first),first != "it",
              !words.starts(with:["the","selected"]),!words.starts(with:["the","current"]),
              !words.contains("clipboard"),!words.contains("there"),!words.contains("while") else {return nil}
        // "Search X for Y" scopes the search to X. "Search for X" already
        // consumed the preposition in the verb, so X may contain another "for".
        if bareSearch && (first=="the" || words.contains("for")) {return nil}
        for (word,next) in zip(words,words.dropFirst()) where scope.contains(word) {
            if ["the","a","an","another","new","current","same","apple","microsoft","google"].contains(next) ||
                localScope.contains(next) {return nil}
        }
        return text
    }

    /// A named destination is resolved only after a direct user request.
    /// An explicitly local application or path must never become a web search.
    public static func permitsWebLookup(_ name:String,request:String) -> Bool {
        guard name.count <= 55, name.split(separator:" ").count <= 5,
              name.range(of:#"^[\p{L}][\p{L}\p{N} -]*$"#,options:.regularExpression) != nil,
              request.range(of:#"(?i)\b(?:application|app|installed|local|on my mac|launch|start|photo[ -]?booth|web[ -]?cam|camera|profile|account|spotlight)\b"#,options:.regularExpression) == nil
        else { return false }
        return true
    }

    /// A model may suggest only a bare, name-matched public origin. It
    /// cannot pass a path, action, arbitrary subdomain or a full URL.
    public static func publicHomepage(_ suggestion:String, name:String) -> URL? {
        var host = suggestion.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let label = name.lowercased().filter { !$0.isWhitespace && $0 != "-" }
        guard label.count >= 2, host.count <= 120, !host.contains(".."),
              host.range(of:#"^[a-z0-9][a-z0-9-]*\.(?:(?:co|com)\.)?(?:com|org|net|edu|gov|in|co|io|ai|uk|de|fr|ca|jp|au|us|it|es|br|app|dev)$"#,options:.regularExpression) != nil,
              host.split(separator:".").first?.filter({ $0 != "-" }) == label,
              !host.hasPrefix("xn--"), !host.contains("-.") else { return nil }
        return safeLink("https://" + host + "/")
    }

    /// A single literal website from a user request. A bare filename can
    /// resemble a valid domain. Leave it for the contextual path.
    public static func directAddress(_ raw:String) -> URL? {
        guard !looksLikeFile(raw),!raw.contains(where:{$0.isWhitespace || "\"“”<>\u{60}{}|^".contains($0)}),
              raw.unicodeScalars.allSatisfy({!CharacterSet.controlCharacters.contains($0)}),
              let url=safeLink(raw),let host=url.host,host.utf8.count<=253 else {return nil}
        let labels=host.lowercased().split(separator:".")
        guard let suffix=labels.last.map(String.init),
              !["local","localdomain","localhost","test","invalid","lan","internal"].contains(suffix),
              labels.allSatisfy({$0.count<=63 && $0.first != "-" && $0.last != "-"}) else {return nil}
        if !raw.lowercased().hasPrefix("https://"),
           (["app","csv","dmg","doc","docx","exe","gif","heic","heif","webp","tiff","wav","m4a","pages","numbers","key","html","jpeg","jpg","json","log","md","mov",
            "mp3","mp4","pdf","png","ppt","pptx","py","rtf","sh","svg","swift","txt","xls","xlsx","zip"].contains(suffix)
            || (labels.count >= 3 && ["com","org","net","io"].contains(labels.first) && raw==host)) {
            return nil
        }
        return url
    }

    public static func safeLink(_ raw:String) -> URL? {
        guard raw.utf8.count <= 2048,!raw.contains(where:\.isWhitespace),!raw.contains("\\") else { return nil }
        let label = raw.lowercased().hasPrefix("https://") ? raw : "https://" + raw
        guard let parts = URLComponents(string:label),parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host, host.range(of:#"^(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,24}$"#,options:.regularExpression) != nil,
              !host.lowercased().hasSuffix(".local") else { return nil }
        return parts.url
    }

    public static func searchURL(_ query:String,video:Bool) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = video ? "www.youtube.com" : "www.google.com"
        parts.path = video ? "/results" : "/search"
        parts.queryItems = [URLQueryItem(name:video ? "search_query" : "q",value:query)]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B")
        return parts.url!
    }
}
