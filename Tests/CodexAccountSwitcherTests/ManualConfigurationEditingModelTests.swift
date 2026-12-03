import Foundation
import SwitcherCore
import Testing

@testable import CodexAccountSwitcher

@MainActor
struct ManualConfigurationEditingModelTests {
    @Test func recoveryRestoresCredentialsAndRequestsAManualRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "recovery-model-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "active")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let officialAuth = Data(#"{"tokens":{"account_id":"official"}}"#.utf8)
        try officialAuth.write(to: home.appending(path: "auth.json"))
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: home)
        let browser = try #require(try await store.syncActiveCredential().accounts.first)
        try await store.addManualConfiguration(name: "API", domain: "example.test", key: "fixture-key")
        let manual = try #require(try await store.loadRegistry().accounts.last)
        try await store.activateTargetCredential(id: manual.id)
        try await store.commitActiveAccountID(manual.id)
        let model = AppModel(store: store, codex: EditorModelClient(), switchService: EditorModelSwitch())
        await model.start()
        await model.recoverCodexAccount()
        #expect(model.visibleError == nil)
        #expect(model.activeAccountID == browser.id)
        #expect(model.recoveryNotice == model.text("official_account_restored"))
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == officialAuth)
        #expect(!model.isRoutingBusy)
        await model.waitForWeeklyUsageRefresh()
    }

    @Test(arguments: [false, true])
    func activeEditsRequestAManualRestartAndAlwaysClearTheBusyState(invalidAddress: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "edit-model-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "active"))
        try await store.addManualConfiguration(
            name: "Old", domain: "example.test", key: "old-secret", modelID: "old-model")
        let profile = try #require(try await store.loadRegistry().accounts.first)
        try await store.activateTargetCredential(id: profile.id)
        try await store.commitActiveAccountID(profile.id)
        let model = AppModel(
            store: store, codex: EditorModelClient(), switchService: EditorModelSwitch())
        await model.start()
        var lastBusyState = false
        model.onSettledChange = { lastBusyState = model.isMutating || model.isRoutingBusy }
        let details = try await model.manualConfigurationDetails(id: profile.id)
        if invalidAddress {
            await #expect(throws: ManualConfigurationError.self) {
                try await model.updateManualConfiguration(
                    id: profile.id, name: "New", domain: "https://bad host",
                    key: "new-secret", modelID: "new-model", upstreamAPIFormat: .responses, expected: details)
            }
            #expect(try await store.manualConfigurationDetails(id: profile.id).key == "old-secret")
        } else {
            try await model.updateManualConfiguration(
                id: profile.id, name: "New", domain: "new.example.test",
                key: "new-secret", modelID: "new-model", upstreamAPIFormat: .responses, expected: details)
            #expect(model.accounts.first?.displayName == "New")
            #expect(try await store.manualConfigurationDetails(id: profile.id).key == "new-secret")
        }
        #expect((model.recoveryNotice != nil) == !invalidAddress)
        #expect(!model.isMutating && !model.isRoutingBusy && !lastBusyState)
    }
}

private struct EditorModelClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        try await CredentialIdentity().readIdentity(profileHome: profileHome)
    }
    func login(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage { throw CodexClientError.identityUnavailable }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws
        -> ResetCreditOutcome
    { throw CodexClientError.identityUnavailable }
}

private struct EditorModelSwitch: SwitchServicing {
    func switchAccount(to targetID: UUID) async throws { throw CodexClientError.identityUnavailable }
}
