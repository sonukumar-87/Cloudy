import Foundation
import Testing
@testable import AssistantCore

@MainActor
struct PreferencesTests {
    private func isolated(_ body: (SettingsStore, UserDefaults) throws -> Void) rethrows {
        let name = "local.desktopassistant.unittest." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        try body(SettingsStore(defaults: defaults), defaults)
    }

    @Test func launcherOptionsIncludeModelChoiceForUnsupportedSpeeds() {
        isolated { store, _ in
            #expect(ComposerOption.allCases.count == 6)
            #expect(ComposerOption.height == 263)
            #expect(ComposerOption.next(after:.screen,direction:1,in:store) == .agents)
            #expect(ComposerOption.next(after:nil,direction:1,in:store) == .standard)
            #expect(ComposerOption.next(after:.standard,direction:-1,in:store) == .settings)
            #expect(ComposerOption.next(after:.settings,direction:1,in:store) == .standard)
            #expect(ComposerOption.next(after:.fast,direction:1,in:store) == .ultra)
            #expect(store.set("speed", "Fast"))
            #expect(!store.set("speed", "Ultrafast"))
            #expect(store.value("speed") == "Fast")
            #expect(store.set("speed","Standard"))
        }
    }

    @Test func reloadRestoresOnlyVisibleTabs() {
        isolated { store, defaults in
            #expect(store.pages == [.general, .mac, .record, .appearance])
            #expect(store.set("developer", "1"))
            store.page = .developer
            let second = SettingsStore(defaults: defaults)
            #expect(second.page == .developer)
            #expect(second.profile == store.profile)
            #expect(second.set("developer", "0"))
            store.reload()
            #expect(store.page == .general)
            #expect(store.pages.count == 4)
        }
    }

    @Test func profilesPreserveOtherSectionsAndBlockSecretValues() {
        isolated { store, defaults in
            #expect(store.set("motion", "Instant"))
            #expect(store.set("theme", "Dark"))
            let revision = store.revision
            #expect(!store.set("agent", "sk-" + UUID().uuidString))
            #expect(!store.set("agent", "http://invalid.example"))
            #expect(!store.set("unknown", "true"))
            #expect(!store.set("motion", "Invalid"))
            #expect(store.set("motion", "Instant"))
            #expect(store.revision == revision)
            store.reset(.mac)
            let second = SettingsStore(defaults: defaults)
            #expect(second.value("theme") == "Dark")
            #expect(second.value("motion") == "Balanced")
            #expect(!String(decoding: defaults.data(forKey: "desktop.settings.v1") ?? Data(), as: UTF8.self).contains("sk-"))
        }
    }

    @Test func boundedLoaderAndStrictInteractiveValidation() {
        let rows = SettingsRegistry.rows
        #expect(rows["offset"]?.restored("11.5") == "12.0")
        #expect(rows["offset"]?.restored("121") == "120.0")
        #expect(rows["offset"]?.restored("-1") == "0.0")
        #expect(rows["tail"]?.restored("61") == "60.0")
        #expect(rows["interval"]?.restored("0") == "1.0")
        #expect(rows["interval"]?.restored("nan") == "5")
        #expect(rows["context"]?.restored("-2") == "524288")
        isolated { store, _ in
            #expect(!store.set("offset", "11.5"))
            #expect(!store.set("offset", "121"))
            #expect(store.value("offset") == "12")
            #expect(store.set("delay", "0.35"))
            #expect(store.set("instant", "1"))
            #expect(!store.set("delay", "0.45"))
            #expect(store.value("delay") == "0.35")
            #expect(!store.set("interval", "10"))
            #expect(store.set("video", "1"))
            #expect(store.set("split", "1"))
            #expect(store.set("interval", "10"))
        }
    }

    @Test func taskHistoryIsOptOutAndRejectsUnknownStorageModes() {
        isolated { store, _ in
            #expect(store.enabled("saveHistory"))
            #expect(store.set("saveHistory","0"))
            #expect(!store.enabled("saveHistory"))
            #expect(!store.set("saveHistory","other"))
        }
    }

    @Test func modelChangesRevalidateEffort() {
        isolated { store, _ in
            #expect(!store.value("agent").isEmpty)
            #expect(!store.value("voice").isEmpty)
            #expect(!store.set("effort", "2× High"))
            #expect(!store.set("speed", "Ultrafast"))
            #expect(store.set("speed", "Fast"))
            #expect(store.set("effort", "Extra High"))
            #expect(store.reasoning == "xhigh")
            #expect(store.set("effort", "Custom"))
            #expect(store.set("customEffort", "medium"))
            #expect(store.reasoning == "medium")
            #expect(store.set("agent", "custom-model"))
            #expect(store.value("speed") == "Standard")
            #expect(store.value("effort") == "Automatic")
            #expect(store.reasoning == nil)
        }
    }

    @Test func allDefaultsAreValidAndAllPrerequisitesResolve() {
        for row in SettingsRegistry.rows.values {
            if let id = row.requires { #expect(SettingsRegistry.rows[id] != nil) }
            switch row.kind {
            case .info, .action: continue
            default: #expect(row.accepts(row.initial))
            }
        }
    }
}

@Test func keyInputRejectsHeadersAndControlCharacters() throws {
    for sample in ["", "abc def", "value\r\n", "Authorization:test", "Bearer value", String(repeating: "a", count: 4097)] {
        #expect(throws: CredentialIssue.invalidFormat) { try CredentialVault.validate(sample) }
    }
    try CredentialVault.validate(UUID().uuidString)
}

@Test func logsNeverContainKeyMaterial() {
    let token = "sk-" + UUID().uuidString
    for line in [token, "key=\(token)", "Authorization: Bearer \(token)", "https://invalid.example/?a=\(token)",
                 "{\"api_key\":\"\(token)\"}", "SK-EXAMPLE", "\(token)\n\(token)"] {
        let result = LogRedactor.clean(line)
        #expect(!result.lowercased().contains("sk-"))
        #expect(!result.contains(String(token.dropFirst(3))))
    }
    #expect(LogRedactor.clean("Authorization: Bearer example") == "[redacted]")
    #expect(LogRedactor.clean("session ready") == "session ready")
}

@Test func publicAPIProbeClassifiesWithoutSendingARequest() {
    #expect(ModelProbe.endpoint.absoluteString == "https://api.openai.com/v1/models")
    let sample = Data(#"{"data":[{"id":"one"}]}"#.utf8)
    #expect(ModelProbe.classify(200, body: sample, model: "one") == .available)
    #expect(ModelProbe.classify(200, body: sample, model: "two") == .otherModels)
    let failures: [Int: ModelAccess] = [200: .invalidReply, 302: .invalidReply, 401: .invalid, 403: .restricted, 429: .limited, 503: .server]
    for (code, expected) in failures {
        #expect(ModelProbe.classify(code, body: Data(), model: "one") == expected)
        #expect(!expected.authenticated)
    }
}

extension PreferencesTests {
    @Test func trialSpeedTracksTheSelectedModel() throws {
        try isolated { store, _ in
            let models = ModelDefaults.current
            #expect(!models.transcription.isEmpty)
            #expect(!store.allowed("Ultrafast", for: "speed"))
            let compatible = try #require(models.ultraModels.first)
            #expect(store.set("agent", compatible))
            #expect(store.set("speed", "Ultrafast"))
            #expect(store.set("agent", models.agent))
            #expect(store.value("speed") == "Standard")
        }
    }

    @Test func textTrialHasOnlyExplicitInputAndNoToolsOrStorage() throws {
        let test = TextTrial(model: ModelDefaults.current.agent, text: "A short test", speed: "Fast", effort: "low")
        let json = try #require(try JSONSerialization.jsonObject(with: test.body()) as? [String:Any])
        #expect(json["input"] as? String == "A short test")
        #expect(json["store"] as? Bool == false)
        #expect(json["stream"] as? Bool == true)
        #expect(json["service_tier"] as? String == "fast")
        #expect(json["tools"] == nil)
        #expect(json["previous_response_id"] == nil)
        #expect(json["authorization"] == nil)
        let unsupported = TextTrial(model: ModelDefaults.current.agent,text: "Hi",speed: "Ultrafast",effort: nil)
        #expect(throws: ComposerFailure.self) { try unsupported.body() }
    }

    @Test func noKeyNeededForStreamParsingAndReportedSpeed() throws {
        var stream = TrialStream()
        _ = try stream.append("event: response.output_text.delta")
        _ = try stream.append(#"data: {"type":"response.output_text.delta","delta":"नम"}"#)
        _ = try stream.append(#"data: {"type":"response.output_text.delta","delta":"स्ते"}"#)
        _ = try stream.append(#"data: {"type":"response.completed","response":{"service_tier":"default"}}"#)
        _ = try stream.append(#"data: {"type":"response.output_text.delta","delta":"late"}"#)
        #expect(stream.done)
        #expect(stream.answer == "नमस्ते")
        #expect(stream.tier == "default")
    }

    @Test func failuresAndTruncatedStreamsNeverCountAsCompleted() throws {
        for kind in ["response.failed", "response.incomplete", "error"] {
            var stream = TrialStream()
            do {
                _ = try stream.append("data: {\"type\":\"\(kind)\"}")
                Issue.record("Expected a failed event")
            } catch is ComposerFailure {}
            #expect(!stream.done)
        }
        var stream = TrialStream()
        _ = try stream.append("data: [DONE]")
        #expect(!stream.done)
    }

    @Test func interruptedReplyRetainsTextWithoutSuccess() throws {
        for event in ["[DONE]", #"{"type":"response.incomplete"}"#, #"{"type":"error"}"#] {
            var stream = TrialStream()
            _ = try stream.append(#"data: {"type":"response.output_text.delta","delta":"Partial"}"#)
            do { _ = try stream.append("data: " + event) } catch is ComposerFailure {}
            #expect(!stream.done)
            #expect(stream.answer == "Partial")
        }
    }
}

extension PreferencesTests {
    @Test func panelsIncludeEverySettingExactlyOnce() {
        let all = SettingsPage.allCases.flatMap {
            SettingsGroup.visible(page: $0, available: SettingsPage.allCases, search: "", customEffort: true)
        }
        let ids = all.flatMap { $0.rows.map(\.id) }
        #expect(ids.sorted() == SettingsRegistry.rows.keys.sorted())
        #expect(Set(all.map(\.id)).count == all.count)
        for group in all {
            let original = SettingsRegistry.sections.filter { $0.page == group.page }.flatMap(\.rows).map(\.id)
            #expect(group.rows.allSatisfy { original.contains($0.id) })
        }
    }

    @Test func searchSpansVisiblePagesAndExpandsMatchesOnly() {
        isolated { store, _ in
            @MainActor func results(_ q: String) -> [SettingsGroup] {
                SettingsGroup.visible(page: .general, available: store.pages, search: q, customEffort: false)
            }
            #expect(results("   PoInTeR   ").first?.page == .mac)
            #expect(results("JPEG quality").isEmpty)
            #expect(results("custom effort").isEmpty)
            #expect(results("notes per task").first?.collapsible == false)
            #expect(store.set("developer", "1"))
            #expect(results("JPEG quality").first?.page == .developer)
            #expect(store.set("agent", "my.private.model"))
            #expect(results("my.private.model").isEmpty)
            #expect(store.page == .general)
        }
    }
}

extension PreferencesTests {
    @Test func activityPresentationIsLocalAndIndependentOfSpeed() {
        isolated { store, defaults in
            let behavior = ["compactTask","effectSound","motionFX"]
            let speed = store.value("speed")
            for id in behavior {
                #expect(store.enabled(id))
                #expect(store.set(id,"0"))
            }
            let restored = SettingsStore(defaults:defaults)
            for id in behavior { #expect(!restored.enabled(id)) }
            #expect(restored.value("speed") == speed)
            restored.reset(.appearance)
            for id in behavior { #expect(restored.enabled(id)) }
        }
    }
}

extension PreferencesTests {
    @Test func discoverySeparatesSpeechEndpointsFromDesktopPlanning() {
        let models=ModelCatalog(ids:["gpt-4o-mini-transcribe","gpt-realtime","gpt-realtime-whisper","whisper-1",
            "gpt-4o-mini-tts","tts-1","gpt-audio","gpt-image-1","dall-e-3","text-embedding-3-small",
            "gpt-4o","ft:my-model:v2","ft:gpt-4o-mini-transcribe:team:id"],access:.available)
        #expect(models.choices(for:"agent") == ["gpt-4o","ft:my-model:v2"])
        #expect(models.choices(for:"voice") == ["gpt-realtime"])
        #expect(Set(models.choices(for:"transcribe")) ==
                ["whisper-1","gpt-4o-mini-transcribe","ft:gpt-4o-mini-transcribe:team:id"])
        #expect(models.choices(for:"transcribe",search:"GPT 4o mini tts").isEmpty)
        #expect(ModelCatalog.presets.choices(for:"agent",search:ModelDefaults.current.transcription).isEmpty)
        #expect(ModelCatalog.presets.choices(for:"transcribe",search:ModelDefaults.current.agent).isEmpty)
        isolated { store,_ in
            #expect(!store.set("transcribe",ModelDefaults.current.agent))
            #expect(!store.set("agent",ModelDefaults.current.transcription))
            #expect(!store.set("voice","gpt-audio"))
            #expect(store.set("transcribe","whisper-1"))
        }
    }

    @Test func discoverySupportsSearchAndKeepsUnknownModels() {
        let data = Data(#"{"data":[{"id":"gpt-realtime"},{"id":"gpt-6.3-astra"},{"id":"ft:my-model:v2"},{"id":"gpt-6.3-astra"},{"id":"gpt-transcribe"},{"id":"  invalid "},{"id":"sk-rejected"}]}"#.utf8)
        let catalog = ModelProbe.catalog(200,body:data,model:"gpt-6.3-astra")
        #expect(catalog.access == .available)
        #expect(catalog.ids.count == 4)
        #expect(catalog.choices(for:"agent").first == "gpt-6.3-astra")
        #expect(catalog.choices(for:"voice").first == "gpt-realtime")
        #expect(catalog.choices(for:"transcribe").first == "gpt-transcribe")
        #expect(catalog.choices(for:"agent",search:"GPT 6.3 As").count == 1)
        #expect(catalog.choices(for:"agent",search:"ft:my-model") == ["ft:my-model:v2"])
        #expect(ModelProbe.catalog(403,body:data,model:"").ids.isEmpty)
        #expect(ModelProbe.catalog(200,body:Data(),model:"").access == .invalidReply)
    }
}

extension PreferencesTests {
    @Test func localizedActivityNeverEchoesUserContent() {
        #expect(ActivityStatus.reply(for:"Translate my private draft") == "Translating")
        #expect(ActivityStatus.reply(for:"Write a reply for my employer") == "Drafting text")
        #expect(ActivityStatus.reply(for:"Please summarise this document") == "Summarizing")
        #expect(ActivityStatus.reply(for:"What’s 18% of 250?") == "Writing a reply")
    }
    @Test func connectionFailuresAndApiFailuresAreDifferent() {
        #expect(ActivityStatus.connection(URLError(.notConnectedToInternet)) == "You’re offline")
        #expect(ActivityStatus.connection(URLError(.networkConnectionLost)) == "Connection lost")
        #expect(ActivityStatus.connection(URLError(.timedOut)) == "Request timed out")
        #expect(ActivityStatus.connection(ComposerFailure.network) == "Service unavailable")
        #expect(ActivityStatus.connection(ComposerFailure.forbidden) == nil)
        #expect(ActivityStatus.connection(ComposerFailure.limited) == nil)
        #expect(ActivityStatus.connection(URLError(.cancelled)) == nil)
    }
}
