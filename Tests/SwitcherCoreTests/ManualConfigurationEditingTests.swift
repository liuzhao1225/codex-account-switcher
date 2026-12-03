import Foundation
import Testing

@testable import SwitcherCore

#if canImport(Darwin)
    import Darwin
#endif

struct ManualConfigurationEditingTests {
    @Test func editsAllFieldsWithoutChangingProfileIdentityOrActivatingIt() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        let profile = try await fixture.add()
        let original = try await fixture.store.manualConfigurationDetails(id: profile.id)
        try await fixture.store.updateManualConfiguration(
            id: profile.id, name: "Changed", domain: "new.example.test/api",
            key: "new-secret", modelID: "new-model", upstreamAPIFormat: .chatCompletions, note: "My note",
            expected: original)
        let edited = try await fixture.store.manualConfigurationDetails(id: profile.id)
        #expect(edited.profile.id == profile.id)
        #expect(edited.profile.accountID == profile.accountID)
        #expect(edited.profile.createdAt == profile.createdAt)
        #expect(edited.profile.displayName == "Changed")
        #expect(edited.profile.apiBaseURL == "https://new.example.test/api")
        #expect(edited.profile.modelID == "new-model")
        #expect(edited.profile.upstreamAPIFormat == .chatCompletions)
        #expect(edited.profile.note == "My note")
        #expect(edited.key == "new-secret")
        #expect(try await fixture.store.loadRegistry().activeAccountID == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.auth.path))
        let registry = try String(contentsOf: fixture.root.appending(path: "store/accounts.json"), encoding: .utf8)
        #expect(!registry.contains("new-secret"))
    }

    @Test func editingPreservesNotesAndAccountOrderUnlessExplicitlyChanged() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        let first = try await fixture.add()
        _ = try await fixture.add()
        _ = try await fixture.store.setAccountNote(id: first.id, note: "Keep this note")
        let before = try await fixture.store.loadRegistry().accounts.map(\.id)
        try await fixture.edit(first.id)
        #expect(try await fixture.store.profile(id: first.id).note == "Keep this note")
        #expect(try await fixture.store.loadRegistry().accounts.map(\.id) == before)
    }

    @Test func browserAccountsCannotBeConvertedByTheManualEditor() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let original = try Data(contentsOf: fixture.auth)
        await #expect(throws: ManualConfigurationError.self) { try await fixture.edit(browser.id) }
        #expect(try Data(contentsOf: fixture.auth) == original)
        #expect(try await fixture.store.profile(id: browser.id).isManualConfiguration == false)
    }

    @Test func activeDirectEditsApplyAndLaterSwitchRestoresTheOriginalSettings() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let originalConfig = Data("model = \"original-model\"\n".utf8)
        try originalConfig.write(to: fixture.config)
        let manual = try await fixture.add()
        try await fixture.service.switchAccount(to: manual.id)
        try await fixture.edit(manual.id)
        #expect(try String(contentsOf: fixture.config, encoding: .utf8).contains("model = \"new-model\""))
        #expect(try String(contentsOf: fixture.auth, encoding: .utf8).contains("new-secret"))
        #expect(try await fixture.store.loadRegistry().activeAccountID == manual.id)
        try await fixture.service.switchAccount(to: browser.id)
        #expect(try Data(contentsOf: fixture.config) == originalConfig)
        #expect(try await fixture.store.manualConfigurationDetails(id: manual.id).key == "new-secret")
    }

    @Test func editingMigratedManualConfigurationKeepsOfficialRestorationSnapshot() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let officialAuth = try Data(contentsOf: fixture.auth)
        let officialConfig = Data("model = \"original\"\n".utf8)
        try officialConfig.write(to: fixture.config)
        let manual = try await fixture.add()
        try await fixture.service.switchAccount(to: manual.id)
        try await fixture.store.beginRoutingConfiguration(targetID: manual.id, port: 19010, token: "router-token")
        let routingAuth = try Data(contentsOf: fixture.auth)
        let routingConfig = try Data(contentsOf: fixture.config)
        try await fixture.edit(manual.id)
        #expect(try Data(contentsOf: fixture.auth) == routingAuth)
        #expect(try Data(contentsOf: fixture.config) == routingConfig)
        try await fixture.store.restoreRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.auth) == officialAuth)
        #expect(try Data(contentsOf: fixture.config) == officialConfig)
        try await fixture.service.switchAccount(to: browser.id)
        #expect(try await fixture.store.manualConfigurationDetails(id: manual.id).key == "new-secret")
    }

    @Test func editingRoutedFormatUpdatesCompatibilitySettingsEvenForOldStateFiles() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        _ = try await fixture.addBrowser()
        let manual = try await fixture.add()
        try await fixture.store.beginRoutingConfiguration(targetID: manual.id, port: 19011, token: "router-token")
        let stateURL = fixture.root.appending(path: "store/routing-state.json")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
        object.removeValue(forKey: "upstreamFormat")
        try JSONSerialization.data(withJSONObject: object).write(to: stateURL)
        try await fixture.store.updateManualConfiguration(
            id: manual.id, name: "Chat", domain: "chat.example.test",
            key: "chat-secret", modelID: "chat-model", upstreamAPIFormat: .chatCompletions)
        #expect(try await fixture.store.routingConfigurationState()?.upstreamFormat == .responses)
        try await fixture.store.setRoutingTarget(id: manual.id)
        #expect(try String(contentsOf: fixture.config, encoding: .utf8).contains("web_search = \"disabled\""))
        #expect(try await fixture.store.routingUpstreamCredential(id: manual.id).format == .chatCompletions)
        try await fixture.store.restoreRoutingConfiguration()
        #expect(!String(decoding: try Data(contentsOf: fixture.auth), as: UTF8.self).contains("router-token"))
        #expect(try await fixture.store.manualConfigurationDetails(id: manual.id).key == "chat-secret")
    }

    @Test func staleEditorCannotOverwriteANewerSecret() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        let manual = try await fixture.add()
        let old = try await fixture.store.manualConfigurationDetails(id: manual.id)
        try await fixture.edit(manual.id)
        await #expect(throws: ManualConfigurationError.self) {
            try await fixture.store.updateManualConfiguration(
                id: manual.id, name: "Stale", domain: "example.test",
                key: "old-secret", modelID: "old-model", upstreamAPIFormat: .responses, expected: old)
        }
        #expect(try await fixture.store.manualConfigurationDetails(id: manual.id).key == "new-secret")
    }

    @Test func directChatConversionFailsWithoutChangingFiles() async throws {
        let fixture = try EditingFixture()
        defer { fixture.clean() }
        let manual = try await fixture.add()
        try await fixture.service.switchAccount(to: manual.id)
        let auth = try Data(contentsOf: fixture.auth)
        let config = try Data(contentsOf: fixture.config)
        await #expect(throws: ManualConfigurationError.self) {
            try await fixture.store.updateManualConfiguration(
                id: manual.id, name: "Chat", domain: "example.test",
                key: "new-secret", modelID: "chat-model", upstreamAPIFormat: .chatCompletions)
        }
        #expect(try Data(contentsOf: fixture.auth) == auth)
        #expect(try Data(contentsOf: fixture.config) == config)
        #expect(try await fixture.store.manualConfigurationDetails(id: manual.id).key == "old-secret")
    }

    #if canImport(Darwin)
        @Test func registryFailureRollsBackTheCredentialAndActiveConfiguration() async throws {
            let fixture = try EditingFixture()
            defer { fixture.clean() }
            let manual = try await fixture.add()
            try await fixture.service.switchAccount(to: manual.id)
            let auth = try Data(contentsOf: fixture.auth)
            let config = try Data(contentsOf: fixture.config)
            let registry = fixture.root.appending(path: "store/accounts.json")
            guard Darwin.chflags(registry.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
            defer { _ = Darwin.chflags(registry.path, 0) }
            await #expect(throws: (any Error).self) { try await fixture.edit(manual.id) }
            #expect(try Data(contentsOf: fixture.auth) == auth)
            #expect(try Data(contentsOf: fixture.config) == config)
            #expect(try await fixture.store.manualConfigurationDetails(id: manual.id).key == "old-secret")
        }
    #endif
}

private struct EditingFixture {
    let root: URL
    let active: URL
    let store: AccountStore
    var auth: URL { active.appending(path: "auth.json") }
    var config: URL { active.appending(path: "config.toml") }
    var service: SwitchService { SwitchService(desktop: EditingDesktop(), store: store, codex: CredentialIdentity()) }
    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "manual-edit-\(UUID())")
        active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
    }
    func add() async throws -> AccountProfile {
        try await store.addManualConfiguration(
            name: "Old", domain: "old.example.test", key: "old-secret", modelID: "old-model")
        return try #require(try await store.loadRegistry().accounts.last)
    }
    func addBrowser() async throws -> AccountProfile {
        try TestAuthFixture.authJSON(accountID: "browser", email: "browser@example.test").write(to: auth)
        return try #require(try await store.syncActiveCredential().accounts.first)
    }
    func edit(_ id: UUID) async throws {
        try await store.updateManualConfiguration(
            id: id, name: "New", domain: "new.example.test",
            key: "new-secret", modelID: "new-model", upstreamAPIFormat: .responses)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
}

private struct EditingDesktop: DesktopControlling {
    func closeDesktop() async throws {}
    func reopenDesktop() async throws {}
}
