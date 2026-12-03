import Foundation
import Testing

@testable import SwitcherCore

struct OfficialAccountRecoveryTests {
    @Test(arguments: [false, true])
    func emergencyRecoveryRestoresBrowserLoginEvenAfterConfigurationAndAuthAreCorrupted(corruptSavedLogin: Bool)
        async throws
    {
        let root = FileManager.default.temporaryDirectory.appending(path: "official-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "active")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: home)
        let original = try TestAuthFixture.authJSON(accountID: "official", email: "official@example.test")
        try original.write(to: home.appending(path: "auth.json"))
        let config = Data("model = \"official-model\"\n".utf8)
        try config.write(to: home.appending(path: "config.toml"))
        let browser = try #require(try await store.syncActiveCredential().accounts.first)
        try await store.addManualConfiguration(
            name: "Broken", domain: "example.test", key: "fixture-secret", modelID: "model")
        let manual = try #require(try await store.loadRegistry().accounts.last)
        try await store.activateTargetCredential(id: manual.id)
        try await store.commitActiveAccountID(manual.id)
        try Data("invalid".utf8).write(to: home.appending(path: "auth.json"))
        try Data("broken config".utf8).write(to: home.appending(path: "config.toml"))
        if corruptSavedLogin {
            try Data("corrupted saved login".utf8).write(
                to: await store.profileHome(id: browser.id).appending(path: "auth.json"))
        }
        let registry = try await store.recoverOfficialAccount()
        #expect(registry.activeAccountID == browser.id)
        #expect(registry.accounts.count == 2)
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == original)
        #expect(try Data(contentsOf: home.appending(path: "config.toml")) == config)
        #expect(try await store.manualConfigurationDetails(id: manual.id).key == "fixture-secret")
        #expect(try await store.syncActiveCredential().activeAccountID == browser.id)
        // The controller must invoke recovery when its startup identity check detects drift.
        try await store.activateTargetCredential(id: manual.id)
        try await store.commitActiveAccountID(manual.id)
        try Data("broken again".utf8).write(to: home.appending(path: "config.toml"))
        let controller = await AccountController(store: store, codex: RecoveryClient(), switchService: RecoverySwitch())
        await MainActor.run {
            controller.onManualConfigurationFailure = { [weak controller] in
                do {
                    try await controller?.restoreOfficialAccount()
                    return true
                } catch { return false }
            }
        }
        await controller.start()
        #expect(await controller.activeAccountID == browser.id)
        #expect(await controller.activeIdentityConfirmed)
        await controller.waitForWeeklyUsageRefresh()
    }

    @Test func recoveryClearsRoutingAndDoesNotRequireItsBrokenFilesToMatch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "routing-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "active")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: home)
        try TestAuthFixture.authJSON(accountID: "official").write(to: home.appending(path: "auth.json"))
        let browser = try #require(try await store.syncActiveCredential().accounts.first)
        try await store.addManualConfiguration(
            name: "API", domain: "example.test", key: "fixture-secret", modelID: "model")
        let manual = try #require(try await store.loadRegistry().accounts.last)
        try await store.beginRoutingConfiguration(targetID: manual.id, port: 19050, token: "local-token")
        try Data("edited externally".utf8).write(to: home.appending(path: "config.toml"))
        #expect(try await store.recoverOfficialAccount().activeAccountID == browser.id)
        #expect(try await store.routingConfigurationState() == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "config.toml").path))
    }

    @Test func noSavedLoginLeavesTheManualConfigurationUntouched() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "no-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "active"))
        try await store.addManualConfiguration(
            name: "Only API", domain: "example.test", key: "fixture-secret", modelID: "model")
        let manual = try #require(try await store.loadRegistry().accounts.first)
        try await store.activateTargetCredential(id: manual.id)
        let url = root.appending(path: "active/auth.json")
        let before = try Data(contentsOf: url)
        await #expect(throws: (any Error).self) { try await store.recoverOfficialAccount() }
        #expect(try Data(contentsOf: url) == before)
    }
}

private struct RecoveryClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        try await CredentialIdentity().readIdentity(profileHome: profileHome)
    }
    func login(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage { throw CodexClientError.identityUnavailable }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws
        -> ResetCreditOutcome
    {
        throw CodexClientError.identityUnavailable
    }
}
private struct RecoverySwitch: SwitchServicing {
    func switchAccount(to targetID: UUID) async throws { throw CodexClientError.identityUnavailable }
}
