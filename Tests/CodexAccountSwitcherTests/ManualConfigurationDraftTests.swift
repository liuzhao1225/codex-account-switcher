import Foundation
import SwitcherCore
import Testing

@testable import CodexAccountSwitcher

@MainActor
struct ManualConfigurationDraftTests {
    @Test func modelSelectionIsOptionalAndFetchedModelsRemainAvailableAsDefaults() async {
        let draft = ManualConfigurationDraft(client: ImmediateModels())
        #expect(!draft.canFetch && !draft.canSave)
        draft.domain = "example.test"
        draft.key = "key"
        draft.name = "Work"
        #expect(draft.canFetch && draft.canSave)
        let task = draft.fetchModels()
        #expect(draft.isFetching && !draft.canSave)
        await task?.value
        #expect(draft.models == ["model-a", "model-b"])
        #expect(draft.canSave)
        draft.selectedModel = "model-b"
        #expect(draft.canSave)
        draft.domain = "other.example.test"
        #expect(draft.models.isEmpty && draft.selectedModel.isEmpty && draft.canSave)
    }

    @Test func editingLoadsExistingFieldsAndClearsTheSecretOnClose() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "editor-draft-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "active"))
        try await store.addManualConfiguration(
            name: "Existing", domain: "example.test", key: "fixture-secret", modelID: "model-b",
            upstreamAPIFormat: .chatCompletions)
        let profile = try #require(try await store.loadRegistry().accounts.first)
        let details = try await store.manualConfigurationDetails(id: profile.id)
        let draft = ManualConfigurationDraft(client: ImmediateModels())
        draft.load(details)
        #expect(draft.name == "Existing")
        #expect(draft.domain == "https://example.test/v1")
        #expect(draft.key == "fixture-secret")
        #expect(draft.selectedModel.isEmpty)
        #expect(draft.format == .chatCompletions)
        #expect(draft.canSave)
        #expect(draft.loadedDetails?.profile.id == profile.id)
        draft.clearSensitiveData()
        #expect(draft.key.isEmpty && draft.loadedDetails == nil)
    }

    @Test func editingCredentialsCancelsFetchAndDiscardsLateResults() async {
        let client = PausedModels()
        let draft = ManualConfigurationDraft(client: client)
        draft.domain = "example.test"
        draft.key = "key"
        let task = draft.fetchModels()
        await client.waitForRequest()
        draft.key = "new-key"
        #expect(!draft.isFetching && draft.models.isEmpty)
        // This fixture intentionally ignores cancellation to exercise the stale-result guard.
        await client.complete()
        await task?.value
        #expect(draft.models.isEmpty && draft.fetchError == nil)
    }

    @Test func failureAllowsManualEntryAndRetry() async {
        let client = RetryModels()
        let draft = ManualConfigurationDraft(client: client)
        draft.name = "Work"
        draft.domain = "example.test"
        draft.key = "key"
        await draft.fetchModels()?.value
        #expect(draft.fetchError == .authentication && !draft.isFetching && draft.canSave)
        draft.selectedModel = "manual-model"
        #expect(draft.canSave)
        await draft.fetchModels()?.value
        #expect(draft.models == ["retried"] && draft.fetchError == nil)
        #expect(draft.selectedModel == "manual-model")
        draft.clearSensitiveData()
        #expect(draft.key.isEmpty && draft.models.isEmpty && draft.selectedModel.isEmpty)
    }
}

private struct ImmediateModels: ModelListFetching {
    func fetchModels(domain: String, key: String) async throws -> [String] { ["model-a", "model-b"] }
}

private actor PausedModels: ModelListFetching {
    private var pending: CheckedContinuation<[String], Never>?
    private var started: CheckedContinuation<Void, Never>?
    func fetchModels(domain: String, key: String) async throws -> [String] {
        await withCheckedContinuation { continuation in
            pending = continuation
            started?.resume()
            started = nil
        }
    }
    func waitForRequest() async {
        if pending != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func complete() {
        pending?.resume(returning: ["old-model"])
        pending = nil
    }
}

private actor RetryModels: ModelListFetching {
    private var fails = true
    func fetchModels(domain: String, key: String) async throws -> [String] {
        if fails {
            fails = false
            throw ModelListError.authentication
        }
        return ["retried"]
    }
}
