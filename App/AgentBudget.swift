import SwiftUI
import Observation

/// A per-launch ceiling for paid agent requests. Count a dispatch
/// even if the network disconnects before the response reaches the client.
@MainActor @Observable final class AgentBudget {
    static let shared = AgentBudget()
    var ceiling = 0
    private(set) var used = 0
    func reserve() throws {
        guard ceiling == 0 || used < ceiling else { throw AgentFailure.limit }
        used += 1
    }
}

struct AgentBudgetPicker:View {
    @Bindable var budget = AgentBudget.shared
    var body:some View {
        HStack {
            VStack(alignment:.leading) {
                Text("Agent calls this launch").font(.body)
                Text("\(budget.used) used this launch").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Agent call limit",selection:$budget.ceiling) {
                Text("Unlimited").tag(0)
                ForEach(Array(1...20)+[50,100],id:\.self) { Text("\($0) calls").tag($0) }
            }.labelsHidden().fixedSize().accessibilityIdentifier("agent.limit")
        }.padding(.vertical,8)
    }
}
