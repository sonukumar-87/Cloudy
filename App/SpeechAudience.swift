import NaturalLanguage
import Accelerate
import Foundation

/// Speaker matching answers "whose voice?" independently. Here the Mac's
/// local sentence embedding estimates whether that person is asking the
/// computer or talking with a colleague. No text is retained or transmitted.
actor SpeechAudience {
    static let shared=SpeechAudience()
    private var loaded=false
    private var model:NLEmbedding?
    private var personal=[[Double]]()
    private var device=[[Double]]()
    private var descriptions=[[Double]]()

    private static let conversation=[
        "Can you come over to my desk for a minute",
        "Would you mind closing the door on your way out",
        "Are you going to lunch with us today",
        "Can you get us two coffees please",
        "Please bring me a glass of water",
        "I need you to call me back when you get home",
        "Will you join our meeting this afternoon",
        "I need to leave for the office",
        "Are you free to chat after lunch",
        "Please come sit next to me",
        "Where have you been all morning",
        "How was your weekend",
        "Why are you still here",
        "What did you do yesterday",
        "Can we talk about it in person",
        "Can you pass me that please",
        "Please give it to him later",
        "You guys should leave now",
        "Tell the team I will be there in ten minutes",
        "What time are we meeting today",
        "Can you send me your presentation when you are ready",
        "Have you finished the slides I asked you to make",
        "Is everyone here for the call",
        "I want to talk to you about your work",
        "Can you take a look at my laptop later",
        "Did you hear what he just said",
        "Hold on a minute I am talking to someone",
        "Don't forget to bring your badge tomorrow",
        "Can you move your chair a little",
        "How are you doing today",
        "Please answer your phone",
        "Close the window it is cold in here",
        "Give me a moment I am on a call",
        "Did you remember to get the printouts",
        "What are you doing this evening",
        "Let's get going we are already late"
    ]
    private static let instructions=[
        "Open a new tab in my browser",
        "Go back to the previous tab",
        "Zoom in on the current page",
        "Bring up the webcam",
        "Close this window and open Chrome",
        "Switch to my work account",
        "Click on the profile picture",
        "Read the selected text aloud",
        "Can you help me write a message",
        "Get the latest weather forecast",
        "Create a note with my shopping list",
        "Open Notes and type this for me",
        "Search for a new video",
        "Find the document on my Mac",
        "Can you show me how to do this",
        "Why is this not working on my screen",
        "What does the error message mean",
        "Tell me the time in London",
        "Take a screenshot",
        "Put a circle around the button",
        "Play chess and win the match",
        "Follow the instructions on the screen",
        "Draw a star in the corner",
        "I need a new spreadsheet",
        "When is the next meeting on my calendar",
        // Contrast the owner's availability with invitations addressed to
        // someone else. No app, date or action is selected by this classifier.
        "Am I available tomorrow afternoon",
        "Do I have any time before the next meeting",
        "Am I free on Tuesday morning",
        "Check next Monday and see if I have a spare hour",
        "Find a time when I am not busy",
        "How much time do I have before work",
        "Please schedule a meeting for tomorrow afternoon",
        "Can you explain this chart to me",
        "Can you summarize this page",
        "Can you join this Zoom call for me",
        "Translate the highlighted paragraph",
        "Write an email about the team lunch",
        "Make a list of what we discussed",
        "How do I change this setting",
        "After this open the other app",
        "Go faster",
        "What's the time right now",
        "What's the forecast outside",
        "Draw a picture of a cup of water",
        "What can you see on the display",
        "How much does this cost",
        "Are you able to hear me",
        "Stop the task and open a new tab",
        "Resize the active window to the left half of the screen",
        "This is still the wrong size, please fix it",
        "Put the two windows side by side",
        "Edit the selected part of this document",
        "Turn these objects into a single group",
        "Apply this effect to the current selection",
        "Could you transform the highlighted clip on the timeline",
        "Insert another item in the current file",
        "Move that to the other side of the display",
        "I asked you to change this on my computer",
        "Please finish the job you started",
        "Can you do the same thing in the other window",
        "The right side please"
    ]
    private static let observations=[
        "I usually open that app on my computer",
        "We were talking about a problem with a browser",
        "He told me to resize the window",
        "My coworker asked if I could open a document",
        "I was using the screen to show the presentation yesterday",
        "I was explaining how we work on our computer",
        "I am watching someone on a video",
        "She said that she needs help with this",
        "I told my friend I would do that later",
        "We still need to discuss that with him",
        "That is how I did it last time",
        "I was just talking to the person next to me"
    ]

    func prepare() {
        guard !loaded else {return}
        loaded=true
        model=NLEmbedding.sentenceEmbedding(for:.english)
        personal=Self.conversation.compactMap(vector)
        device=Self.instructions.compactMap(vector)
        descriptions=Self.observations.compactMap(vector)
    }
    private func vector(_ text:String)->[Double]? {
        guard let embedding=model?.vector(for:text.lowercased()) else {return nil}
        let norm=sqrt(vDSP.sumOfSquares(embedding))
        guard norm>0 else {return nil}
        return vDSP.divide(embedding,norm)
    }
    func scores(_ words:String)->(personal:Double,device:Double)? {
        prepare()
        guard let v=vector(words),!personal.isEmpty,!device.isEmpty else {return nil}
        func nearby(_ list:[[Double]])->Double {
            let scores=list.map{vDSP.dot($0,v)}.sorted(by:>)
            return 0.65*scores[0]+0.35*(scores.prefix(3).reduce(0,+)/Double(min(3,scores.count)))
        }
        return (nearby(personal),nearby(device))
    }

    /// Recover a request the short imperative grammar cannot recognize. This
    /// never selects an app, keyboard command, coordinate or replacement goal.
    /// Compare the whole turn and its request-bearing clauses locally. A
    /// computer noun by itself is not evidence that the owner is addressing us.
    func requestedHelp(_ words:String) -> Bool {
        let speech=SpokenInstruction(words)
        guard !speech.reported,!speech.body.isEmpty,!speech.direct else {return false}
        let clauses=speech.requestClauses
        let full=speech.body
        // Check whole sentences even if the action is an unfamiliar verb.
        // A reported or quoted instruction is left attached to its speaker.
        let sentences=words.split(whereSeparator:{".!?\n".contains($0)}).dropFirst().suffix(5)
            .map { SpeechPhrase.terms(String($0)).prefix(28).joined(separator:" ") }
        let parts=[full.prefix(28).joined(separator:" ")] + clauses + sentences +
            (full.count>28 ? [full.suffix(28).joined(separator:" ")] : [])
        for (index,part) in parts.enumerated() {
            if Task.isCancelled {return false}
            let fragment=SpokenInstruction(part)
            let terms=fragment.body
            guard !terms.isEmpty,!fragment.reported else {continue}
            let prompt=index>0 && index<=clauses.count
            let topic=terms.contains(where:Self.computer.contains)
            let deictic=terms.contains(where:{["this","that","these","those","it","current","active"].contains($0)})
            let direct=fragment.direct || prompt
            guard topic || deictic || direct else {continue}
            let narration=["i","we","they","he","she","my","our","his","her","their","yesterday"].contains(terms[0])
            if narration && !prompt && !fragment.direct {continue}
            if topic && (prompt || fragment.direct) {return true}
            if !narration,topic || deictic,Self.isInstruction(terms) {return true}
            guard let score=scores(part),let v=vector(part) else {continue}
            let statement=descriptions.map{vDSP.dot($0,v)}.max() ?? 0
            let margin=score.device-max(score.personal,statement)
            if score.device >= 0.39 && margin >= (prompt ? 0.015 : 0.065) {return true}
        }
        return false
    }
    private static func isInstruction(_ terms:[String])->Bool {
        guard terms.count>=2 else {return false}
        let text=terms.prefix(14).joined(separator:" ")
        let tagger=NLTagger(tagSchemes:[.lexicalClass])
        tagger.string=text
        tagger.setLanguage(.english,range:text.startIndex..<text.endIndex)
        let (tag,_)=tagger.tag(at:text.startIndex,unit:.word,scheme:.lexicalClass)
        return tag == .verb
    }
    private static let computer:Set<String>=["screen","display","tab","tabs","browser","app","mac","cursor","file","files","spreadsheet",
        "shortcut","keyboard","webcam","webpage","document","url","account","desktop","profile","chrome","safari","youtube",
        "zoom","highlight","selected","selection","page","note","notes","email","calculator","calendar","screenshot",
        "timeline","playhead","layer","artboard","clip","window","windows","toolbar","sidebar","canvas","paragraph"]

    /// No operating system capability or words are inferred here. Explicit
    /// address and session controls take precedence over sentence similarity.
    func soundsPersonal(_ words:String) -> Bool {
        let command=SpokenInstruction(words)
        guard !command.addressed,!command.microphoneCheck else {return false}
        if command.reported {return true}
        switch command.plan {
        case .cancel,.clear,.end,.pace,.resume,.pause:return false
        default:break
        }
        let terms=command.body
        guard terms.count>=2 else {return false}
        // A question in a user's message or drawing prompt is content.
        if ["write","type","dictate","translate","summarize","summarise","draw","sketch","explain","label",
            "search","annotate","underline","paste","format","highlight","click","scroll","zoom","press"].contains(terms.first ?? "") ||
            terms.contains("drawing") {return false}
        if terms.starts(with:["you","guys"]) || terms.starts(with:["are","we"]) ||
            terms.starts(with:["can","we","talk"]) || terms.starts(with:["what","time","are","we"]) ||
            terms.starts(with:["is","everyone"]) || terms.starts(with:["are","you","free"]) {return true}
        // Window can also mean the room's window. Let the audience model
        // consider the sentence before treating that noun as app context.
        if terms.contains(where:{$0 != "window" && Self.computer.contains($0)}) {return false}
        if terms.count<3 || !words.unicodeScalars.allSatisfy({$0.value<0x300 || !CharacterSet.letters.contains($0)}) {return false}
        guard let affinity=scores(String(words.prefix(360))) else {return false}
        return affinity.personal>=0.46 && affinity.personal-affinity.device>0.065
    }
}
