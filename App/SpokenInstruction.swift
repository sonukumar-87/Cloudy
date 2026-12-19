import Foundation
import AssistantControl
import AssistantCore

/// This is session control, never desktop routing. Keep the actual request
/// intact for the screen agent. Only a final caption can commit an intent.
struct SpokenInstruction {
    enum Plan:Equatable {
        case ordinary, later(String), clarify, replace, cancel, clear, end, pause, resume
        case pace(TaskPace)
    }
    let raw:String
    let body:[String]
    let addressed:Bool
    let correction:Bool
    let immediate:Bool
    private let ranges:[Range<String.Index>]

    init(_ text:String) {
        raw = text
        let pieces = text.split { !$0.isLetter && !$0.isNumber }
        let all = pieces.map{ $0.lowercased() }
        var i = 0
        var named = false, replacing = false, urgent = false
        func take(_ phrase:[String]) -> Bool {
            guard all[i...].starts(with:phrase) else {return false}
            i += phrase.count
            return true
        }
        // Apple Dictation can split on punctuation or restart a phrase.
        while i < all.count {
            if take(["cloudy"]) {named = true}
            else if take(["instead","of"]) {i -= 2; break}
            else if take(["instead"]) || take(["actually"]) || take(["on","second","thought"]) ||
                     take(["you","know","what"]) || take(["change","of","plans"]) {replacing = true}
            else if take(["right","now"]) || take(["now"]) {urgent = true}
            else if take(["please"]) || take(["hey"]) || take(["hi"]) || take(["okay"]) ||
                    take(["ok"]) || take(["uh"]) || take(["um"]) || take(["so"]) ||
                    take(["just"]) || take(["can","you"]) || take(["could","you"]) ||
                    take(["would","you"]) || take(["will","you"]) || take(["i","want","you","to"]) ||
                    take(["i","need","you","to"]) || take(["go","ahead","and"]) {continue}
            else if i+1 < all.count, all[i] == all[i+1] {i += 1}
            else {break}
        }
        addressed = named
        correction = replacing
        immediate = urgent
        var end = all.count
        while end > i && ["please","thanks"].contains(all[end-1]) {end -= 1}
        body = Array(all[i..<end])
        ranges = pieces[i..<end].map { $0.startIndex..<$0.endIndex }
    }
    private var phrase:String {body.joined(separator:" ")}

    /// Use the same spoken preface as the voice policy. Never flatten a
    /// quotation, an app name with punctuation, or another sentence into
    /// an action. The normal complete command parser must still agree.
    var standaloneLaunch:String? {
        guard raw.count<=140,!raw.contains(where:\.isNewline),
              !reported,plan == .ordinary || plan == .replace,
              let first=ranges.first, let last=ranges.last,
              let head=body.first,["open","launch","start","make","create","new"].contains(head),
              raw.allSatisfy({$0.isLetter || $0.isNumber || $0==" " || ",.?!".contains($0)}) else {return nil}
        let middle=String(raw[first.lowerBound..<last.upperBound])
        guard middle.allSatisfy({$0.isLetter || $0.isNumber || $0==" "}),middle != raw else {return nil}
        return middle
    }
    /// Only for a stop/cancel turn. Keep an explicit destination even if
    /// it is unknown, so it can never fall back to the most recent job.
    var cancellationApp:String? {
        var words=body.drop(while:{["no","and","but"].contains($0)})
        guard let verb=words.first,verb=="cancel" || verb=="stop" else {return nil}
        words=words.dropFirst()
        if words.last=="now" {words=words.dropLast()}
        if words.first=="the" {words=words.dropFirst()}
        let tasks=["task","job","agent"]
        if let first=words.first,tasks.contains(first) {words=words.dropFirst()}
        else if let last=words.last,tasks.contains(last) {words=words.dropLast()}
        guard !words.isEmpty else {return nil}
        if words.count==1,let first=words.first,
           ["it","that","this","current","playing","working","talking","speaking"].contains(first) {return nil}
        if let first=words.first,["in","on","for"].contains(first) {words=words.dropFirst()}
        // Quoted content is not evidence of an app address.
        guard SpeechPhrase.quotedRanges(raw).isEmpty else {return ""}
        return words.joined(separator:" ")
    }
    /// A cancellation rationale can be the second half of a redirection.
    /// Only consider the named, abandoned activity. A bare Stop always wins.
    var declinedActivity:String? {
        for lead in [["i","don","t","want","to"],["i","do","not","want","to"],
                     ["i","dont","want","to"],["i","no","longer","want","to"]] {
            if body.starts(with:lead),let verb=body.dropFirst(lead.count).first,
               !["do","keep","continue","go","use","have"].contains(verb) {return verb}
        }
        return nil
    }
    var reported:Bool {
        let speech = body.drop(while:{["and","but","then","so"].contains($0)})
        // "I asked you to ..." may be the owner correcting Cloudy. Keep it
        // eligible for the local audience check, never a report about others.
        if speech.starts(with:["i","asked","you"]) || speech.starts(with:["i","told","you"]) ||
           speech.starts(with:["i","was","telling","you"]) {return false}
        let leads = [["i","told"],["i","asked"],["i","said"],["i","was","telling"],["he","said"],
                     ["she","said"],["they","said"],["we","said"],["i","was","talking"],
                     ["did","you","tell"],["did","you","ask"],["what","did","he"],["what","did","she"],
                     ["do","you","want"],["you","should"],["we","should"],["tell","him"],["tell","her"],
                     ["tell","them"],["let","him"],["let","her"],["are","you","coming"],["are","you","going"]]
        if leads.contains(where:{speech.starts(with:$0)}) {return true}
        if speech.count < body.count,let first = speech.first,["he","she","we","they"].contains(first) {return true}
        return false
    }
    /// Independent of the action vocabulary. A speaker often describes a
    /// problem first and only then asks for help. Preserve the entire turn
    /// for the agent, including the setup, constraints and any corrections.
    var requestClauses:[String] {
        guard !body.isEmpty,!reported else {return []}
        let terms=SpeechPhrase.terms(raw)
        var candidates=[String]()
        for index in terms.indices {
            let tail=terms[index...]
            let lead=terms[index]
            let before=terms[..<index].suffix(7)
            let asks=lead=="please" || lead=="cloudy" ||
                (["can","could","would","will"].contains(lead) && tail.dropFirst().first=="you") ||
                (lead=="i" && ["want","need","asked","told"].contains(tail.dropFirst().first ?? "") &&
                 tail.dropFirst(2).starts(with:["you","to"]))
            guard asks,tail.count>1 else {continue}
            let reported=before.contains(where:{["said","asked","told","says","wondered","quoted"].contains($0)})
            if reported {continue}
            candidates.append(tail.prefix(26).joined(separator:" "))
        }
        // Include a later imperative even when Dictation omits punctuation.
        // This only proposes a clause to the local audience classifier.
        if terms.count>=6 {
            for i in terms.indices where Self.imperatives.contains(terms[i]) && i+1<terms.count {
                let prior=terms[..<i].suffix(6)
                if prior.contains(where:{["said","asked","told","says","tells","should","would","usually","could","will","often","always","never"].contains($0)}) {continue}
                if let prev=prior.last,["i","you","he","she","they","we","to","don","not","t"].contains(prev) {continue}
                candidates.append(terms[i...].prefix(22).joined(separator:" "))
            }
        }
        return Array(candidates.suffix(5))
    }
    private static let imperatives:Set<String> = [
        "open","launch","start","wait","close","quit","exit","stop","cancel","go","switch","new","next","previous",
        "back","scroll","move","click","press","focus","search","find","show","check","read","add","create","make",
        "draw","sketch","illustrate","label","write","type","dictate","transcribe","compose","draft","put","copy","paste","cut","save","undo","redo","again","do","run","continue",
        "resume","play","pause","explain","tell","help","compare","summarize","summarise","review","edit","translate","describe","set",
        "turn","take","look","use","bring","select","highlight","clear","erase","send","delete","remove","change",
        "fill","drag","give","repeat","navigate","list","expand","minimize","minimise","maximize","maximise","resize",
        "show","hide","finish","choose","pick","try","keep","switch","retry","draw","organize","organise","plan",
        "pull","return","refresh","reload","solve","watch","score","track","calculate","locate","prepare","sort","build",
        "mark","fix","adjust","reduce","increase","connect","skip","download","mute","unmute","pin","pinch","zoom",
        "answer","win","faster","slower","speed","slow","hurry","hold","replace","arrange","split","browse","print",
        "annotate","underline","format","bold","italicize","italicise","align","center","centre","indent","outline",
        "circle","point","mark","sketch","illustrate","shade","color","colour","rotate","crop","pinpoint","activate"
    ]
    private static let questions:Set<String> = ["what","when","where","which","why","who","how","is","are","does","have"]
    /// A fronted location ("In this window, ...") belongs to the instruction.
    /// Leave the entire request intact, including the app and all targets.
    /// Don't turn reported speech into an imperative by skipping the speaker.
    private var followsLocation:Bool {
        guard ["in","on","inside","within","under","above","below","beside"].contains(body.first ?? "") else {return false}
        for word in body.dropFirst().prefix(10) {
            if ["i","we","he","she","they","told","said","asked","was","were","is","are","should","will","says"].contains(word) {return false}
            if Self.imperatives.contains(word) {return true}
        }
        return false
    }
    /// A new foreground request can interrupt an established activity. Its
    /// destination is still resolved by the ordinary task execution path.
    var changesForeground:Bool {
        guard plan == .ordinary else {return false}
        return ["open","switch","launch","activate"].contains(body.first ?? "") ||
            body.starts(with:["go","to"]) || body.starts(with:["bring","up"]) ||
            body.starts(with:["take","me","to"]) || body.starts(with:["new","tab"])
    }
    private func suffix(after n:Int) -> String {
        guard ranges.indices.contains(n) else {return ""}
        return String(raw[ranges[n].lowerBound...])
    }
    /// Only strip a leading scheduling clause. A date or the word “after”
    /// inside content to be written must never change execution order.
    private var deferred:String? {
        var i = body.first == "and" ? 1 : 0
        if body.indices.contains(i), body[i] == "then" { return suffix(after:i+1) }
        guard body.indices.contains(i),["after","once","when","later"].contains(body[i]) else {return nil}
        if body[i] == "later" { return suffix(after:i+1) }
        let isAfter = body[i] == "after"
        i += 1
        guard i < body.count else {return isAfter ? "" : nil}
        if !isAfter && !body[i...].prefix(9).contains(where:{["done","finished","finish","complete","completed","over","ends","end"].contains($0)}) {return nil}
        // "After this", "when you're done", "after you finish the match".
        // If no task follows yet, retain the unfinished scheduling clause.
        for n in i..<min(i+14,body.count) {
            if ["finish","complete","end","play","win","close"].contains(body[n]) &&
                (n == i || ["you","we","i"].contains(body[n-1])) { continue }
            if Self.imperatives.contains(body[n]) || ["what","how","where"].contains(body[n]) {
                return suffix(after:n)
            }
        }
        return ""
    }
    // Window references can occur anywhere in a full request. Preserve token
    // boundaries so quoted content cannot supply or join parts of an address.
    private var locationWords:[String] {
        let quotes=SpeechPhrase.quotedRanges(raw)
        let punctuation=CharacterSet(charactersIn:",.!?;:")
        return raw.split(whereSeparator:\.isWhitespace).map {
            quotes.contains($0.startIndex) ? "" : $0.lowercased().trimmingCharacters(in:punctuation)
        }
    }
    /// A standalone action such as closing a tab in a named app can
    /// start another window job. Keep corrections and compound redirects
    /// on the current task's path. The resolver still has to bind the app.
    var independentlyAddressed:Bool {
        guard !reported,!correction,body.first != "no",declinedActivity==nil else {return false}
        let words=locationWords
        guard !words.contains(where:{["instead","then","it","that","there","same"].contains($0)}),
              !words.dropFirst().contains("and") else {return false}
        return words.indices.contains { i in
            guard ["in","inside","on"].contains(words[i]) else {return false}
            let tail=words.dropFirst(i+1)
            guard let first=tail.first,!first.isEmpty else {return false}
            return first != "background" && !tail.starts(with:["the","background"])
        }
    }
    var followsWindow:Bool {
        // “Now” changes scheduling. Explicit stops and replacements still win.
        let intent=plan(immediate:false)
        if intent == .clarify {return true}
        guard intent == .ordinary,!reported,
              !["type","dictate","transcribe","write"].contains(body.first) else {return false}
        let words=locationWords
        for i in words.indices {
            var tail=words[(i+1)...]
            if words[i]=="there" {
                if tail.last=="please" {tail=tail.dropLast()}
                if tail.isEmpty || tail.elementsEqual(["for","me"]) || ["and","then"].contains(tail.first) {return true}
            }
            guard ["in","on","inside","within"].contains(words[i]) else {continue}
            if tail.first=="that" {tail=tail.dropFirst()}
            else if tail.starts(with:["the","same"]) {tail=tail.dropFirst(2)}
            else {continue}
            if ["tab","window","app"].contains(tail.first) {return true}
        }
        return false
    }
    /// A conjunction by itself can modify the current task. A second
    /// standalone imperative can run alongside an unpinned window job.
    var parallelRequest:String? {
        guard !reported,!correction,!body.isEmpty else {return nil}
        let i=body.prefix(while:{["and","also"].contains($0)}).count
        guard i>0 || immediate, i<body.count else {return nil}
        let words=suffix(after:i)
        let next=SpokenInstruction(words)
        guard next.direct, next.plan == .ordinary, !SpeechPhrase.unfinished(words) else {return nil}
        let quotes=SpeechPhrase.quotedRanges(words)
        for j in next.body.indices where ["it","that","this","there","same","instead"].contains(next.body[j]) {
            if !quotes.contains(next.ranges[j].lowerBound) {return nil}
        }
        return words
    }
    private var pace: TaskPace? {
        let fillers:Set<String> = ["a","bit","little","much","more","even","lot","very","really","way","slightly","please","now","it","that","this","the","task","things","move","play","do","work","go","get","be","make","try","to","as","possible","your","pace","speed","up","down","quickly","slowly","fast","normal","back","at","regular","faster","quicker","slower","slow","hurry","can","you","asap"]
        guard !body.isEmpty,body.allSatisfy(fillers.contains) else {return nil}
        if body.contains("normal") || body.contains("regular") {return .normal}
        if body.contains("slower") || body.contains("slowly") || body.starts(with:["slow","down"]) ||
            (body.contains("speed") && body.contains("down")) {return .slower}
        if body.contains(where:{["faster","quicker","hurry","quickly"].contains($0)}) ||
            (body.contains("speed") && body.contains("up")) || (body.contains("fast") && body.contains("go")) {return .faster}
        return nil
    }
    var plan:Plan {plan(immediate:immediate)}
    private func plan(immediate:Bool)->Plan {
        guard let head = body.first else {return .ordinary}
        if let next = deferred {return .later(next)}
        switch phrase {
        case "stop listening","end voice","hang up","turn off the microphone","turn off the mic":return .end
        case "stop everything","cancel everything","cancel all","cancel all tasks","clear the queue":return .clear
        case "stop","stop it","stop now","stop that","stop this","stop the task","stop the current task","cancel",
             "cancel that","cancel this","cancel it","cancel the task","never mind","nevermind","forget it","forget that",
             "no stop","no cancel","i m done","that s enough","enough":return .cancel
        case "pause","pause that","pause it","pause the task","hold on","wait","wait a second","wait a moment":return .pause
        case "resume","resume task","resume the task","continue","continue task","continue the task","keep going","carry on":return .resume
        default:break
        }
        if let pace {return .pace(pace)}
        // A leading pause cue can introduce a constraint on work already
        // in progress. Keep the full caption. A bare pause was handled above,
        // and instructions to wait for something are still ordinary requests.
        let preface = head == "wait" ? 1 : body.starts(with:["hold","on"]) ? 2 : 0
        if preface > 0 {
            let rest = body.dropFirst(preface).drop(while:{["please","just","no","actually"].contains($0)})
            if let first=rest.first,
               ["keep","only","without","never","except","don"].contains(first) ||
               rest.starts(with:["do","not"]) || rest.starts(with:["i","mean"]) ||
               rest.starts(with:["make","sure"]) {return .clarify}
        }
        var action = body[...]
        while let h = action.first,["no","and","but","please","just","now","actually"].contains(h) {action = action.dropFirst()}
        if action.starts(with:["don","t"]) || action.starts(with:["do","not"]) || action.starts(with:["never"]) {return .clarify}
        let abandoning = action.starts(with:["i","don","t","want","to"]) ||
            action.starts(with:["i","do","not","want","to"]) || action.starts(with:["i","no","longer","want"]) ||
            action.starts(with:["i","dont","want","to"])
        let quitting = ["cancel","stop","forget","abandon","skip","quit","exit","close","dismiss"].contains(action.first ?? "")
            || action.starts(with:["shut","it"]) || action.starts(with:["shut","this"]) || action.starts(with:["shut","the","app"])
        if abandoning || quitting {
            if abandoning || ["cancel","stop","abandon","forget"].contains(action.first ?? "") {
                // A list of names without a second command still needs
                // an exact match. It cannot replace the newest window.
                if ["cancel","stop"].contains(action.first ?? ""),
                   let join=action.firstIndex(of:"and"),join>action.startIndex+1,
                   !action[(join+1)...].contains(where:Self.imperatives.contains),
                   !action.contains("then"),!action.contains("instead") {return .cancel}
                let second = action.dropFirst().contains(where:{["close","quit","exit","open","launch","switch","instead","and","then"].contains($0)})
                if !second {return .cancel}
            }
            return .replace
        }
        if body.starts(with:["instead","of"]) || body.last == "instead" ||
           ((correction || immediate || head == "no") && Self.imperatives.contains(action.first ?? "")) {
            return .replace
        }
        if SpeechPhrase.continuation(raw) || ["also","keep","continue","don","without","only"].contains(head) {return .clarify}
        return .ordinary
    }
    /// Partial words may freeze a pending action but can never start one.
    var holdDuringSpeech:Bool {
        switch plan {
        case .replace,.cancel,.clear,.end,.pause,.clarify:return true
        case .ordinary:return correction || ["no","instead","actually","wait"].contains(body.first ?? "")
        case .later,.pace,.resume:return false
        }
    }
    /// A whole, spoken check-in. Never lift a question out of a quoted
    /// passage, dictation or a second instruction after the greeting.
    var microphoneCheck:Bool {
        guard raw.utf8.count<=100,!raw.contains(where:\.isNewline),
              !reported,!correction,!immediate,SpeechPhrase.quotedRanges(raw).isEmpty else {return false}
        var tokens=SpeechPhrase.terms(raw)
        guard tokens.count<=10 else {return false}
        while let first=tokens.first,["hi","hello","hey","cloudy","ok","okay","please","uh","um"].contains(first) {
            tokens.removeFirst()
        }
        if tokens.last=="now" {tokens.removeLast()}
        return [["can","you","hear","me"],["are","you","able","to","hear","me"],
                ["can","you","hear","me","clearly"],["are","you","listening"]].contains(tokens)
    }
    var direct: Bool {
        guard let head = body.first else {return false}
        if addressed || microphoneCheck {return true}
        // Speech reported to someone else is not a command addressed to us.
        guard !reported else {return false}
        switch plan {
        case .ordinary:
            if head == "visit", BrowserDestination.parse(raw) != nil {return true}
            if Self.imperatives.contains(head) || followsLocation {return true}
            if Self.questions.contains(head) {return body.count>1}
            if head == "am" {return body.count>2 && body[1]=="i"}
            if body.starts(with:["i","want"]) || body.starts(with:["i","need"]) ||
                body.starts(with:["let","s"]) || body.starts(with:["let","us"]) {return true}
            if ["can","could","would","will"].contains(head) {return body.count == 1 || body.dropFirst().first == "you"}
            // A complete native command can start with a noun ("Page down").
            // Reuse the exact parser without resolving or activating an app.
            if let request=NativeShortcut.request(raw),
               request.app.map({request.action.supports($0)}) ?? true {return true}
            return raw.unicodeScalars.contains { $0.value > 0x02ff && CharacterSet.letters.contains($0) }
        case .clarify: return body.count>1
        default: return true
        }
    }
}
