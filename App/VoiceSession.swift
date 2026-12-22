import AssistantCore
import Foundation
import os

/// Keep recognition data in memory. Only fixed event names, a local sequence
/// number and a timestamp may enter the performance log.
enum VoiceTimeline {
    enum Event:String { case listening, ready, speechStart, speechEnd, captionBoundary, finalText, taskStart, stopped, rejected }
    private static let log = Logger(subsystem:"local.desktopassistant.app",category:"VoiceTiming")
    static func mark(_ event:Event,_ turn:Int = 0) {
        let ms = Int64(Date().timeIntervalSince1970*1000)
        MicTrace.shared.timeline(event,turn:turn)
        log.info("event=\(event.rawValue,privacy:.public) turn=\(turn,privacy:.public) utc_ms=\(ms,privacy:.public)")
    }
}

/// Deliberately independent of command routing. Require an address or an
/// imperative/question in unaddressed speech. Never execute partial text.
enum SpeechPhrase {
    /// Keep a short answer distinct from a new request after a pause.
    static func shortAnswer(_ words:String)->Bool {
        let tokens=terms(words)
        guard (1...7).contains(tokens.count) else {return false}
        let narration:Set<String>=["i","we","he","she","they","you","told","said","asked","was","were",
                                   "are","is","did","can","could","would","going","went","thanks","okay"]
        guard !tokens.contains(where:narration.contains) else {return false}
        return !SpokenInstruction(words).direct || ["on","the","in","to","with"].contains(tokens[0])
    }
    /// Only a pending question can own a longer identifying reply. Keep
    /// reported speech and unrelated conversation out of that context.
    static func identifiesChoice(_ text:String) -> Bool {
        if shortAnswer(text) {return true}
        let words=terms(text)
        guard (3...28).contains(words.count),!SpokenInstruction(text).reported else {return false}
        let replies=[["i","mean"],["i","meant"],["the","one"],["the","other","one"],
                     ["the","first","one"],["the","second","one"],["the","third","one"],
                     ["the","last","one"]]
        return replies.contains { words.starts(with:$0) && words.count>$0.count }
    }
    static func terms(_ text:String)->[String] {
        text.lowercased().split{!$0.isLetter && !$0.isNumber}.map(String.init)
    }
    private static let openPhrases = [
        ["could","you"],["can","you"],["would","you"],["i","want"],["i","need"],["i","mean"],
        ["i","was"],["and","please"],["i","want","you"],["i","need","you"],["you","know","what"],
        ["change","of","plans"],["on","second","thought"],["actually"]
    ]
    fileprivate static func dictation(_ body:[String])->Bool {
        ["type","write","dictate","transcribe","compose","draft"].contains(body.first ?? "")
    }
    // A decoder split right after "type" must not turn its object into
    // a control. A fresh address, correction or deliberate gap wins.
    static func literalControl(after prefix:String,tail:SpokenInstruction,gap:Int)->Bool {
        guard gap<LiveSpeechGate.pauseSamples,!tail.addressed,!tail.immediate,!tail.correction else {return false}
        let body=SpokenInstruction(prefix).body
        guard dictation(body) else {return false}
        let text=tail.raw.trimmingCharacters(in:.whitespacesAndNewlines)
        if text.hasPrefix("“") || text.hasPrefix("\"") || text.hasPrefix("‘") ||
            prefix.hasSuffix("“") || prefix.hasSuffix("‘") {return true}
        let content=body.dropFirst()
        if content.elementsEqual(["the","word"]) || content.elementsEqual(["the","words"]) ||
            content.last == "quote" {return true}
        return content.isEmpty && tail.body.last != "now" && tail.body.first != "no"
    }
    // A quote may span multiple final segments. Treat an apostrophe inside
    // a word as a letter separator, not as the beginning of another turn.
    private enum QuoteEnd {case open,closed,other}
    static func quotedRanges(_ text:String)->RangeSet<String.Index> {
        var quoted=RangeSet<String.Index>()
        _=quoteEnd(text) {quoted.insert(contentsOf:$0)}
        return quoted
    }
    private static func quoteEnd(_ text:String,onQuote:((Range<String.Index>)->Void)?=nil)->QuoteEnd {
        var opening=text.startIndex
        var closing:Character?
        var previous:Character?
        var closed=false
        for i in text.indices {
            let ch=text[i]
            defer {previous=ch}
            let wordBefore=previous?.isLetter==true || previous?.isNumber==true
            if let match=closing {
                guard ch==match else {continue}
                if (ch=="'" || ch=="’"),wordBefore {
                    let j=text.index(after:i)
                    if j != text.endIndex && text[j].isLetter {continue}
                }
                onQuote?(opening..<text.index(after:i))
                closing=nil;closed=true
            } else if !wordBefore && (ch=="“" || ch=="‘" || ch=="\"" || ch=="'") {
                if ch=="'" {
                    // Decades such as '90s use an apostrophe, not a quotation.
                    let suffix=text[text.index(after:i)...].prefix(3)
                    if suffix.count==3 && suffix.prefix(2).allSatisfy(\.isNumber) && suffix.last?.lowercased()=="s" {
                        closed=false
                        continue
                    }
                }
                opening=i
                closing=ch=="“" ? "”" : ch=="‘" ? "’" : ch
                closed=false
            } else if !ch.isWhitespace && !".,!?…。！？".contains(ch) {
                closed=false
            }
        }
        if closing != nil {
            onQuote?(opening..<text.endIndex)
            return .open
        }
        return closed ? .closed:.other
    }
    static func unfinished(_ text:String)->Bool {
        let tokens = terms(text)
        guard let end = tokens.last else {return false}
        switch quoteEnd(text) {
        case .open:return true
        case .closed:return false
        case .other:break
        }
        // A complete URL ending in /A or /of is not an unfinished phrase.
        if text.contains("."), BrowserDestination.parse(text) != nil {return false}
        // A word or letter named as the literal target can itself be an
        // article or connector, even when ASR supplies no quotation marks.
        if tokens.count>=4,["word","letter","character"].contains(tokens[tokens.count-2]) {
            let body=SpokenInstruction(text).body
            if dictation(body),body.count==4,body[1]=="the" {return false}
        }
        if end=="a",let prior=tokens.dropLast().last {
            // Recognizers often lowercase labels and shortcuts. A bare verb
            // is less conclusive: "select a" may still be waiting for a noun.
            if ["column","row","cell","letter","key","option","choice","command","cmd","control","ctrl","shift","alt"].contains(prior) {
                return false
            }
            if ["press","hit","tap","hold","type","select","choose"].contains(prior),
               text.split(whereSeparator:{!$0.isLetter && !$0.isNumber}).last=="A" {return false}
        }
        // Hold dangling grammar, never route to an app or guess a target.
        if ["and","then","or","but","because","with","using","into","from","for","to","of","my","the","a","an","some","um","uh"].contains(end) {return true}
        if openPhrases.contains(where:{tokens.suffix($0.count).elementsEqual($0)}),
           !dictation(SpokenInstruction(text).body) {return true}
        let body = tokens.drop(while:{["hey","cloudy","please","can","you","could","would","now"].contains($0)})
        // A target can arrive in the next final. Keep dictated content
        // such as "type click on" distinct from a command prefix.
        if end == "click" || tokens.suffix(2).elementsEqual(["click","on"]) {
            let command=SpokenInstruction(text).body
            if command == ["click"] || command == ["click","on"] {return true}
        }
        let waitingForObject = ["use","open","launch","click","select","find","type","write","dictate","transcribe","compose","draft","draw","make","search","switch","show","tell"].contains(end)
        let afterJoin = tokens.count>=2 && ["and","then","also","just","please","you","now"].contains(tokens[tokens.count-2])
        return body.isEmpty || ((body.count==1 || afterJoin) && waitingForObject)
    }
    enum Completion:Equatable {case ready,needsMore,tooLong}
    static func completion(_ text:String,plan:SpokenInstruction.Plan)->Completion {
        let incompleteLater:Bool
        if case .later(let task)=plan {incompleteLater=task.isEmpty || unfinished(task)}
        else {incompleteLater=false}
        guard unfinished(text) || incompleteLater else {return .ready}
        // A full continuation buffer is never evidence of a complete request.
        return text.utf8.count < 7800 ? .needsMore:.tooLong
    }
    // An address or a question can also be "direct". For long previews
    // require a single imperative with a concrete target. Unknown wording,
    // a second verb or an open-ended payload keeps the full breath.
    private static let actions:Set<String> = [
        "open","show","switch","go","scroll","focus","select","highlight","click",
        "press","move","zoom","expand","maximize","minimize"
    ]
    private static let targets:Set<String> = [
        "tab","window","screen","display","page","document","file","folder","link","button",
        "icon","menu","bar","field","panel","list","row","column","cell","paragraph","text",
        "selection","result","item","article","corner","desktop","downloads","finder","safari",
        "chrome","notes","settings"
    ]
    private static let modifiers:Set<String> = [
        "the","a","an","my","this","that","all","of","in","on","at","to","into",
        "first","second","third","last","new","next","previous","current","active","selected",
        "most","recent","latest","top","bottom","left","right","up","down","front","back",
        "address","browser","cursor","pointer","mouse","way","google","system"
    ]
    // Use the same narrow action vocabulary as the pause policy. A bare
    // article is ambiguous unless the request already names the object
    // and is waiting for its position.
    fileprivate static func expectsDirection(_ prefix:String) -> Bool {
        let request=SpokenInstruction(prefix)
        let words=request.body
        guard request.plan == .ordinary,request.direct,!request.reported,
              let verb=words.first,actions.contains(verb),quoteEnd(prefix) != .open,
              words.last=="the",let location=words.dropLast().last,["on","to"].contains(location) else {return false}
        let object=words.dropFirst().dropLast(2)
        return object.contains(where:targets.contains) && object.allSatisfy {modifiers.contains($0) || targets.contains($0)}
    }
    private static func singleAction(_ request:SpokenInstruction)->Bool {
        let words=request.body
        guard request.plan == .ordinary,request.direct,
              let verb=words.first,actions.contains(verb),
              let target=words.last,targets.contains(target),
              let start=request.raw.range(of:verb,options:.caseInsensitive)?.lowerBound else {return false}
        // Moving an object can still be waiting for a destination.
        if verb=="move" && !words.contains("to") {return false}
        if (verb=="go" || verb=="switch") && words[1] != "to" {return false}
        // A comma after the address is fine. Within the action, a break,
        // quote or ellipsis can mark another clause or dictated content.
        let clause=request.raw[start...].trimmingCharacters(in:.whitespaces)
        let content=clause.last=="." ? clause.dropLast() : clause[...]
        guard content.allSatisfy({$0.isLetter || $0==" "}) else {return false}
        return words.dropFirst().dropLast().allSatisfy {modifiers.contains($0) || targets.contains($0)}
    }

    enum Pause {case normal, breath, currentAction}
    static func pause(for request:SpokenInstruction) -> Pause {
        switch request.plan {
        case .end,.cancel,.clear,.pause,.resume,.pace:return .normal
        default:break
        }
        if unfinished(request.raw) {return .breath}
        if request.body.count>=7 {return singleAction(request) ? .currentAction:.breath}
        if case .later(let words)=request.plan {return words.isEmpty || unfinished(words) ? .breath:.normal}
        return dictation(request.body) || (!request.direct && request.body.count>=3) ? .breath:.normal
    }
    static func needsBreath(_ text:String)->Bool {pause(for:SpokenInstruction(text)) == .breath}
    static func continuation(_ words:String)->Bool {
        let head = terms(words)
        guard let first = head.first else {return false}
        // Timing and grammar determine whether this qualifies the current
        // goal. Never infer the actual task, app, or screen target here.
        if head.starts(with:["and","then"]) || head.starts(with:["and","after"]) {return false}
        return ["and","using","with","without","instead","actually","except","but"].contains(first) ||
            head.starts(with:["i","mean"]) || head.starts(with:["make","sure"])
    }
    private static func afterRepeatedConjunction(_ text:String,matching last:String?)->String? {
        guard let last,["and","then","or","but"].contains(last),
              let first=text.split(maxSplits:1,whereSeparator:{$0.isWhitespace}).first,
              first.lowercased()==last else {return nil}
        return String(text[first.endIndex...]).trimmingCharacters(in:.whitespacesAndNewlines)
    }
    // A second imperative can restart at the last conjunction. Leave the
    // literal wording and punctuation repair to join. Controls still win.
    static func continuesCommand(_ prior:SpokenInstruction,with next:SpokenInstruction)->Bool {
        guard prior.plan == .ordinary,next.plan == .clarify,
              let tail=afterRepeatedConjunction(next.raw,matching:prior.body.last) else {return false}
        let action=SpokenInstruction(tail)
        return action.plan == .ordinary && action.direct
    }
    static func join(_ first:String,_ second:String)->String {
        let left = first.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !left.isEmpty else {return second}
        // Decoder overlap was resolved on sample ranges. These are now
        // independent segments. "Search for" + "For All Mankind" must
        // keep both words, as must repeated words and quoted dictation.
        var incoming=second.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !incoming.isEmpty else {return left}
        if quoteEnd(left) == .open {return left+" "+incoming}
        var head=left
        if head.last=="." || head.last=="," {head.removeLast()}
        // A conjunction repeated across a breath between commands is
        // speech repair. Only collapse that single unquoted boundary.
        let last=head.split(whereSeparator:{$0.isWhitespace}).last
        if let tail=afterRepeatedConjunction(incoming,matching:last.map(String.init)) {
            let prior=SpokenInstruction(head)
            // Keep quotes and titles verbatim. A clear sentence break or
            // a redirected task can restart a command after a breath.
            if (left != head || prior.plan == .replace),!dictation(prior.body),
               SpokenInstruction(tail).direct {incoming=tail}
        }
        return head+" "+incoming
    }
}

enum VoiceIntent {
    enum Directive:Equatable { case ignore, task(String), cancel, clear, end }
    enum Rejection:Equatable {
        case invalid, incomplete, filler, name, background, reported, indirect
        var event:StaticString {
            switch self {
            case .invalid:"intent_invalid"
            case .incomplete:"intent_incomplete"
            case .filler:"intent_filler"
            case .name:"intent_name_required"
            case .background:"intent_background"
            case .reported:"intent_reported"
            case .indirect:"intent_indirect"
            }
        }
    }
    static func check(_ text:String,requireName:Bool = false,conversational:Bool = false,fragment:Bool = false,
                      background:Bool = false,joining:Bool = false,
                      requestInContext:Bool = false,
                      answering:Bool = false,recentPrefix:String? = nil,
                      rejected:(Rejection)->Void = {_ in}) -> Directive {
        func ignore(_ reason:Rejection)->Directive {rejected(reason);return .ignore}
        let words = text.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !words.isEmpty,words.utf8.count <= 8192,LogRedactor.clean(words) == words else {return ignore(.invalid)}
        let instruction = SpokenInstruction(words)
        let seq = instruction.body
        guard !seq.isEmpty else {
            // An address on its own arms a following phrase but never starts work.
            let prefix = ["can you","could you","would you","i want you to","i need you to","you know what","on second thought","change of plans","actually"].contains(SpeechPhrase.terms(words).joined(separator:" "))
            return conversational && (instruction.addressed || (prefix && !requireName && !background)) ? .task(words) : ignore(.incomplete)
        }
        switch instruction.plan {
        case .end:return .end
        case .cancel:return .cancel
        case .clear:return .clear
        default:break
        }
        let phrase=seq.joined(separator:" ")
        if ["thank you","thank you for watching","thanks for watching","thanks","bye","hello","hmm",
            "hm","mm","subscribe","you","oh","nothing"].contains(phrase) {
            return ignore(.filler)
        }
        if !answering,["yes","yeah","right","all right","alright"].contains(phrase) {
            // Only the single directional word can complete this fragment.
            // Keep the normal audience checks and join the original text.
            guard joining,let recentPrefix,phrase=="right",SpeechPhrase.terms(words).count==1,
                  SpeechPhrase.expectsDirection(recentPrefix) else {return ignore(.filler)}
        }
        if !instruction.addressed {
            guard !requireName else {return ignore(.name)}
            guard !background else {return ignore(.background)}
            guard !instruction.reported else {return ignore(.reported)}
            // A single name can complete a pending question. Having a task
            // running is never sufficient reason to accept a conversation.
            if !instruction.direct && !requestInContext && !(conversational && (joining || (fragment && seq.count == 1))) {return ignore(.indirect)}
        }
        return .task(words)
    }
}

/// An acoustic pause and a decoder final can arrive in either order.
/// A final in a noisy room closes its turn without inventing a silence.
struct LiveSpeechGate {
    enum Edge:Equatable {case began(Int), quiet(Int,finalize:Bool)}
    private static let onsetSamples=VoiceExcerpt.rate*60/1000
    static let pauseSamples=VoiceExcerpt.rate*295/1000
    private static let breathSamples=VoiceExcerpt.rate*1250/1000
    private static let minimumSignal=VoiceExcerpt.rate*120/1000
    // A short word can start with a voiced burst, a quiet consonant and
    // a vowel. Keep just one span of sample positions, never extra audio.
    private var onsetPrefix:Range<Int>?
    private var active=0,quiet=0
    private(set) var nextID=0
    private(set) var speaking:Int?
    private var pause:SpeechPhrase.Pause = .normal
    private var dictating=false
    private var captionEnd:Int?
    private var finishID:UUID?
    private var finishRequested=false

    // After two seconds an accepted preview can show Finish. Only a click
    // requests a cut. Retire the button's identity with its acoustic turn.
    var finishOption:UUID? {
        active>=VoiceExcerpt.rate*2 && !finishRequested ? finishID:nil
    }
    mutating func offerFinish(_ available:Bool,for turn:Int) {
        guard speaking==turn,!finishRequested else {return}
        if !available {finishID=nil}
        else if finishID==nil {finishID=UUID()}
    }
    mutating func requestFinish(_ id:UUID) {
        if id==finishOption {finishRequested=true}
    }
    mutating func takeFinish()->(turn:Int,end:Int)? {
        guard finishRequested,let speaking else {return nil}
        defer {close()}
        return (speaking,submitted)
    }

    private var firstEmpty:Int?,lastEmpty:Int?
    // Only a recognizer with an explicit empty result can teach us about
    // a fan present from the start. Waiting for a decoder is not silence.
    mutating func emptyPreview(endingAt end:Int) {
        guard confirmed,captionEnd==nil,ownsLatest(endingAt:end),
              end>(lastEmpty ?? 0),signalEnd-end<VoiceExcerpt.rate else {return}
        if firstEmpty==nil || lastEmpty.map({end-$0>VoiceExcerpt.rate})==true {firstEmpty=end}
        lastEmpty=end
    }
    var repeatedEmpty:Bool {
        guard confirmed,captionEnd==nil,let firstEmpty,let lastEmpty,let latestStart else {return false}
        return lastEmpty-firstEmpty>=VoiceExcerpt.rate &&
               lastEmpty-latestStart>=VoiceExcerpt.rate*3/2 &&
               signalEnd-lastEmpty<VoiceExcerpt.rate
    }
    fileprivate var emptyCoverage:Int? {
        guard repeatedEmpty,let lastEmpty,let latestStart else {return nil}
        return lastEmpty-latestStart
    }
    private(set) var signalEnd=0
    private(set) var latestStart:Int?
    private(set) var submitted=0
    var idle:Bool {active==0}
    var confirmed:Bool {speaking != nil}
    init(after id:Int=0) {nextID=id}
    // Never enqueue audio after a possible pause before requesting its
    // final. The last quiet window is 5 ms so 295 ms stays exact.
    private var pauseLimit:Int {pause == .breath ? Self.breathSamples : Self.pauseSamples}
    var untilPause:Int { pauseLimit-quiet }
    mutating func noteCaption(_ text:String,endingAt end:Int,held:Bool=false) {
        guard !idle,ownsLatest(endingAt:end),end >= (captionEnd ?? 0) else {return}
        captionEnd=end
        // A decoder working on the beginning of a long request can finish
        // during the breath at its end. Only a current hypothesis may shorten
        // that breath. Compare samples, independent of the decoder's latency.
        if signalEnd-end >= VoiceExcerpt.rate {
            if active>=VoiceExcerpt.rate*5/2 {pause = .breath}
            return
        }
        let request=SpokenInstruction(text)
        // A suffix of dictated text may itself look like a complete command.
        if SpeechPhrase.dictation(request.body) {dictating=true}
        let revised=SpeechPhrase.pause(for:request)
        // Only a preview covering the last voiced sample can shorten a
        // long request. A hold already has an explicit endpoint at key-up.
        if revised == .breath || (revised == .currentAction && (held || dictating || end<signalEnd)) {
            pause = .breath
        } else if submitted-signalEnd<Self.pauseSamples {
            // Never move the cut behind audio already given to the decoder.
            pause=revised
        }
    }
    var windowSamples:Int { min(VoiceExcerpt.rate/100,untilPause) }
    mutating func recordSubmission(through end:Int) {submitted=max(submitted,end)}
    // Use the decoder's 16 kHz clock. Keep the first signal sample even
    // while waiting for the 60 ms onset threshold.
    mutating func hear(_ signal:Bool,samples:Range<Int>,confirmedPrefix:Int=0,after finalID:Int=0)->Edge? {
        guard !samples.isEmpty else {return nil}
        recordSubmission(through:samples.upperBound)
        if signal {
            if idle {latestStart=samples.lowerBound}
            // A short syllable can contain a dip. Count the leading frames
            // held back by the tick filter only if the attack continued.
            if confirmed {active+=min(quiet,confirmedPrefix)}
            active += samples.count
            quiet=0
            signalEnd=samples.upperBound
            // A stale "Open Notes" preview must not cut a much longer
            // utterance when the recognizer falls behind.
            if pause == .currentAction,let captionEnd,signalEnd>captionEnd {
                pause = .breath
            } else if active>=VoiceExcerpt.rate*5/2,captionEnd.map({signalEnd-$0>=VoiceExcerpt.rate}) ?? true {
                pause = .breath
            }
            if speaking==nil && active>=Self.onsetSamples {
                // The second burst must qualify on its own. Only then
                // recover the start and voiced time of a nearby prefix.
                // Repeated ticks cannot pool their way into an onset.
                if let prefix=onsetPrefix,let latestStart,
                   latestStart>prefix.upperBound,latestStart-prefix.upperBound<=Self.onsetSamples,
                   signalEnd-latestStart==active {
                    self.latestStart=prefix.lowerBound
                    active+=prefix.count
                }
                onsetPrefix=nil
                // Apple can deliver an untimed final without an onset.
                // Keep the next pause, preview and missing result on one ID.
                nextID=max(nextID,finalID)+1
                speaking=nextID
                return .began(nextID)
            }
        } else if !idle {
            guard let speaking else {
                if active>=Self.onsetSamples/2,let latestStart,signalEnd-latestStart==active {
                    // A single 10 ms dip still permits immediate onset.
                    // A longer dip starts a fresh, independent candidate.
                    if samples.upperBound-signalEnd<=VoiceExcerpt.rate/100 {return nil}
                    close()
                    onsetPrefix=latestStart..<signalEnd
                    return nil
                }
                close();return nil
            }
            quiet += samples.count
            if quiet>=pauseLimit {
                defer {close()}
                return .quiet(speaking,finalize:active>=Self.minimumSignal)
            }
        }
        return nil
    }
    private mutating func close() {
        onsetPrefix=nil
        active=0
        quiet=0
        speaking=nil
        captionEnd=nil
        finishID=nil
        finishRequested=false
        firstEmpty=nil;lastEmpty=nil
        pause = .normal
        dictating=false
    }
    func ownsLatest(endingAt end:Int?) -> Bool {
        guard let latestStart,let end else {return false}
        return end>latestStart && end<=submitted
    }
    mutating func final(endingAt end:Int?) -> Int? {
        // An Apple final for the prefix can arrive during the next
        // candidate. Retire that prefix without closing the new signal.
        if let onsetPrefix,let end,end>onsetPrefix.lowerBound,end<=submitted {self.onsetPrefix=nil}
        guard ownsLatest(endingAt:end) else {return nil}
        let turn=speaking
        close()
        return turn
    }
}

/// A fan can sit above the original floor indefinitely. Learn a new floor
/// only from 750 ms of steady, substantially quieter sound after speech.
/// This never closes a turn. The ordinary pause (including breaths) still
/// has to run out, and a louder word immediately resets that pause.
struct SteadyRoomTone {
    static let releaseFloor=0.00070
    private var power=0.0,low=0.0,high=0.0
    private var count=0,stable=0
    private var contrast=RoomContrast()
    mutating func observe(_ rms:Double,samples:Int,foreground:Double)->Double? {
        power+=rms*rms*Double(samples)
        count+=samples
        guard count>=VoiceExcerpt.rate*30/1000 else {return nil}
        let level=sqrt(power/Double(count))
        defer {power=0;count=0}
        let quiet=contrast.observe(level)
        guard level>=Self.releaseFloor,level<=foreground*0.316 else {stable=0;return quiet} // 10 dB drop
        if stable==0 || max(high,level)>min(low,level)*2 { // 6 dB spread
            low=level;high=level;stable=0
        }
        low=min(low,level);high=max(high,level)
        stable+=count
        guard stable>=VoiceExcerpt.rate*3/4 else {return quiet}
        stable=0
        return high
    }
}

/// A quiet voice can be only a few dB above the fan. Keep a 120 ms
/// speech reference rather than letting it decay into that pause.
/// The weaker contrast requires a much narrower, longer-lived lower band.
/// A sustained vowel or a single click alone cannot establish both levels.
private struct RoomContrast {
    private var recent=[Double](),band=[Double]()
    private var sustained=0.0,prior=0.0

    mutating func observe(_ level:Double)->Double? {
        recent.append(level)
        if recent.count>4 {recent.removeFirst()}
        // Require three of four blocks. A single dip between syllables
        // shouldn't erase the reference, nor can a click establish it.
        if recent.count==4 {sustained=max(sustained,recent.sorted()[1])}
        guard level>=SteadyRoomTone.releaseFloor else {band.removeAll(keepingCapacity:true);return nil}
        band.append(level)
        if band.count>42 {band.removeFirst()}
        // A return to an already measured room needs only 150 ms. Use
        // the recent blocks, independent of the earlier, louder words.
        if prior>0,band.count>=5,level<sustained*0.70 {
            let tail=band.suffix(5).sorted(),median=tail[2]
            if tail[4]<=tail[0]*1.30,median<=sustained*0.60,
               max(median,prior)<=min(median,prior)*1.30 {return median}
        }
        guard band.count>=25 else {return nil}
        let levels=band.sorted(), n=levels.count
        let typical=levels[n/2]
        let tight=levels[n-1-n/10]<=levels[n/10]*1.30
        // A steady tail below the original onset threshold is audible
        // only because the release threshold is lower. Let the normal
        // pause resume even when the last word already yielded a caption.
        if n==42,levels[n-1]<0.001,levels[n-1]<=levels[0]*1.15 {return levels[n-1]}
        // Measure the whole 1.26 s interval, not its distance from an
        // arbitrary first block. Even one foreground return vetoes it.
        // Allow a wider room distribution only with a full 6 dB drop.
        if n==42,levels[n-1]<=typical*1.35,levels[0]>=typical*0.65 {
            if typical<=sustained*0.51,levels[n-1-n/10]<=levels[n/10]*1.50 {return typical}
            if tight,typical<=sustained*0.60,levels[n-1]<=sustained*0.75 {return typical}
        }
        if tight,levels[n-1]<=levels[0]*1.35,typical>sustained*0.60,
           prior==0 || typical<prior {prior=typical}
        return nil
    }
}

/// A few loud 10 ms frames can dominate every power average. Look for
/// agreement between successive 100 ms bands instead. A click cannot set
/// the speech reference, and a returning syllable vetoes the lower band.
private struct RoomReturn {
    private struct Band {
        let median,upper,crest:Double
    }
    private var frames=[Double]()
    private var bands=[Band]()
    private var elapsed=0
    private var speaking=false
    private var reference=0.0

    mutating func observe(_ rms:Double,samples:Int,confirmed:Bool,verified:Double)
        -> (median:Double,upper:Double)? {
        if confirmed != speaking {
            self=RoomReturn()
            speaking=confirmed
        }
        // Outside a turn only lower a previously established room level.
        // Never carry a loud word across a final into the next request.
        guard confirmed || verified>0 else {return nil}
        frames.append(rms)
        elapsed+=samples
        guard elapsed>=VoiceExcerpt.rate/10 else {return nil}
        elapsed=0
        frames.sort()
        let last=frames.count-1
        // A single 10 ms tick per 100 ms block is above the 90th
        // percentile. Once idle, use each block's peak for the envelope.
        // The median across blocks below still ignores a one-off impact.
        let crest=confirmed ? frames[last*9/10]:frames[last]
        let band=Band(median:frames[last/2],upper:frames[last*8/10],crest:crest)
        frames.removeAll(keepingCapacity:true)
        reference=confirmed ? max(reference,band.median) : verified
        bands.append(band)
        if bands.count>6 {bands.removeFirst()}
        // A 10 dB drop needs three consistent blocks. Give weaker
        // contrast twice as long. The gate still owns the entire pause.
        let count=band.median<=reference*0.316 ? 3:6
        guard bands.count>=count else {return nil}
        let tail=bands.suffix(count)
        let centers=tail.map{$0.median}.sorted()
        let median=centers[count/2]
        // A softer background can settle sooner between requests.
        let drop=confirmed ? 0.45:0.76
        guard median>=SteadyRoomTone.releaseFloor,median<0.018,
              median<=reference*(count==3 ? 0.316:drop),
              centers[count-1]<=centers[0]*1.5,
              tail.allSatisfy({$0.upper<=median*1.8}) else {return nil}
        // Paired ticks affect p90 but needn't invalidate the central band.
        let upper=min(median*1.8,tail.map{$0.crest}.sorted()[count/2])
        // Spend the reference once. A softer continuation must not keep
        // getting compared with a much louder word from the same turn.
        reference=0
        bands.removeAll(keepingCapacity:true)
        return (median,upper)
    }
}

/// Use only levels covered by explicit blank previews. Each new half
/// second of evidence can replace a disturbed opening, but a sustained
/// rise from the original room cannot become the new baseline.
private struct OpeningRoom {
    private struct Block {
        let end:Int
        let low,median,high:Double
    }
    private var frames=[Double]()
    private var blocks=[Block]()
    private var first:Block?
    private var elapsed=0,assessedThrough=0
    private var learned=false

    mutating func observe(_ rms:Double,samples:Int,activity:LiveSpeechGate) -> (median:Double,upper:Double)? {
        guard !learned else {return nil}
        elapsed+=samples
        frames.append(rms)
        if elapsed % (VoiceExcerpt.rate/2) < samples {
            frames.sort()
            let n=frames.count
            let block=Block(end:elapsed,low:frames[(n-1)/10],
                            median:frames[(n-1)/2],high:frames[(n-1)*9/10])
            if first==nil {first=block}
            blocks.append(block)
            // Three analysis blocks plus the gate's one-second freshness margin.
            if blocks.count>5 {blocks.removeFirst()}
            frames.removeAll(keepingCapacity:true)
        }
        guard let covered=activity.emptyCoverage,let first,
              let i=blocks.lastIndex(where:{$0.end<=covered}),i>=2,
              blocks[i].end>assessedThrough else {return nil}
        assessedThrough=blocks[i].end
        let recent=blocks[(i-2)...i]
        let centers=recent.map{$0.median}.sorted()
        let median=centers[1]
        // Compare centers across time, not the extremes of individual
        // 10 ms frames. A noisy room can span 10 dB within each block.
        // A quieter opening can still overlap the later room distribution.
        guard median>=SteadyRoomTone.releaseFloor,
              centers[2]<=centers[0]*1.55,median<=max(first.median*1.50,first.high),
              recent.allSatisfy({$0.high<=$0.low*3.55 && $0.high<=$0.median*2.0})
        else {return nil}
        // A loud opening needs a narrow, sustained band from the start.
        // A quieter prefix followed by speech must not raise the ceiling.
        let highs=recent.map{$0.high}.sorted()
        if median>=0.018 {
            guard first.median>=0.018,median<=0.032,
                  recent.allSatisfy({$0.high<=0.036 && $0.high<=$0.low*1.65}) else {return nil}
        }
        learned=true
        return (median,median>=0.018 ? highs[2]:highs[1])
    }
}

/// Tracks room sound separately from transcript timing. All state belongs
/// to one microphone input and is reset on device and decoder changes.
struct SpeechLevels {
    private static let onsetFloor=0.0010
    private var floor=0.0013
    private var foreground=0.0
    private var room=SteadyRoomTone()
    private var roomReturn=RoomReturn()
    private var opening=OpeningRoom()
    private var roomPeak=0.0
    private var previousRMS=0.0,penultimateRMS=0.0
    // Snapshot on the closing window, before hear() retires this turn.
    private(set) var calibratedQuiet=false
    private var verifiedRoom=0.0
    private var leadingLimit:Double?
    private var quietLow=0.0,quietHigh=0.0
    private var quietCount=0
    private var faintPeak=0.0
    private var faintSamples=0,riseSamples=0
    private var pendingAttack=0
    private(set) var confirmedPrefix=0

    /// Classify first. A possible word must freeze all idle adaptation.
    /// Rebase after consecutive quiet windows, including a fall to near
    /// silence. Clearing the multiplier alone would *raise* the threshold
    /// as the room got quieter and hide the next, softer request.
    private mutating func trackQuiet(_ rms:Double,samples:Int,canRebase:Bool) {
        let value=max(rms,0.0004)
        // Below the release floor a tiny fluctuation can be a large ratio.
        // Count the whole run only when even its peak is far below the
        // learned room. Otherwise keep the usual stability requirement.
        let silentRun=max(quietHigh,value)<min(SteadyRoomTone.releaseFloor,verifiedRoom*0.24)
        if quietCount==0 || (!silentRun && max(quietHigh,value)>min(quietLow,value)*1.3) {
            quietLow=value;quietHigh=value;quietCount=0
        }
        quietLow=min(quietLow,value);quietHigh=max(quietHigh,value)
        quietCount+=samples
        let fall=verifiedRoom>0 && quietHigh<verifiedRoom*0.90
        // A return to near-silence is unambiguous. For a smaller drop
        // wait through a full 100 ms tick cycle before replacing the band.
        let nearSilence=verifiedRoom>0 && quietHigh<verifiedRoom*0.24
        let required=VoiceExcerpt.rate*(nearSilence ? 50 : fall ? 120 : 180)/1000
        guard canRebase,quietCount>=required else {return}
        let typical=(quietHigh+quietLow)*0.5
        if verifiedRoom==0 || fall {
            floor=typical
            verifiedRoom=typical
            roomPeak=0
            leadingLimit=nil
        }
        quietCount=0
    }

    // After near-silence the room can straddle the onset floor, resetting
    // tentative onsets. Learn it only after a sustained rise, so neither
    // a short soft word by itself nor an isolated tick raises the floor.
    private mutating func returningRoom(_ rms:Double,samples:Int,idle:Bool)->Double? {
        if verifiedRoom>0,verifiedRoom<SteadyRoomTone.releaseFloor,idle || faintSamples>0 {
            let upper=Self.onsetFloor*1.1
            if rms>=Self.onsetFloor*0.9,rms<=upper {
                if riseSamples>0 {faintPeak=0;faintSamples=0}
                faintPeak=max(faintPeak,rms)
                faintSamples+=samples
                riseSamples=0
                return nil
            }
            // One 10 ms window can straddle the room and the word.
            if faintSamples>=VoiceExcerpt.rate/10,rms>upper,
               riseSamples==0 || rms>=Self.onsetFloor*1.6 {
                riseSamples+=samples
                guard riseSamples>=VoiceExcerpt.rate/10 else {return nil}
                // A mixed trailing frame can restart the pause. Use the band
                // edge for release, then decay to the measured room by onset.
                floor=max(floor,upper)
                return faintPeak
            }
        }
        faintPeak=0;faintSamples=0;riseSamples=0
        return nil
    }

    mutating func observe(_ rms:Double,samples:Int,activity:LiveSpeechGate) -> (signal:Bool,cutoff:Double) {
        // The ambient estimate only learns from quiet frames. After loud
        // speech, a fan above that estimate could otherwise count as speech
        // indefinitely. Track sustained foreground energy within this turn
        // and allow a ~22 dB drop to count towards the same pause timer.
        if activity.idle {
            foreground=0;room=SteadyRoomTone()
            opening=OpeningRoom()
            calibratedQuiet=false
        }
        let empty=activity.repeatedEmpty
        let ceiling=0.018
        let returning=returningRoom(rms,samples:samples,idle:activity.idle)
        // Include the 60 ms onset in the reference for fast speakers.
        // A failed onset discards its speech history on the next idle window.
        let ambient=room.observe(rms,samples:samples,foreground:foreground) ?? returning
        let lower=roomReturn.observe(rms,samples:samples,confirmed:activity.confirmed,verified:verifiedRoom)
        if let estimate=opening.observe(rms,samples:samples,activity:activity) {
            // Keep the upper noise envelope separate from the median.
            // Do not multiply occasional peaks by the onset multiplier.
            floor=estimate.median
            verifiedRoom=estimate.median
            roomPeak=estimate.upper
            // A small margin above an elevated room keeps soft onsets audible.
            leadingLimit=estimate.median>=ceiling ? estimate.upper*1.10 : ceiling
            calibratedQuiet=true
        } else if let lower {
            floor=lower.median
            verifiedRoom=lower.median
            roomPeak=lower.upper
            leadingLimit=nil
        } else if activity.confirmed,let ambient {
            floor=max(floor,ambient)
            if ambient<verifiedRoom*0.90 {roomPeak=0}
            verifiedRoom=ambient
            leadingLimit=nil
        }
        // Keep separate onset and release thresholds above the verified
        // room even as the running average dips between ticks.
        let baseline=verifiedRoom>0 ? max(verifiedRoom,floor) : floor
        let multiplier=verifiedRoom>0 ? (activity.confirmed ? 1.4 : 1.6) : (activity.confirmed ? 1.95 : 2.65)
        let limit=leadingLimit ?? max(ceiling,verifiedRoom*1.6)
        let relative=activity.confirmed ? foreground*0.08 : 0
        // Let the end of an already-started whisper fall a little below
        // the onset floor. Room tone and a recent loud voice still win.
        let minimum=activity.confirmed && verifiedRoom>0 ? SteadyRoomTone.releaseFloor : Self.onsetFloor
        var cutoff=min(limit,max(minimum,relative,baseline*multiplier,roomPeak*1.25))
        // A room tick can straddle two frames. Only after a clear drop
        // from loud speech require a third frame for moderate excursions.
        // Strong attacks still pass immediately, as do new idle onsets.
        let brief=previousRMS<cutoff || (foreground>baseline*4 && penultimateRMS<cutoff)
        let ordinaryAttack=rms>=cutoff
        if activity.confirmed,roomPeak>0,brief,
           samples<activity.untilPause || samples<VoiceExcerpt.rate/100 {
            // An isolated -30 dB peak is common in a -43 dB room.
            cutoff=max(cutoff,min(ceiling*2,max(roomPeak*4,verifiedRoom*5)))
        }
        penultimateRMS=previousRMS
        previousRMS=rms
        let signal=rms>=cutoff
        confirmedPrefix=signal && activity.confirmed ? pendingAttack:0
        if activity.confirmed && ordinaryAttack && !signal {
            pendingAttack=min(pendingAttack+samples,VoiceExcerpt.rate/50)
        } else {pendingAttack=0}
        if signal || !empty {calibratedQuiet=false}
        let ticks=Double(samples)/Double(VoiceExcerpt.rate/50)
        if signal {
            quietCount=0
            // A click should not set the level for a whole sentence. Do
            // not decay through a breath and reopen on the same room tone.
            let level=min(rms,0.25)
            foreground += (level-foreground)*(1-pow(level>foreground ? 0.72 : 0.99,ticks))
        } else {
            // Scale the original 20 ms floor adjustment to each window.
            let retain=rms < floor ? 0.82 : 0.955
            floor += (rms-floor)*(1-pow(retain,ticks))
            // Count stable quiet toward a lower room level during the pause.
            // Wait for its last window so a brief dip cannot change this turn.
            // The first command may start at mic-on. With rapid commands
            // there may be no idle buffer after any of the 295 ms pauses.
            // Count stable samples during the pause, but never change the
            // current turn’s threshold before the actual closing window.
            if activity.idle || activity.confirmed {
                trackQuiet(rms,samples:samples,canRebase:activity.idle || samples==activity.untilPause)
            }
        }
        return (signal,cutoff)
    }
}

/// One sample clock and pause detector for every live recognizer.
/// Only final segments become requests.
@MainActor final class VoiceSession {
    struct Reception {
        var accept:Bool
        var hold:Bool
        var rejection:VoiceIntent.Rejection?
        var directive:VoiceIntent.Directive?
    }
    // These values are scoped to one synchronous delivery. A subsequent
    // caption cannot inherit the previous speaker's intent.
    private(set) var requestInContext=false
    private(set) var acceptedDirective:VoiceIntent.Directive?
    var onMiss:()->Void = {}
    var onNameRequired:()->Void = {}
    var onFocusMiss:(VoiceFocus.Result)->Void = {_ in}
    // Report one decision per rejected final, even if two UI hints apply.
    // Keep words out of the diagnostic callback.
    var onDeclined:(VoiceFocus.Result,VoiceIntent.Rejection?)->Void = {_,_ in}
    private(set) var activity=LiveSpeechGate()
    func requestFinish(_ id:UUID) {
        guard !done,!explicitlyAddressed,permitted() else {return}
        activity.requestFinish(id)
    }
    private var inputResampler=VoiceResampler()
    private var window=Data()
    private var levels=SpeechLevels()
    /// Enabled only by the local voice trial. Summarize the same RMS slices
    /// used by endpoint detection, and discard each half-second of levels.
    var checkingInput=false
    private var checkLevels=[Double]()
    private func reportCheckLevels() {
        guard checkingInput,!checkLevels.isEmpty else {return}
        checkLevels.sort()
        for (name,decile) in [("check_rms_p10" as StaticString,1),("check_rms_p50",5),("check_rms_p90",9)] {
            let rms=checkLevels[(checkLevels.count-1)*decile/10]
            MicTrace.shared.event(name,Int(20*log10(max(0.00001,rms))))
        }
        MicTrace.shared.event("check_empty_previews",activity.repeatedEmpty ? 1:0)
        checkLevels.removeAll(keepingCapacity:true)
    }
    private var lastThreshold=0
    private struct Pause {
        let id:Int, start:Int, end:Int, ambient:Bool
    }
    private var pauses=[Pause]()
    // A short, rejected sound may already have produced a preview. Reject
    // late replies for those exact samples while older real turns drain.
    private var discardedPauses=[Range<Int>]()
    private func discarded(_ end:Int) -> Bool {
        end > 0 && discardedPauses.contains { $0.contains(end-1) }
    }
    private var previewTurn:Int?
    func hasNewerPreview(than turn:Int)->Bool { (previewTurn ?? 0)>turn }
    var onEmptyResult:()->Void = {}
    /// A gap in a pending command always invalidates the clause. Standalone
    /// calibrated room noise should not prompt the user to repeat it.
    var needsEmptyResult:()->Bool = {true}
    var onCalibratedRoom:()->Void = {}
    var reception:((String,Bool)->Reception)?
    var holdChanged:(Bool)->Void = {_ in}
    private var heldTurn:Int?
    private var withdrawnAt:ContinuousClock.Instant?
    private var holding:Bool {heldTurn != nil}
    private func setHeldTurn(_ turn:Int?) {
        let wasHolding=holding
        heldTurn=turn
        withdrawnAt=nil
        if holding != wasHolding {holdChanged(holding)}
    }
    private var caption:VoiceCaption?
    private var recognitionLocale=Locale.current
    private var hosted:VoiceCaption.Hosted?
    private var selectedEngine:LocalSpeechEngine?
    private weak var liveSample:VoiceSample?
    private var packets:VoicePacketBuffer?
    private var pump:Task<Void,Never>?
    private var previewJob:Task<Void,Never>?
    private var finalJob:Task<Void,Never>?
    private var finalRevision=0
    private var inputGeneration=UUID()
    private var revision=0
    var explicitlyAddressed=false
    var personalSpeech:@Sendable (String) async -> Bool = {await SpeechAudience.shared.soundsPersonal($0)}
    // The input device stays attached across a manual Stop. Revoke work
    // already queued for intent checks and decoder callbacks that still
    // belong to audio submitted before that stop. Sample clocks restart
    // when the input itself changes.
    private var retiredThrough:Int?
    // Resolve in sample order at enqueue time, before intent classification.
    // Apple can report missing words after a final within the same pause.
    private var resolvedCut:(end:Int,missed:Bool)?
    func retirePendingSpeech() {
        guard !done,!explicitlyAddressed else {return}
        packets?.discardPending()
        inputResampler=VoiceResampler()
        invalidateResults()
        let cut=activity.submitted
        if cut>0 {
            retiredThrough=cut
            caption?.retireSpeech(through:cut)
            _=activity.final(endingAt:cut)
        }
        pauses.removeAll()
        window.removeAll(keepingCapacity:true)
        clearPreview(through:Int.max)
    }
    private func invalidateResults() {
        inputGeneration=UUID()
        discardedPauses.removeAll(keepingCapacity:true)
        previewJob?.cancel()
        previewJob=nil
        finalJob?.cancel()
        finalJob=nil
        revision+=1
    }
    private var done = false
    private var sequence = 0
    private var permitted:()->Bool = {false}
    var onWords:(Int,String)->Void = {_,_ in}
    var onDisplay:(String,String,Bool)->Void = {_,_,_ in}
    var onError:(String)->Void = {_ in}
    var onDecoderFailure:((String)->Void)?
    var onCaptureStall:()->Bool = {false}
    var onBarge:()->Void = {}
    var onLocalSpeech:()->Void = {}
    var onRecognition:(String)->Void = {_ in}
    var onReady:()->Void = {}
    var onLocalEnd:()->Void = {}
    var onPreview:()->Void = {}
    var meter:(Double)->Void = {_ in}

    private var lastWords = ContinuousClock.now
    private var preview = ""
    private var hearing = false
    func start(sample:VoiceSample,prepared:VoiceCaption? = nil,buffered:VoicePacketBuffer? = nil,permitted:@escaping ()->Bool) {
        self.permitted = permitted
        VoiceTimeline.mark(.listening)
        replaceInput(sample,prepared:prepared,buffered:buffered)
    }
    func suspendInput() {
        detachDecoder()
        onDisplay("Switching input","",false)
    }
    // Run alongside release, never on its success path. Parakeet may finish
    // a preview before decoding the final (10 s each). GPT Live may still
    // be appending when key-up requests its commit (12 s each). Allow two
    // seconds for delivery and keep Apple's existing end-of-input limit.
    func heldReleaseTimedOut(sleep:@MainActor (Duration) async throws -> Void = {
        try await Task.sleep(for:$0)
    }) async -> Bool {
        guard let decoder=caption else {return false}
        let timeout:Duration
        if decoder.hosted != nil {timeout = .seconds(12*2+2)}
        else if decoder.engine == .parakeet {timeout = SpeechPipe.decodeLimit * 2 + .seconds(2)}
        else {timeout = .seconds(6)}
        let source=inputGeneration
        // A queue of valid pauses can take longer than a single decode.
        // Only time out if the same input has stopped making progress.
        while !Task.isCancelled,!done,source==inputGeneration,caption === decoder {
            // Key-up can precede the cold model handshake. Completing it,
            // a split or a retry makes progress without publishing a final.
            let revision=finalRevision,progress=decoder.localProgress
            let budget=progress.loading ? SpeechPipe.startupLimit + .seconds(2) : timeout
            do {try await sleep(budget)} catch {return false}
            guard !Task.isCancelled,!done,source==inputGeneration,caption === decoder else {return false}
            if revision==finalRevision,progress==decoder.localProgress {return true}
        }
        return false
    }
    func drainHeldSpeech(stopInput:()->Void) async throws {
        guard let decoder=caption,let sample=liveSample,let packets,!done else {throw CancellationError()}
        let source=inputGeneration
        func checkInput() throws {
            try Task.checkCancellation()
            guard !done,inputGeneration==source,caption === decoder else {throw CancellationError()}
        }
        pump?.cancel()
        pump=nil
        sample.finishInput()
        let remaining=packets.take()
        packets.stop()
        self.packets=nil
        guard let remaining else {stopInput();throw VoiceFlowIssue.input}
        for (bytes,rate) in remaining {
            consumeHeldPacket(bytes,rate:rate)
            guard inputGeneration==source else {throw CancellationError()}
        }
        stopInput()
        try checkInput()
        try await decoder.releaseKey()
        try checkInput()
        await waitForCaptions()
        try checkInput()
        decoder.finishHeldWorker()
    }
    func consumeHeldPacket(_ bytes:Data,rate:UInt32) {
        guard let decoder=caption,!done else {return}
        let local=decoder.engine == .parakeet && decoder.hosted==nil
        consumeSpeech(bytes,rate:rate,submit:{
            // A pause in this packet may synchronously retire the decoder.
            guard self.caption === decoder,!Task.isCancelled else {return 0..<0}
            return decoder.feed($0,rate:UInt32(VoiceExcerpt.rate))
        },finalize:{
            decoder.recordPause(signalEnd:self.activity.signalEnd)
        })
        if local {decoder.recoverFinal(signalEnd:activity.signalEnd)}
    }
    private func detachDecoder() {
        retiredThrough=nil
        resolvedCut=nil
        invalidateResults()
        activity=LiveSpeechGate(after:max(sequence,activity.nextID))
        inputResampler=VoiceResampler()
        window=Data()
        levels=SpeechLevels()
        checkLevels.removeAll()
        lastThreshold=0
        pauses.removeAll()
        previewTurn=nil
        setHeldTurn(nil)
        pump?.cancel()
        pump = nil
        packets?.stop()
        packets=nil
        caption?.stop()
        caption = nil
        liveSample = nil
        preview = ""
        hearing = false
        meter(0)
    }
    func replaceInput(_ sample:VoiceSample,prepared:VoiceCaption? = nil,buffered:VoicePacketBuffer? = nil) {
        guard !done else {return}
        if caption != nil {suspendInput()}
        let packets=buffered ?? VoicePacketBuffer(sample)
        self.packets=packets
        liveSample=sample
        if let prepared {recognitionLocale=prepared.locale;hosted=prepared.hosted;selectedEngine=prepared.engine}
        let decoder = prepared ?? VoiceCaption(locale:recognitionLocale,hosted:hosted,engine:selectedEngine)
        attachDecoder(decoder)
        guard !done,caption === decoder else {return}
        startPump(sample,packets:packets,decoder:decoder)
    }
    // Direct packet replays use the same decoder and verification queue.
    // Only live capture has a packet source for the stall watchdog to check.
    func attachDecoder(_ decoder:VoiceCaption) {
        guard bindDecoder(decoder) else {return}
        decoder.start()
    }
    // Install the callbacks independently of starting a recognizer.
    func bindDecoder(_ decoder:VoiceCaption) -> Bool {
        guard !done,caption == nil else {return false}
        caption = decoder
        onRecognition(decoder.recognitionTitle)
        decoder.ready = { [weak self,weak decoder] in
            guard let self,let decoder,!done,caption === decoder else {return}
            VoiceTimeline.mark(.ready)
            onRecognition(decoder.recognitionTitle)
            onReady()
        }
        decoder.failed = { [weak self,weak decoder] in
            guard let self,let decoder,!done,caption === decoder else {return}
            MicTrace.shared.event("dictation_unavailable")
            let reason=decoder.failureReason
            // Revoked hosted consent is still a full stop. Only a decoder
            // outage may leave accepted work with its existing owner.
            guard let onDecoderFailure,decoder.hosted?.allowed() != false else {abort(reason);return}
            stop()
            onDecoderFailure(reason)
        }
        decoder.update = { [weak self,weak decoder] words,final,audio,end in
            guard let self,let decoder,!done,caption === decoder else {return}
            enqueueCaption(words,final:final,audio:audio,endingAt:end)
        }
        decoder.empty = { [weak self,weak decoder] end in
            guard let self,let decoder,!done,caption === decoder else {return}
            emptyCaption(endingAt:end)
        }
        decoder.appleMissing = { [weak self,weak decoder] end in
            guard let self,let decoder,!done,caption === decoder else {return}
            emptyCaption(endingAt:end,appleMissing:true)
        }
        decoder.emptyPreview = { [weak self,weak decoder] end in
            guard let self,let decoder,!done,caption === decoder else {return}
            if checkingInput {MicTrace.shared.event("check_blank_preview",max(0,activity.submitted-end))}
            activity.emptyPreview(endingAt:end)
        }
        decoder.inSpeech = { [weak self,weak decoder] text,end in
            guard let self,let decoder,!done,caption === decoder else {return false}
            if checkingInput {MicTrace.shared.event("check_word_preview",max(0,activity.submitted-end))}
            activity.noteCaption(text,endingAt:end,held:explicitlyAddressed)
            return activity.confirmed && activity.ownsLatest(endingAt:end)
        }
        return true
    }
    private func startPump(_ sample:VoiceSample,packets:VoicePacketBuffer,decoder:VoiceCaption) {
        onDisplay("Starting mic","",false)
        pump = Task { [weak self] in
            var lastPacket = ContinuousClock.now, lastSignal = lastPacket
            var nextLevel = lastPacket, peak = 0.0, packetCount = 0
            var firstInput=true
            while !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(20))} catch {return}
                guard let self,!done,!Task.isCancelled,caption === decoder else {return}
                guard permitted() else {abort("Microphone or screen access changed.");return}
                let batch=packets.take()
                guard let batch,!batch.isEmpty || lastPacket.duration(to:.now) <= .seconds(3) else {
                    MicTrace.shared.event("capture_stall",batch == nil ? 1 : 0)
                    // A synchronous reconnect may already have suspended
                    // or replaced this decoder. Never stop the new one.
                    let recovering=onCaptureStall()
                    guard !done,caption === decoder else {return}
                    if recovering {suspendInput()}
                    else {abort("Microphone stopped sending audio. Check Sound input.")}
                    return
                }
                if firstInput,!batch.isEmpty {
                    firstInput=false
                    MicTrace.shared.event("input_first_packet")
                }
                for block in batch {
                    lastPacket = .now
                    packetCount += 1
                    let level=consumeSpeech(block.0,rate:block.1,submit:{
                        decoder.feed($0,rate:UInt32(VoiceExcerpt.rate))
                    },finalize:{decoder.finalizePause(signalEnd:self.activity.signalEnd)})
                    peak=max(peak,level)
                    // Bound the decoder backlog even when several seconds
                    // of captured packets are consumed on the same tick.
                    decoder.recoverFinal(signalEnd:activity.signalEnd)
                    guard !done,caption === decoder else {return}
                }
                // The tap retains its last level when callbacks stop. Never
                // count a cached peak as new input during the reconnect grace.
                let stalled = lastPacket.duration(to:.now) >= .seconds(1)
                let level = stalled ? 0 : sample.level
                if !batch.isEmpty,level > 0.0005 {lastSignal = .now}
                if ContinuousClock.now >= nextLevel {
                    // The UI level is amplified and clipped. Log peak RMS
                    // from the actual input blocks, independent of that view.
                    MicTrace.shared.event("mic_peak_dbfs",Int(20*log10(max(0.00001,peak))))
                    MicTrace.shared.event("packets",packetCount)
                    reportCheckLevels()
                    packetCount = 0;peak = 0
                    nextLevel = .now.advanced(by:.milliseconds(500))
                }
                meter(level)
                if batch.isEmpty {decoder.recoverFinal(signalEnd:activity.signalEnd)}
                // Include queued input. A real pause in that batch already
                // retired the request, even if a new speaker has started.
                if let cut=activity.takeFinish() {
                    // The decoder owns even the last incomplete detector window.
                    window.removeAll(keepingCapacity:true)
                    // The last preview may be old. Give this final the usual
                    // grace period before stale-preview recovery releases a hold.
                    lastWords = .now
                    endSpeech(cut.turn,through:cut.end,flush:true) {
                        decoder.finalizePause(signalEnd:self.activity.signalEnd)
                    }
                    guard !done,caption === decoder else {return}
                }
                recoverPreview()
                let state = stalled || lastSignal.duration(to:.now) > .seconds(4) ? "No mic signal" :
                    firstInput ? "Starting mic" : hearing ? "Hearing you" : "Listening"
                onDisplay(state,preview,hearing)
            }
        }
    }
    /// Submit each normalized packet immediately, including its incomplete
    /// analysis window. Split only where finalizePause could otherwise flush
    /// the next phrase already present in the same packet.
    @discardableResult func consumeSpeech(_ bytes:Data,rate:UInt32,
                                         submit:(Data)->Range<Int>,finalize:()->Void) -> Double {
        guard !done else {return 0}
        let packet:Data
        if rate==VoiceExcerpt.rate {
            packet=bytes
        } else {
            let pcm=inputResampler.convert(bytes,rate:rate)
            packet=pcm.withUnsafeBytes {Data($0)}
        }
        var peak=0.0,offset=packet.startIndex
        while offset<packet.endIndex {
            // The buffered prefix already belongs to the decoder. Count it
            // against the remaining quiet interval, never submit it twice.
            let limit=min(packet.endIndex,offset+activity.untilPause*2-window.count)
            let span=submit(packet[offset..<limit])
            guard span.count*2==limit-offset else {return peak}
            var start=span.lowerBound-window.count/2
            activity.recordSubmission(through:span.upperBound)
            while offset<limit {
                let size=activity.windowSamples
                let next=min(limit,offset+size*2-window.count)
                window.append(packet[offset..<next])
                offset=next
                guard window.count==size*2 else {break}
                let samples=start..<(start+size)
                start+=size
                peak=max(peak,analyzeWindow(samples,finalize:finalize))
            }
        }
        return peak
    }
    private func analyzeWindow(_ samples:Range<Int>,finalize:()->Void) -> Double {
        let rms=Self.rms(window)
        if checkingInput && checkLevels.count<100 {checkLevels.append(rms)}
        let (signal,cutoff)=levels.observe(rms,samples:samples.count,activity:activity)
        window.removeAll(keepingCapacity:true)
        let threshold=Int(20*log10(cutoff))
        if abs(lastThreshold-threshold)>=4 {
            lastThreshold=threshold
            MicTrace.shared.event("local_gate_dbfs",threshold)
        }
        observeSpeech(signal,samples:samples,confirmedPrefix:levels.confirmedPrefix,finalize:finalize)
        return rms
    }
    func observeSpeech(_ signal:Bool,samples:Range<Int>,confirmedPrefix:Int=0,finalize:()->Void) {
        let ambient = levels.calibratedQuiet && activity.repeatedEmpty && !explicitlyAddressed &&
            hosted==nil && caption?.engine == .parakeet && !signal
        switch activity.hear(signal,samples:samples,confirmedPrefix:confirmedPrefix,after:sequence) {
        case .began(let turn):
            caption?.beganSpeech(at:activity.latestStart ?? samples.lowerBound)
            MicTrace.shared.event("local_speech")
            VoiceTimeline.mark(.speechStart,turn)
            onLocalSpeech()
        case .quiet(let turn,let flush):
            endSpeech(turn,through:samples.upperBound,flush:flush,ambient:ambient,finalize:finalize)
        case nil:break
        }
    }
    private func endSpeech(_ turn:Int,through end:Int,flush:Bool,ambient:Bool=false,finalize:()->Void) {
        VoiceTimeline.mark(.speechEnd,turn)
        guard flush else {
            if let start=activity.latestStart, start<end {
                discardedPauses.append(start..<end)
                if discardedPauses.count>32 {discardedPauses.removeFirst()}
            }
            if previewTurn == turn {
                revision+=1
                previewJob?.cancel()
                previewJob=nil
                previewTurn=nil
                preview=""
                hearing=false
                if heldTurn==turn {setHeldTurn(nil)}
                onDisplay("Listening","",false)
            } else if heldTurn==turn {setHeldTurn(nil)}
            caption?.discardNoise(through:end)
            return
        }
        if let onset=activity.latestStart {
            // Local results end at the cut, hosted ones at the last voiced sample.
            pauses.append(Pause(id:turn,start:onset,end:end,ambient:ambient))
        }
        MicTrace.shared.event("local_pause")
        let source=inputGeneration
        finalize()
        // DictationTurn can synchronously report the oldest missing correction
        // as this pause arrives. Keep its owner until that callback returns.
        if inputGeneration==source,pauses.count>32 {pauses.removeFirst()}
    }
    func recoverPreview(at now:ContinuousClock.Instant = .now) {
        abandonStalePreview(quiet:activity.idle,at:now)
    }
    /// Ordinary revisions still need quiet. A withdrawn address can outlive
    /// the noisy room's pause detector. Release only its own hold, never a
    /// newer preview or a turn whose final is already being checked.
    func abandonStalePreview(quiet:Bool,at now:ContinuousClock.Instant = .now) {
        guard hearing || holding || previewJob != nil || !preview.isEmpty else {return}
        if let withdrawnAt {
            guard !hearing,previewJob==nil,finalJob==nil,
                  withdrawnAt.duration(to:now) > .seconds(2) else {return}
        } else {
            guard quiet,lastWords.duration(to:now) > .seconds(2) else {return}
            // A received final owns the hold until its checks finish.
            // An older final cannot keep a newer abandoned preview alive.
            if let heldTurn,heldTurn<=sequence,finalJob != nil {return}
        }
        // A subsequent rejected turn can still have its own final pending.
        if withdrawnAt==nil || heldTurn==previewTurn {
            // A replacement preview may still be awaiting verification.
            // Retire its revision without disturbing queued finals.
            revision+=1
            previewJob?.cancel()
            previewJob=nil
            preview = ""
            hearing = false
            previewTurn=nil
        }
        if holding {MicTrace.shared.event("speech_hold_abandoned")}
        setHeldTurn(nil)
    }
    private func emptyCaption(endingAt end:Int,appleMissing:Bool=false) {
        guard !discarded(end) else {return}
        if let retiredThrough,end<=retiredThrough {return}
        if let resolvedCut,end<=resolvedCut.end {
            // Only an explicit missing segment may follow words at this cut.
            guard appleMissing,end==resolvedCut.end,!resolvedCut.missed else {return}
        }
        let active=activity.ownsLatest(endingAt:end) ? activity.speaking : nil
        let boundary=pauses.last(where:{$0.end==end})
        guard let turn=boundary?.id ?? active else {return}
        // Never suppress a missing piece of long speech or a forced cut.
        let ambient = !appleMissing && boundary?.ambient==true &&
            end-(boundary?.start ?? 0) < VoiceExcerpt.rate*8
        resolvedCut=(end,true)
        MicTrace.shared.event("local_empty_final",turn)
        // Retire the acoustic cut now, while it still owns these samples.
        // A newer preview may already be holding an interrupted action.
        if !hasNewerPreview(than:turn) {
            revision+=1
            previewJob?.cancel()
            previewJob=nil
            if activity.ownsLatest(endingAt:end) {
                _=activity.final(endingAt:end)
            }
        }
        // The preceding words may still be in intent classification. A
        // missing middle must reach the composer after them and before
        // any suffix, including when there was no preview for this cut.
        if finalJob == nil {deliverEmpty(through:turn,ambient:ambient)}
        else {scheduleCaption(final:true) { [weak self] in self?.deliverEmpty(through:turn,ambient:ambient) }}
    }
    private func deliverEmpty(through turn:Int,ambient:Bool) {
        let source=inputGeneration
        if ambient && !needsEmptyResult() {
            MicTrace.shared.event("room_rearmed",turn)
            onCalibratedRoom()
        } else {onEmptyResult()}
        guard !done,inputGeneration==source else {return}
        clearPreview(through:turn)
    }
    /// A decoder may return nothing for several consecutive cuts. Resolve
    /// each result by sample position, before awaiting the intent checks.
    private func beginCaption(_ words:String,final:Bool,endingAt end:Int?) -> Int {
        let pause=end.flatMap { sample in pauses.last {sample>$0.start && sample<=$0.end} }
        let latest=activity.ownsLatest(endingAt:end)
        let acousticID=pause?.id ?? (latest ? activity.speaking : nil)
        let turn=max(sequence+1,acousticID ?? 0)
        // A final for an earlier cut cannot cancel a newer preview job.
        if !final || (previewTurn ?? 0)<=turn {
            revision+=1
            previewJob?.cancel()
            previewJob=nil
            if !final {
                previewTurn=turn
                // The first preview can still be waiting on an earlier
                // final or audience check when its quiet grace expires.
                lastWords = .now
            }
        }
        if final {
            if let cut=pause?.end ?? end,cut>(resolvedCut?.end ?? 0) {
                resolvedCut=(cut,false)
            }
            sequence=turn
            beginFinal(words,endingAt:end)
        }
        return turn
    }
    // Empty results have no transcript sequence number. Track the actual
    // tail so an earlier final cannot unlink a queued miss or its successors.
    private func scheduleCaption(final:Bool,_ process:@escaping @MainActor () async -> Void) {
        let prior=finalJob,source=inputGeneration
        if final {finalRevision+=1}
        let ticket=finalRevision,previewStamp=revision
        let job=Task { [weak self] in
            if let prior {await prior.value}
            guard let self,!done,inputGeneration==source,!Task.isCancelled else {return}
            await process()
            guard inputGeneration==source else {return}
            if final,finalRevision==ticket {finalJob=nil}
            if !final,revision==previewStamp {
                previewJob=nil
                // A busy decoder may queue another revision on every pump tick.
                if withdrawnAt != nil {recoverPreview()}
            }
        }
        if final {finalJob=job} else {previewJob=job}
    }
    /// Coalesce provisional revisions and serialize final turns. Neither an
    /// old partial nor a late model result can reach a replacement device.
    private var handledSpeech:(input:UUID,end:Int)?
    // Claim the audio range before awaiting verification. A late callback
    // must never cancel a later preview, run an old action a second time or
    // resurrect a closed turn. Equal words at a *new* position are valid.
    private func claimCaption(through end:Int?,final:Bool)->Bool {
        guard !done else {return false}
        guard let end else {return true}
        guard !discarded(end) else {return false}
        if let retiredThrough,end<=retiredThrough {return false}
        if let handledSpeech,handledSpeech.input==inputGeneration,end<=handledSpeech.end {return false}
        if let resolvedCut,resolvedCut.missed,end<=resolvedCut.end {return false}
        if final {handledSpeech=(inputGeneration,end)}
        return true
    }
    func enqueueCaption(_ words:String,final:Bool,audio:VoiceExcerpt?,endingAt end:Int? = nil) {
        guard claimCaption(through:end,final:final) else {return}
        let turn=beginCaption(words,final:final,endingAt:end)
        let stamp=revision,source=inputGeneration
        let addressed=explicitlyAddressed
        scheduleCaption(final:final) { [weak self] in
            guard let self else {return}
            let check=personalSpeech
            async let likelyPersonal=addressed ? false : check(words)
            async let contextual = Self.contextual(words,final:final)
            let personal=await likelyPersonal
            let evidence=await contextual
            guard !done,source==inputGeneration,!Task.isCancelled,final || revision==stamp else {return}
            let result=VoiceFocus.assess(words,personal:personal)
            if final && result == .conversation {MicTrace.shared.event("side_conversation",turn)}
            deliver(words,final:final,turn:turn,result:result,contextual:evidence)
        }
    }
    func waitForCaptions() async {
        // A callback can deliver the next final while the caller is suspended.
        // Drain to a stable tail before key release retires this input. Never
        // follow a replacement microphone or wait for its first words.
        let source=inputGeneration
        while !done,inputGeneration==source,!Task.isCancelled {
            let final=finalRevision,preview=revision
            await finalJob?.value
            guard !done,inputGeneration==source,!Task.isCancelled else {return}
            if final != finalRevision {continue}
            await previewJob?.value
            if final==finalRevision,preview==revision {return}
        }
    }
    private nonisolated static func contextual(_ text:String,final:Bool) async -> Bool {
        guard final,text.utf8.count<=8192 else {return false}
        return await SpeechAudience.shared.requestedHelp(text)
    }
    private func beginFinal(_ words:String,endingAt end:Int? = nil) {
        // Recognition sees the whole submission, including the tail that
        // has not formed a detector window yet. Retain only its newer samples.
        let tailStart=activity.submitted-window.count/2
        if let end,end>tailStart,end<=activity.submitted {
            window.removeFirst((end-tailStart)*2)
        }
        if let id=activity.final(endingAt:end) {VoiceTimeline.mark(.captionBoundary,id)}
        MicTrace.shared.event("local_final_chars",words.count)
        onLocalEnd()
        VoiceTimeline.mark(.finalText,sequence)
    }
    func receiveCaption(_ words:String,final:Bool,personal:Bool = false,contextual:Bool=false,
                        endingAt end:Int? = nil) {
        guard claimCaption(through:end,final:final) else {return}
        let turn=beginCaption(words,final:final,endingAt:end)
        let result=VoiceFocus.assess(words,personal:personal && !explicitlyAddressed)
        deliver(words,final:final,turn:turn,result:result,contextual:contextual)
    }
    // With names optional, a corrected address may be classified as
    // indirect. Require an explicit address and the same request.
    private func replacedAddress(in words:String)->Bool {
        guard let comma=words.firstIndex(of:",") else {return false}
        let prior=SpokenInstruction(preview)
        guard prior.addressed,!prior.body.isEmpty else {return false}
        let prefix=SpokenInstruction(String(words[..<comma]))
        return !prefix.addressed && prefix.body.count==1 &&
            SpeechPhrase.terms(String(words[words.index(after:comma)...]))==prior.body
    }
    private func deliver(_ words:String,final:Bool,turn:Int,result:VoiceFocus.Result,contextual:Bool=false) {
        guard !done else {return}
        requestInContext=final && result == .pass && contextual
        defer {requestInContext=false;acceptedDirective=nil}
        if (previewTurn ?? 0)<=turn {lastWords = .now}
        let policy:Reception
        if result == .pass {
            policy=reception?(words,false) ?? Reception(accept:true,hold:true)
        }
        else {policy=Reception(accept:false,hold:false)}
        // A short turn can reach its final before any preview passes the
        // intent checks. Interrupt the old reply before dispatch.
        if policy.accept && !hearing {
            let source=inputGeneration
            onBarge()
            guard !done,inputGeneration==source else {return}
        }
        if !final {
            if policy.accept {
                withdrawnAt=nil
            } else if !explicitlyAddressed,heldTurn==turn,withdrawnAt==nil,
                      policy.rejection == .name || policy.rejection == .reported || result == .conversation ||
                      ((policy.rejection == .indirect || policy.rejection == .background) && replacedAddress(in:words)) {
                // Repeated rejections must not restart the grace period.
                withdrawnAt=lastWords
            }
            preview = policy.accept ? words : ""
            hearing = policy.accept
            if !explicitlyAddressed,caption?.hosted==nil,caption?.engine == .parakeet {
                activity.offerFinish(hearing,for:turn)
            }
            if hearing {onPreview()}
            if hearing && policy.hold {setHeldTurn(turn)}
            onDisplay(hearing ? "Hearing you" : "Listening",preview,hearing)
            return
        }
        if policy.accept {
            MicTrace.shared.event("local_dispatch",turn)
            if requestInContext {MicTrace.shared.event("request_in_context",turn)}
            acceptedDirective=policy.directive
            onWords(turn,words)
        } else {
            onDeclined(result,policy.rejection)
            if let reason=policy.rejection {MicTrace.shared.event(reason.event,turn)}
            // Conflicting audience and request evidence can prompt the
            // user to address us. It never authorizes a task.
            let ambiguous=result == .conversation && contextual && !SpokenInstruction(words).reported
            if policy.rejection == .indirect || ambiguous {onMiss()}
            if policy.rejection == .name {
                let instruction=SpokenInstruction(words)
                if !instruction.reported && (instruction.direct || contextual) {onNameRequired()}
            }
            // The owner of a held recording also needs to invalidate a
            // rejected middle phrase. Pass only the reason, never its text.
            if result != .pass {onFocusMiss(result)}
            VoiceTimeline.mark(.rejected,turn)
        }
        clearPreview(through:turn)
    }
    private func clearPreview(through turn:Int) {
        guard !done else {return}
        if hasNewerPreview(than:turn) {
            // A newer ordinary caption owns the display, but may never
            // have asked to keep the interrupted action on hold.
            if let heldTurn,heldTurn<=turn {setHeldTurn(nil)}
            return
        }
        previewTurn=nil
        preview=""
        hearing=false
        setHeldTurn(nil)
        onDisplay("Listening","",false)
    }
    static func hasSignal(_ pcm:Data) -> Bool {rms(pcm) > 32.0/32768}
    static func rms(_ pcm:Data) -> Double {
        pcm.withUnsafeBytes { raw in
            var power = 0.0
            for i in stride(from:0,to:max(0,raw.count-1),by:2) {
                let x = Double(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:i,as:Int16.self)))
                power += x*x
            }
            return sqrt(power / Double(max(1,raw.count/2)))/32768
        }
    }
    private func abort(_ reason:String) {stop();onError(reason)}
    func stop() {
        guard !done else {return}
        done = true
        detachDecoder()
        VoiceTimeline.mark(.stopped)
    }
}
