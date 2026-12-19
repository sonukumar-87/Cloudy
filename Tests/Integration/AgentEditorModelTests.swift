#if SWIFT_PACKAGE
import Testing
@testable import AssistantCore
@testable import DesktopAssistant

@MainActor struct AgentEditorModelTests {
    private let catalog = CompatibleEndpoint.Catalog(text: ["vendor/text", "vendor/both"], images: ["vendor/both"])

    @Test func manualTextOnlyIDConflictsWithImagesButWorksForTextWindowAgents() throws {
        let endpoint = try CompatibleEndpoint(baseURL: CompatibleEndpoint.openRouterBaseURL)
        let model = "  vendor/text\n"
        #expect(AgentEditor.imageMismatch(model: model, vision: true, endpoint: endpoint, catalog: catalog))
        #expect(!AgentEditor.imageMismatch(model: model, vision: false, endpoint: endpoint, catalog: catalog))
    }

    @Test func refreshRechecksTheSameIDWithoutAToggle() throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://openrouter.ai:443/api/v1/")
        let updated = CompatibleEndpoint.Catalog(text: ["vendor/both"], images: [])
        let model = "vendor/both"
        #expect(!AgentEditor.imageMismatch(model: model, vision: true, endpoint: endpoint, catalog: catalog))
        #expect(AgentEditor.imageMismatch(model: model, vision: true, endpoint: endpoint, catalog: updated))
    }

    @Test func unknownManualIDsAndMissingCatalogStayUsable() throws {
        let endpoint = try CompatibleEndpoint(baseURL: CompatibleEndpoint.openRouterBaseURL)
        #expect(!AgentEditor.imageMismatch(model: "vendor/manual", vision: true, endpoint: endpoint, catalog: catalog))
        #expect(!AgentEditor.imageMismatch(model: "vendor/text", vision: true, endpoint: endpoint, catalog: nil))
    }

    @Test func otherEndpointsDoNotInheritOpenRouterRestrictions() throws {
        let endpoint = try CompatibleEndpoint(baseURL: "https://example.org/api/v1")
        #expect(!AgentEditor.imageMismatch(model: "vendor/text", vision: true, endpoint: endpoint, catalog: catalog))
    }
}
#endif
