import AssistantCore
import Foundation
import CryptoKit

/// Captured once, at the beginning of a task. A model disappearing or an
/// endpoint going offline must not silently route that task to another host.
@MainActor struct AgentRoute {
    let owner:UUID
    let profiles:AgentProfiles
    let custom:AgentProfile?
    let model:String
    let speed:String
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

    init(store:SettingsStore,profiles:AgentProfiles,custom:AgentProfile?) {
        self.owner=store.profile
        self.profiles=profiles
        self.custom=custom
        model=custom?.model ?? store.value("agent")
        speed=custom == nil ? store.value("speed") : "Standard"
    }

    func compatible(_ trial:TextTrial,delta:@escaping ComposerSession.Delta) async throws -> String {
        guard let entry=custom,let instructions=trial.agentInstructions,
              profiles.entries.contains(entry) else {throw WindowPlanError.missing}
        let server=try CompatibleEndpoint(baseURL:entry.baseURL)
        let key=try await profiles.key(for:entry)
        try Task.checkCancellation()
        guard profiles.entries.contains(entry) else {throw WindowPlanError.missing}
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
                                      images:entry.vision ? trial.orderedImages : []) { part in
            try Task.checkCancellation()
            await delta(part,Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000))
        }
    }

    func runWindow(_ request:String,instructions:String,image:Data) async throws -> String {
        let trial=TextTrial(model:model,text:request,speed:speed,effort:AgentLoop.ordinaryEffort(model:model),
                            image:vision ? image:nil,agentInstructions:instructions)
        if custom != nil {return try await compatible(trial) { _,_ in }}
        guard await CredentialVault(profile:owner).state() == .present else {throw CredentialIssue.missing}
        try Task.checkCancellation()
        try AgentBudget.shared.reserve()
        var result=""
        _=try await CredentialVault(profile:owner).trial(trial) { delta,_ in
            if result.utf8.count<=16_384 {result+=delta}
        }
        return result
    }
}
