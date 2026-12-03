import Foundation
import Testing

@testable import SwitcherCore

struct RoutingConfigurationTests {
    @Test func modelCatalogReplacesTheEntirePickerAndRestoresTheOriginalCatalog() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let original = Data("model = \"old-model\"\nmodel_catalog_json = \"/original/catalog.json\"\n".utf8)
        try original.write(to: fixture.config)
        let first = try await fixture.add(name: "One", key: "key-one", modelID: "stale-fixed-model")
        let second = try await fixture.add(name: "Two", key: "key-two", modelID: nil)
        let models = ["upstream-z", "upstream-a"]
        try await fixture.store.beginRoutingConfiguration(targetID: first.id, port: 19006, token: "local-token", models: models)
        let catalog = await fixture.store.routingModelCatalogURL
        func identifiers() throws -> [String] {
            let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any])
            return try #require(object["models"] as? [[String: Any]]).compactMap { $0["slug"] as? String }
        }
        #expect(try identifiers() == models)
        let installed = try String(contentsOf: fixture.config, encoding: .utf8)
        #expect(installed.hasPrefix("model_catalog_json = "))
        #expect(installed.contains(catalog.path))
        #expect(installed.contains("model = \"upstream-z\""))
        #expect(!installed.contains("stale-fixed-model") && !installed.contains("/original/catalog.json"))
        #expect(try FileManager.default.attributesOfItem(atPath: catalog.path)[.posixPermissions] as? Int == 0o600)
        if let directory = ProcessInfo.processInfo.environment["SWITCHER_ROUTING_CAPTURE_DIR"] {
            try exportModelListFixture(fixture: fixture, catalog: catalog, models: models, to: directory, name: "first")
        }
        try await fixture.store.setRoutingTarget(id: second.id, models: ["second-only"])
        #expect(try identifiers() == ["second-only"])
        #expect(try String(contentsOf: fixture.config, encoding: .utf8).contains("model = \"second-only\""))
        if let directory = ProcessInfo.processInfo.environment["SWITCHER_ROUTING_CAPTURE_DIR"] {
            try exportModelListFixture(fixture: fixture, catalog: catalog, models: ["second-only"], to: directory, name: "second")
        }
        try await fixture.store.restoreRoutingConfiguration(preserveMode: true)
        #expect(!FileManager.default.fileExists(atPath: catalog.path))
        try await fixture.store.installSavedRoutingConfiguration(models: ["refreshed-only"])
        #expect(try identifiers() == ["refreshed-only"])
        try await fixture.store.restoreRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.config) == original)
        #expect(!FileManager.default.fileExists(atPath: catalog.path))
    }

    @Test func failedCatalogSwitchKeepsThePreviousCatalogAndState() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let first = try await fixture.add(name: "One", key: "key-one")
        let second = try await fixture.add(name: "Two", key: "key-two")
        try await fixture.store.beginRoutingConfiguration(targetID: first.id, port: 19007, token: "local", models: ["first"])
        let catalog = await fixture.store.routingModelCatalogURL
        let data = try Data(contentsOf: catalog)
        let edited = Data("# external change\n".utf8)
        try edited.write(to: fixture.config)
        await #expect(throws: ManualConfigurationError.configChanged) {
            try await fixture.store.setRoutingTarget(id: second.id, models: ["second"])
        }
        #expect(try Data(contentsOf: catalog) == data)
        #expect(try await fixture.store.routingConfigurationState()?.targetID == first.id)
        #expect(try Data(contentsOf: fixture.config) == edited)
    }

    @Test(arguments: [false, true])
    func legacyManualDirectMigratesWithoutRetainingADirectAPIFallback(hasOfficialLogin: Bool) async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let original = Data("model = \"original\"\n".utf8)
        try original.write(to: fixture.config)
        let officialAuth = try TestAuthFixture.authJSON(accountID: "official", email: "official@example.test")
        if hasOfficialLogin {
            try officialAuth.write(to: fixture.auth)
            _ = try await fixture.store.syncActiveCredential()
        }
        let manual = try await fixture.add(name: "Legacy", key: "real-key")
        try await fixture.store.activateTargetCredential(id: manual.id)
        try await fixture.store.commitActiveAccountID(manual.id)
        try await fixture.store.beginRoutingConfiguration(targetID: manual.id, port: 19008, token: "local", models: ["auto-model"])
        #expect(try await fixture.store.loadRegistry().activeAccountID != manual.id)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appending(path: "store/manual-config-state.json").path))
        try await fixture.store.restoreRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.config) == original)
        if hasOfficialLogin { #expect(try Data(contentsOf: fixture.auth) == officialAuth) }
        else { #expect(!FileManager.default.fileExists(atPath: fixture.auth.path)) }
        #expect(try await fixture.store.routingUpstreamCredential(id: manual.id).key == "real-key")
    }

    @Test func oldSavedRoutesMigrateTheirManualDirectRestorationSnapshot() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let original = Data("model = \"official-default\"\n".utf8)
        try original.write(to: fixture.config)
        let manual = try await fixture.add(name: "Legacy", key: "old-upstream-key")
        try await fixture.store.activateTargetCredential(id: manual.id)
        try await fixture.store.commitActiveAccountID(manual.id)
        let manualConfig = try Data(contentsOf: fixture.config)
        let manualAuth = try Data(contentsOf: fixture.auth)
        let manualStateURL = fixture.root.appending(path: "store/manual-config-state.json")
        let manualState = try Data(contentsOf: manualStateURL)
        try await fixture.store.beginRoutingConfiguration(targetID: manual.id, port: 19009, token: "local")
        let stateURL = fixture.root.appending(path: "store/routing-state.json")
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: stateURL)) as? [String: Any])
        saved["originalConfig"] = manualConfig.base64EncodedString()
        saved["originalCredential"] = manualAuth.base64EncodedString()
        saved.removeValue(forKey: "modelIDs")
        try JSONSerialization.data(withJSONObject: saved).write(to: stateURL)
        try manualState.write(to: manualStateURL)
        try await fixture.store.installSavedRoutingConfiguration(models: ["new-automatic-model"])
        #expect(!FileManager.default.fileExists(atPath: manualStateURL.path))
        try await fixture.store.restoreRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.config) == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.auth.path))
    }

    @Test func routingNeverOverwritesUpstreamKeysAndRestoresTheDirectAccount() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let directAuth = try TestAuthFixture.authJSON(accountID: "direct", email: "direct@example.test")
        try directAuth.write(to: fixture.auth)
        _ = try await fixture.store.syncActiveCredential()
        let directConfig = Data("model = \"original-model\"\n".utf8)
        try directConfig.write(to: fixture.config)
        let first = try await fixture.add(name: "One", key: "real-key-one")
        let second = try await fixture.add(name: "Two", key: "real-key-two")
        try await fixture.store.beginRoutingConfiguration(targetID: first.id, port: 19001, token: "local-token")
        let installedAuth = try Data(contentsOf: fixture.auth)
        let installedConfig = try Data(contentsOf: fixture.config)
        #expect(!String(decoding: installedAuth, as: UTF8.self).contains("real-key"))
        #expect(String(decoding: installedConfig, as: UTF8.self).contains("http://127.0.0.1:19001/v1"))
        let registry = try await fixture.store.syncActiveCredential()
        #expect(registry.accounts.count == 3)
        #expect(registry.accounts.first(where: { $0.id == registry.activeAccountID })?.accountID == "direct")
        try await fixture.store.setRoutingTarget(id: second.id)
        #expect(try Data(contentsOf: fixture.auth) == installedAuth)
        #expect(try Data(contentsOf: fixture.config) == installedConfig)
        #expect(try await fixture.store.routingUpstreamCredential(id: first.id).key == "real-key-one")
        #expect(try await fixture.store.routingUpstreamCredential(id: second.id).key == "real-key-two")
        await #expect(throws: AccountStoreError.accountOperationInProgress) {
            try await fixture.store.saveCurrentCredential()
        }
        await #expect(throws: AccountStoreError.cannotRemoveActiveAccount) {
            try await fixture.store.removeAccount(id: second.id)
        }
        try await fixture.store.restoreRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.auth) == directAuth)
        #expect(try Data(contentsOf: fixture.config) == directConfig)
        #expect(try await fixture.store.routingConfigurationState() == nil)
    }

    @Test func routeCanStartWithoutPinningAModelInCodexConfiguration() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let original = Data("model = \"old-codex-model\"\nmodel_provider = \"openai\"\n".utf8)
        try original.write(to: fixture.config)
        let profile = try await fixture.add(name: "API", key: "real-key", modelID: nil)
        #expect(try await fixture.store.routingUpstreamCredential(id: profile.id).model == nil)
        try await fixture.store.beginRoutingConfiguration(targetID: profile.id, port: 19005, token: "local-token")
        let installed = try String(contentsOf: fixture.config, encoding: .utf8)
        #expect(!installed.contains("model = \"old-codex-model\""))
        #expect(!installed.contains("switcher-routed-model"))
        try await fixture.store.restoreRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.config) == original)
    }

    @Test func orderlyExitPreservesModeAndRestartReinstallsTheSameEndpoint() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let profile = try await fixture.add(name: "Chat", key: "real-key", format: .chatCompletions)
        try await fixture.store.beginRoutingConfiguration(targetID: profile.id, port: 19002, token: "local-token")
        let expectedAuth = try Data(contentsOf: fixture.auth)
        let expectedConfig = try Data(contentsOf: fixture.config)
        try await fixture.store.restoreRoutingConfiguration(preserveMode: true)
        #expect(!FileManager.default.fileExists(atPath: fixture.auth.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.config.path))
        #expect(try await fixture.store.routingConfigurationState()?.targetID == profile.id)
        #expect(try await fixture.store.routingUpstreamCredential(id: profile.id).format == .chatCompletions)
        try await fixture.store.installSavedRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.auth) == expectedAuth)
        #expect(try Data(contentsOf: fixture.config) == expectedConfig)
    }

    @Test func directEditsMadeWhileSwitcherIsClosedBecomeTheNewRestorationBaseline() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let profile = try await fixture.add(name: "API", key: "real-key")
        try await fixture.store.beginRoutingConfiguration(targetID: profile.id, port: 19004, token: "local-token")
        try await fixture.store.restoreRoutingConfiguration(preserveMode: true)
        let changed = Data("model = \"changed-while-closed\"\n".utf8)
        try changed.write(to: fixture.config)
        try await fixture.store.installSavedRoutingConfiguration()
        try await fixture.store.restoreRoutingConfiguration()
        #expect(try Data(contentsOf: fixture.config) == changed)
    }

    @Test func externalChangesAreNeverOverwrittenDuringRestoration() async throws {
        let fixture = try RoutingStoreFixture()
        defer { fixture.clean() }
        let profile = try await fixture.add(name: "API", key: "real-key")
        try await fixture.store.beginRoutingConfiguration(targetID: profile.id, port: 19003, token: "local-token")
        let edited = Data("# user edited this\n".utf8)
        try edited.write(to: fixture.config)
        await #expect(throws: ManualConfigurationError.self) { try await fixture.store.restoreRoutingConfiguration() }
        #expect(try Data(contentsOf: fixture.config) == edited)
        #expect(try await fixture.store.routingConfigurationState() != nil)
    }
}

private struct RoutingStoreFixture {
    let root: URL
    let store: AccountStore
    let active: URL
    var auth: URL { active.appending(path: "auth.json") }
    var config: URL { active.appending(path: "config.toml") }
    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "routing-store-\(UUID())")
        active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
    }
    func add(name: String, key: String, format: UpstreamAPIFormat = .responses,
             modelID: String? = "model") async throws -> AccountProfile {
        try await store.addManualConfiguration(
            name: name, domain: "example.test", key: key, modelID: modelID, upstreamAPIFormat: format)
        return try #require(try await store.loadRegistry().accounts.last)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
}

private func exportModelListFixture(fixture: RoutingStoreFixture, catalog: URL, models: [String],
                                    to directory: String, name: String) throws {
    let target = URL(fileURLWithPath: directory).appending(path: name)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try Data(contentsOf: fixture.config).write(to: target.appending(path: "config.toml"))
    try Data(contentsOf: fixture.auth).write(to: target.appending(path: "auth.json"))
    try Data(contentsOf: catalog).write(to: target.appending(path: "catalog.json"))
    try JSONEncoder().encode(models).write(to: target.appending(path: "expected.json"))
}
