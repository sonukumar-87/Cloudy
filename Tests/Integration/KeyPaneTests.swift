#if SWIFT_PACKAGE
import AssistantCore
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct KeyPaneTests {
    private let scope = KeyPaneState.Scope(profile: UUID(), model: "fixture", provider: nil)

    @Test func speechKeyTestChecksBothRoutesWithOneLookupAndExpiresOnModelChange() async throws {
        let vault=Store(access:.otherModels)
        let pane=KeyPaneState()
        let use=try #require(SpeechKeyUse(live:true,clip:false,replies:true,replyModel:.standard))
        var voice=scope
        voice.speechModels=use.modelIDs
        pane.edit("fixture")
        await pane.perform(.test,scope:voice,vault:vault)?.value
        #expect(await vault.speechChecks == 1)
        #expect(pane.canSave(voice))
        #expect(pane.notice?.contains("Missing from the model list") == true)
        #expect(pane.notice?.contains(RealtimeReplyModel.standard.rawValue) == true)
        #expect(pane.notice?.contains(LiveTranscription.modelID) == false)
        voice.speechModels=[LiveTranscription.modelID,RealtimeReplyModel.mini.rawValue]
        #expect(!pane.canSave(voice))
        await pane.perform(.test,scope:voice,vault:vault)?.value
        #expect(pane.notice?.contains("Listed for speech") == true)
        #expect(pane.notice?.contains(LiveTranscription.modelID) == true)
        #expect(pane.notice?.contains(RealtimeReplyModel.mini.rawValue) == true)
        #expect(await vault.speechChecks == 2)
        #expect(SpeechKeyUse(live:false,clip:true,replies:false,clipID:"clip-test")?.modelIDs == ["clip-test"])
    }

    // Suspend one operation until explicitly released, even if the caller
    // cancels. This models a late provider reply or a storage call in progress.
    private actor Store: KeyPaneStore {
        private var stored: KeyState
        private let access: ModelAccess
        private(set) var speechChecks = 0
        private var failure: CredentialIssue?
        private var signal: AsyncStream<Void>.Continuation?
        private var gate: CheckedContinuation<Void, Never>?
        private(set) var writes = 0

        init(_ stored: KeyState = .empty, access: ModelAccess = .available,
             failOnce: CredentialIssue? = nil) {
            self.stored = stored
            self.access = access
            failure = failOnce
        }

        func pauseNext() -> AsyncStream<Void> {
            let pair = AsyncStream<Void>.makeStream()
            signal = pair.continuation
            return pair.stream
        }
        func release() {
            gate?.resume()
            gate = nil
        }
        private func pause() async {
            guard let signal else { return }
            self.signal = nil
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gate = continuation
                signal.yield(())
                signal.finish()
            }
        }
        func state() async -> KeyState {
            await pause()
            return stored
        }
        func test(candidate: String?, model: String) async throws -> ModelAccess {
            await pause()
            return access
        }
        func models(candidate: String?) async throws -> ModelCatalog {
            speechChecks += 1
            return ModelCatalog(ids:[LiveTranscription.modelID,RealtimeReplyModel.mini.rawValue],access:access)
        }
        func save(_ value: String) async throws {
            await pause()
            writes += 1
            if let failure {
                self.failure = nil
                throw failure
            }
            stored = .present
        }
        func remove() async throws {
            await pause()
            stored = .empty
        }
    }

    @Test func editingDuringCheckReleasesControlsAndLateSuccessCannotFinishANewerCheck() async throws {
        let form = KeyPaneState(), old = Store(), fresh = Store(access: .invalid)
        let first = await old.pauseNext()
        form.edit("one")
        let previous = try #require(form.perform(.test, scope: scope, vault: old))
        for await _ in first { break }
        form.edit("two")
        #expect(!form.checking && form.notice == nil && !form.canSave(scope))
        form.edit("one") // Returning to the same text must not revive the prior test.
        let second = await fresh.pauseNext()
        let current = try #require(form.perform(.test, scope: scope, vault: fresh))
        for await _ in second { break }
        await old.release()
        await previous.value
        #expect(form.checking && form.notice == nil && !form.canSave(scope))
        await fresh.release()
        await current.value
        #expect(!form.checking && form.notice == ModelAccess.invalid.message)
        #expect(form.perform(.save, scope: scope, vault: fresh) == nil)
        #expect(await fresh.writes == 0)
    }

    @Test func saveRequiresTheExactVerifiedDraftProfileModelAndProvider() async throws {
        let form = KeyPaneState(), vault = Store(access: .otherModels)
        form.edit("one")
        let test = try #require(form.perform(.test, scope: scope, vault: vault))
        await test.value
        #expect(form.canSave(scope))
        #expect(form.notice?.contains(ModelAccess.otherModels.message) == true)
        let changes: [KeyPaneState.Scope] = [
            .init(profile: UUID(), model: scope.model, provider: nil),
            .init(profile: scope.profile, model: "different", provider: nil),
            .init(profile: scope.profile, model: scope.model, provider: UUID())
        ]
        for changed in changes {
            #expect(!form.canSave(changed))
            #expect(form.perform(.save, scope: changed, vault: vault) == nil)
        }
        form.edit("two")
        #expect(form.perform(.save, scope: scope, vault: vault) == nil)
        #expect(form.notice == nil)
        #expect(await vault.writes == 0)
    }

    @Test(arguments: [KeyState.empty, .present])
    func failedSaveKeepsTheDraftAndShowsOnlyTheWriteFailure(initial: KeyState) async throws {
        let form = KeyPaneState(), vault = Store(initial, failOnce: .locked)
        form.expanded = true
        await form.perform(.refresh, scope: scope, vault: vault)?.value
        form.edit("replacement")
        await form.perform(.test, scope: scope, vault: vault)?.value
        let save = try #require(form.perform(.save, scope: scope, vault: vault))
        await save.value
        #expect(form.state == initial && form.expanded && form.draft == "replacement")
        #expect(form.notice == CredentialIssue.locked.errorDescription && !form.checking)
        #expect(await vault.writes == 1)
        let retry = try #require(form.perform(.save, scope: scope, vault: vault))
        await retry.value
        #expect(form.state == .present)
        #expect(!form.expanded && form.draft.isEmpty && form.notice == nil && !form.canSave(scope))
        #expect(await vault.writes == 2)
    }

    @Test func cancelledStorageResultsCannotClearANewDraftOrPublishAnOldError() async throws {
        let cases: [(KeyPaneState.Action, CredentialIssue?)] = [
            (.refresh, nil), (.save, nil), (.remove, nil), (.save, .locked)
        ]
        for (request, failure) in cases {
            let form = KeyPaneState(), old = Store(.present, failOnce: failure), fresh = Store()
            form.expanded = true
            form.edit("first")
            await form.perform(.test, scope: scope, vault: old)?.value
            let paused = await old.pauseNext()
            let pending = try #require(form.perform(request, scope: scope, vault: old))
            for await _ in paused { break }
            form.cancel()
            form.edit("next")
            let next = KeyPaneState.Scope(profile: scope.profile, model: "next", provider: UUID())
            await form.perform(.test, scope: next, vault: fresh)?.value
            let notice = form.notice
            await old.release()
            await pending.value
            #expect(form.draft == "next" && form.expanded && form.canSave(next))
            #expect(form.notice == notice && form.state == .empty)
        }
    }

    @Test func testingStoredKeyNeverAuthorizesSavingAnotherValue() async {
        let form = KeyPaneState(), vault = Store(.present)
        await form.perform(.refresh, scope: scope, vault: vault)?.value
        await form.perform(.test, scope: scope, vault: vault)?.value
        #expect(form.notice == ModelAccess.available.message && !form.canSave(scope))
        form.edit("replacement")
        #expect(!form.canSave(scope) && form.notice == nil)
        #expect(await vault.writes == 0)
    }
}
#endif
