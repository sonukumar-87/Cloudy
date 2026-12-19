import AssistantCore
import AssistantControl
import Foundation
import CryptoKit
import NaturalLanguage
import Accelerate

/// Captured once, at the beginning of a task. A model disappearing or an
/// endpoint going offline must not silently route that task to another host.
@MainActor struct AgentRoute {
    let owner:UUID
    let profiles:AgentProfiles
    let custom:AgentProfile?
    let localHelper:AgentProfile?
    let smartHelper:AgentProfile?
    let model:String
    private let eligibleModel:Bool
    let speed:String
    let reasoning:String?
    let id:UUID=UUID()
    var context:UUID {
        guard let entry=custom else {return owner}
        // Editing an entry in place must never forward an old provider's
        // encrypted notes and task history to a different destination.
        let scope=[owner.uuidString,entry.id.uuidString,entry.baseURL,entry.model].joined(separator:"\u{0}")
        let digest=SHA256.hash(data:Data(scope.utf8))
        return digest.withUnsafeBytes {UUID(uuid:$0.loadUnaligned(as:uuid_t.self))}
    }
    var vision:Bool {custom?.vision ?? true}
    var local:Bool {custom?.runsLocally ?? false}
    var title:String {custom?.name ?? "OpenAI"}

    // A nil profile is the built-in hosted provider. A loopback URL can
    // also name a cloud model, so use the profile's full locality check.
    static func requireProvider(_ entry:AgentProfile?, localOnly:Bool) throws {
        guard !localOnly || entry?.runsLocally == true else {throw WindowPlanError.localOnly}
    }

    // Keep the task's original endpoint, but consult the live policy at each
    // dispatch and again after any suspension for credential retrieval.
    func checkDispatch() throws {
        profiles.reloadIfChanged()
        try Self.requireProvider(custom,localOnly:profiles.localOnly)
        if let custom, !profiles.entries.contains(custom) {throw WindowPlanError.missing}
        guard eligibleModel else {throw ComposerFailure.model}
    }

    // Refresh before capturing the main destination. A later helper lookup
    // cannot fix a stale nil selection, which would route to the OpenAI API.
    init(store:SettingsStore,profiles:AgentProfiles) {
        profiles.reloadIfChanged()
        self.init(store:store,profiles:profiles,custom:profiles.selected)
    }

    init(store:SettingsStore,profiles:AgentProfiles,custom:AgentProfile?) {
        self.owner=store.profile
        self.profiles=profiles
        self.custom=custom
        smartHelper=profiles.smartHelper(owner:store.profile,primary:custom)
        localHelper=smartHelper == nil ? profiles.helper(owner:store.profile,primary:custom) : nil
        let selected=custom?.model ?? store.value("agent")
        model=selected
        // Restored IDs can predate role checks. Custom servers own their model names.
        eligibleModel=custom != nil || ModelCatalog.matches(selected,role:"agent")
        speed=custom == nil ? store.value("speed") : "Standard"
        reasoning=custom == nil ? store.reasoning : nil
    }

    nonisolated static let helperInstructions = """
    Classify one short Mac request. Return exactly one line:
    shortcut TITLE (only when asked which keys perform an operation, infer its standard Mac menu title, e.g. shortcut Zoom In)
    window left|right|top|bottom|top-left|top-right|bottom-left|bottom-right|fill|center (pick one)
    openApp NAME (one explicitly named application)
    pass
    Use pass for other questions, negation, ambiguity, conditions, multiple actions, or anything requiring screen or conversation context. No explanations.
    """

    /// Only the current request crosses this boundary. Never send the primary
    /// trial, history, screen pixels, app names from the scene or a bearer key.
    func localProposal(_ goal:String) async throws -> String? {
        guard let entry=localHelper else {throw AgentFailure.cancelled}
        return try await propose(entry,goal,instructions:Self.helperInstructions,smart:false)
    }

    // The local helper never receives a screen, private task history, or a key.
    // A small, independently checkable selection can use numbered labels.
    // Skip cold launches entirely. The next eligible task can use the warm worker.
    func smartReply(_ goal:String,choice:LocalDesktopPrompt? = nil) async throws -> String? {
        guard let entry=smartHelper,entry == .onDevice,!profiles.coolingDown(entry),
              let runtime=entry.runtime else {return nil}
        try checkDispatch()
        guard profiles.smartHelper(owner:owner,primary:custom)==entry else {throw AgentFailure.cancelled}
        guard runtime.available else {runtime.prewarm();return nil}
        if let choice {
            guard choice.kind == .choose || choice.kind == .editor,
                  choice.labelsOnly,choice.input.utf8.count<=1536 else {return nil}
            return try await propose(entry,choice.input,instructions:choice.instructions,smart:true)
        }
        guard Self.smallIntent(goal) else {return nil}
        return try await propose(entry,goal,instructions:Self.helperInstructions,smart:true)
    }

    // Eligibility for a text-only proposal, never authority to act. The proposed
    // command must subsequently agree with the complete goal and observed host.
    static func smallIntent(_ goal:String)->Bool {
        guard let words=NativeShortcut.words(goal),(2...10).contains(words.count),
              let lead=words.first,!AgentEvidence.hasMoreSteps(goal),!SpokenInstruction(goal).reported,
              AgentPolicy.sensitive.isDisjoint(with:words),
              Set(words).isDisjoint(with:["if","unless","except","not","never","don't","without","it",
                  "that","this","these","those","screen","display","selected","visible","highlighted",
                  "image","picture","profile","account","once","again","twice","or","while","when","&"]),
              LogRedactor.clean(goal)==goal else {return false}
        if words.contains("shortcut") {return LiveMenu.shortcutTitle(goal) != nil}
        return ["open","launch","activate","focus","start","switch","bring"].contains(lead)
    }

    private func propose(_ entry:AgentProfile,_ goal:String,instructions:String,smart:Bool) async throws -> String? {
        func current()->Bool {
            let selected=smart ? profiles.smartHelper(owner:owner,primary:custom) : profiles.helper(owner:owner,primary:custom)
            return selected==entry
        }
        guard entry.runsLocally,let endpoint=try? CompatibleEndpoint(baseURL:entry.baseURL),
              endpoint.isLocal,current() else {throw AgentFailure.cancelled}
        try Task.checkCancellation()
        MicTrace.shared.event("local_model_dispatch")
        let answer:String?
        do {
            answer = try await withThrowingTaskGroup(of:String.self) { group in
                group.addTask {
                    try await endpoint.stream(key:nil,model:entry.model,instructions:instructions,
                                              input:goal,images:[],localThinking:smart ? false:nil) { _ in try Task.checkCancellation() }
                }
                group.addTask {
                    try await Task.sleep(for:.milliseconds(450))
                    throw CompatibleEndpoint.Failure.unavailable
                }
                defer {group.cancelAll()}
                return try await group.next()
            }
        } catch {
            try Task.checkCancellation()
            profiles.deferHelper(entry)
            answer=nil
        }
        try Task.checkCancellation()
        guard current() else {throw AgentFailure.cancelled}
        return answer
    }

    func compatible(_ trial:TextTrial,localThinking:Bool=false,delta:ComposerSession.Delta?) async throws -> String {
        try checkDispatch()
        guard let entry=custom,let instructions=trial.agentInstructions else {throw WindowPlanError.missing}
        if entry == .codex {
            let reply=try await CodexPlanner.run(trial,delta:delta)
            try Task.checkCancellation()
            try checkDispatch()
            return reply
        }
        let server=try CompatibleEndpoint(baseURL:entry.baseURL)
        if let runtime=entry.runtime {try await runtime.ready()}
        let key = server.isLocal ? nil : try await profiles.key(for:entry)
        try Task.checkCancellation()
        try checkDispatch()
        if entry.vision {
            let frames=trial.orderedImages
            guard trial.earlierImages.count<=2, trial.earlierImages.isEmpty || trial.image != nil,
                  frames.allSatisfy({$0.count>4 && $0.starts(with:[255,216]) && $0.suffix(2)==Data([255,217])}),
                  frames.reduce(0,{$0+$1.count})<=4*1024*1024 else {throw ComposerFailure.invalid}
        }
        if !local {try AgentBudget.shared.reserve()}
        MicTrace.shared.event(local ? "local_model_dispatch" : "model_dispatch")
        let start=DispatchTime.now().uptimeNanoseconds
        return try await server.stream(key:key,model:entry.model,instructions:instructions,input:trial.text,
                                      images:entry.vision ? trial.orderedImages : [],
                                      localThinking:entry.managedQwen ? localThinking:nil) { part in
            try Task.checkCancellation()
            guard let delta else {return}
            await delta(part,Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000))
        }
    }

    var windowEffort:String {
        if let reasoning {return reasoning}
        if custom != nil {return AgentLoop.ordinaryEffort(model:model)}
        return AgentLoop.automaticEffort(profile:owner,model:model,speed:speed)
    }

    func runWindow(_ request:String,instructions:String,image:Data) async throws -> String {
        try checkDispatch()
        if custom?.managedQwen == true {return try await LocalWindowPlanner.run(request,image:image,route:self)}
        let trial=TextTrial(model:model,text:request,speed:speed,effort:windowEffort,
                            image:vision && !image.isEmpty ? image:nil,agentInstructions:instructions)
        if custom != nil {return try await compatible(trial,delta:nil)}
        let availability=await CredentialVault(profile:owner).state()
        try Task.checkCancellation()
        try checkDispatch()
        guard availability == .present else {throw CredentialIssue.missing}
        try AgentBudget.shared.reserve()
        var result=""
        _=try await CredentialVault(profile:owner).trial(trial) { delta,_ in
            if result.utf8.count<=16_384 {result+=delta}
        }
        return result
    }
}

/// Reuse the embedding prewarmed at launch. Only fixed examples are cached.
/// Similarity ranks intent, never app names, input events or menu targets.
actor LocalWindowIntent {
    static let shared=LocalWindowIntent()
    private var embedding:NLEmbedding?
    private var loaded=false
    enum Proposal: Equatable, Sendable {
        case application(name:String, bundleID:String)
        case shortcut(String)
        case menu(NativeShortcut)
    }
    private var activation=[[Double]](), other=[[Double]]()
    private var commands=[(title:String, vectors:[[Double]], vocabulary:Set<String>)]()
    private static let concepts:[(String,[String])] = [
        ("Zoom In",["enlarge this page","make the page bigger","increase page magnification","magnify the page"]),
        ("Zoom Out",["shrink this page","make the page smaller","decrease page magnification","reduce the zoom"]),
        ("New Tab",["open a blank tab","create another browser tab","get a fresh tab"]),
        ("Next Tab",["switch to the next tab","move one tab forward"]),
        ("Previous Tab",["switch to the previous tab","move one tab back"]),
        ("Find",["search the document","find words on this page"]),
        ("Select All",["highlight all text","select everything"]),
        ("Copy",["copy selected text","copy the highlighted selection"]),
        ("Paste",["insert the clipboard contents","paste copied text"]),
        ("Undo",["reverse my last edit","undo the last change"]),
        ("Redo",["redo the last change","repeat the undone edit"])
    ]
    private func vector(_ words:String)->[Double]? {
        guard let raw=embedding?.vector(for:words) else {return nil}
        let length=sqrt(vDSP.sumOfSquares(raw))
        return length>0 ? vDSP.divide(raw,length):nil
    }
    func prepare() {
        if !loaded {
            loaded=true
            embedding=NLEmbedding.sentenceEmbedding(for:.english)
            activation=["launch the application","open application","bring application to the front",
                        "switch to the application","pull up the application","activate application",
                        "focus application","bring up application","return to the application"].compactMap(vector)
            other=["hide application","remove application","quit application","close application",
                   "explain the application","change application settings"].compactMap(vector)
            commands=Self.concepts.map { title,samples in
                let descriptions=[title.lowercased()]+samples
                let terms=Set(descriptions.flatMap{$0.split(separator:" ").map(String.init)})
                return (title,descriptions.compactMap(vector),terms)
            }
        }
    }
    private func score(_ query:[Double],_ samples:[[Double]]) -> Double {
        samples.reduce(-1) {max($0,vDSP.dot(query,$1))}
    }

    /// Mask the literal object for classification. Every word outside that
    /// slot must belong to the focus instruction. Never use a fuzzy app match.
    private func application(_ words:[String]) -> Proposal? {
        var target=words.dropFirst()
        while let part=target.first,["to","up","over","the","back"].contains(part) {target=target.dropFirst()}
        let start=target.startIndex
        if target.suffix(3).elementsEqual(["to","the","front"]) {target=target.dropLast(3)}
        else if target.suffix(2).elementsEqual(["to","front"]) {target=target.dropLast(2)}
        else if target.last=="forward" {target=target.dropLast()}
        if target.last=="app" {target=target.dropLast()}
        guard (1...6).contains(target.count) else {return nil}
        var masked=words
        masked.replaceSubrange(start..<target.endIndex,with:["application"])
        guard let query=vector(masked.joined(separator:" ")) else {return nil}
        let confidence=score(query,activation)
        let name=target.joined(separator:" ")
        guard confidence>=0.72,confidence-score(query,other)>=0.07,
              let url=InstalledApp.resolve(name),let id=Bundle(url:url)?.bundleIdentifier,
              InstantCommand.allowed(id) else {return nil}
        return .application(name:name,bundleID:id)
    }

    private static let larger:Set<String>=["enlarge","bigger","larger","magnify","increase","in"]
    private static let smaller:Set<String>=["shrink","smaller","reduce","decrease","out"]

    /// Opposite directions can have nearly identical embedding scores.
    /// A unit change is unambiguous only when both the scope and axis are
    /// explicit. Multiple steps, targets, percentages and corrections stay
    /// with the planner.
    static func singlePageStep(_ words:[String])->NativeShortcut? {
        guard (3...12).contains(words.count),
              let first=words.first,["zoom","make","enlarge","magnify","shrink","reduce","increase","decrease"].contains(first),
              let last=words.last,["level","step","increment","notch"].contains(last) else {return nil}
        var core=words.dropLast()
        if core.last=="zoom" {core=core.dropLast()}
        if core.suffix(2).elementsEqual(["a","single"]) {core=core.dropLast(2)}
        else if core.last=="one" || core.last=="1" {core=core.dropLast()}
        else {return nil}
        if core.last=="by" {core=core.dropLast()}
        let terms=Set(core)
        let scope:Set<String>=["page","webpage","zoom","magnification"]
        let joiners:Set<String>=["make","the","this","current","web","browser","of","on","my"]
        let axis=terms.intersection(larger.union(smaller))
        guard axis.count==1,!scope.isDisjoint(with:terms),terms.isSubset(of:scope.union(axis).union(joiners)),
              terms.contains("zoom") || terms.isDisjoint(with:["in","out"]) else {return nil}
        return axis.isDisjoint(with:larger) ? .zoomOut:.zoomIn
    }

    func propose(_ words:[String], menus:Bool) -> Proposal? {
        guard (2...14).contains(words.count),words.allSatisfy({$0.allSatisfy{$0.isLetter || $0.isNumber || $0=="-"}}),
              Set(words).isDisjoint(with:["no","not","never","dont","without","except","instead","unless",
                                          "if","when","until","or","but","then","also","and","before","after"])
        else {return nil}
        let lookup=words.contains {["shortcut","hotkey","key","keys","keystroke","keyboard"].contains($0)}
        if !lookup,let first=words.first,["open","start","launch","activate","focus","switch","bring","pull","return"].contains(first),
           !words.contains("tab") {
            prepare()
            return application(words)
        }
        guard menus else {return nil}
        let focus=words.drop {["what","which","how","do","i","is","the","can","use","with","a","to","for",
                               "shortcut","hotkey","keys","key","keystroke","keyboard","press","should"].contains($0)}
        guard !focus.isEmpty else {return nil}
        let terms=Set(focus)
        // Opposites are close in embedding space. Require direction and
        // scope independently, and never infer an edit from similarity.
        let page:Set<String>=["page","webpage","view","zoom","magnification"]
        let modifiers:Set<String>=["make","the","a","this","current","web","browser","of","on","to","my","it","size"]
        let bigger=Self.larger,smaller=Self.smaller
        let zoom=terms.isSubset(of:page.union(modifiers).union(bigger).union(smaller)) && !terms.isDisjoint(with:page)
        guard lookup || zoom else {return nil}
        prepare()
        guard let query=vector(focus.joined(separator:" ")) else {return nil}
        let ranked=commands.map { ($0.title,score(query,$0.vectors),$0.vocabulary) }.sorted{$0.1>$1.1}
        guard let (title,best,vocabulary)=ranked.first,best>=0.72,best-(ranked.dropFirst().first?.1 ?? 0)>=0.045 else {return nil}
        if title=="Zoom In" || title=="Zoom Out" {
            let up=title=="Zoom In"
            guard zoom,terms.isDisjoint(with:up ? smaller:bigger),!terms.isDisjoint(with:up ? bigger:smaller),
                  terms.contains("zoom") || terms.isDisjoint(with:["in","out"]) else {return nil}
            if !lookup {
                guard let first=words.first,["zoom","make","enlarge","magnify","shrink","reduce","increase","decrease"].contains(first)
                else {return nil}
                return .menu(up ? .zoomIn:.zoomOut)
            }
        } else {
            // A close vector cannot discard a qualifier (e.g. private tab),
            // reverse next/previous or mistake Cut for Copy.
            let details=terms.subtracting(modifiers).subtracting(["lets","me","go","that","using"])
            guard lookup,!details.isEmpty,details.isSubset(of:vocabulary),
                  !terms.isDisjoint(with:Set(title.lowercased().split(separator:" ").map(String.init))
                    .union(["highlight","everything","reverse","repeat","clipboard","search","fresh","another","forward","back"])) else {return nil}
        }
        return .shortcut(title)
    }
}
