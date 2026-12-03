import Foundation
import SwitcherCore
import Testing

@testable import CodexAccountSwitcher

@MainActor
struct LocalRoutingCoordinatorTests {
    @Test(arguments: [UpstreamAPIFormat.responses, .chatCompletions])
    func selectingAManualConfigurationAlwaysRoutesWithoutADirectSwitch(format: UpstreamAPIFormat) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "unified-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "active"))
        try await store.addManualConfiguration(name: "Gateway", domain: "example.test", key: "key",
            modelID: "stale-model", upstreamAPIFormat: format)
        let account = try #require(try await store.loadRegistry().accounts.first)
        let router = LocalRoutingCoordinator(store: store, manualConfigurationClient: RoutingValidationFixture())
        let model = AppModel(store: store, codex: RoutingModelClient(), switchService: RejectDirectSwitch(), routing: router)
        await model.start()
        await model.switchAccount(to: account.id)
        #expect(model.visibleError == nil)
        #expect(model.routingTarget?.id == account.id)
        #expect(router.currentUpstream?.model == "test-model")
        #expect(router.modelIDs == ["test-model"])
        #expect(try await store.loadRegistry().activeAccountID == nil)
        try await router.stop()
    }

    @Test func legacyActiveManualConfigurationMigratesOnStartup() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "legacy-auto-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "active"))
        try await store.addManualConfiguration(name: "Legacy", domain: "example.test", key: "key")
        let account = try #require(try await store.loadRegistry().accounts.first)
        try await store.activateTargetCredential(id: account.id)
        try await store.commitActiveAccountID(account.id)
        let router = LocalRoutingCoordinator(store: store, manualConfigurationClient: RoutingValidationFixture())
        let model = AppModel(store: store, codex: RoutingModelClient(), switchService: RejectDirectSwitch(), routing: router)
        await model.start()
        #expect(model.visibleError == nil)
        #expect(model.routingTarget?.id == account.id)
        #expect(router.modelIDs == ["test-model"])
        try await router.stop()
    }

    @Test func changingDomainsReplacesTheCatalogAndRequiresAManualRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "model-refresh-route-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "active"))
        try await store.addManualConfiguration(name: "First", domain: "one.example.test", key: "one", modelID: "ignored")
        try await store.addManualConfiguration(name: "Second", domain: "two.example.test", key: "two")
        let accounts = try await store.loadRegistry().accounts
        let router = LocalRoutingCoordinator(store: store, manualConfigurationClient: DomainModels())
        try await router.route(to: accounts[0].id)
        #expect(router.modelIDs == ["one-z", "one-a"])
        try await router.route(to: accounts[1].id)
        #expect(router.modelIDs == ["two-only"])
        #expect(router.currentUpstream?.model == "two-only")
        #expect(router.requiresManualRestart)
        let state = try #require(try await store.routingConfigurationState())
        #expect(state.modelIDs == ["two-only"])
        let config = String(decoding: state.installedConfig, as: UTF8.self)
        #expect(config.contains("model = \"two-only\""))
        #expect(!config.contains("one-z"))
        let catalog = try Data(contentsOf: await store.routingModelCatalogURL)
        #expect(!String(decoding: catalog, as: UTF8.self).contains("one-z"))
        try await router.stop()
    }

    @Test func failedValidationDoesNotStartRoutingOrCloseDesktop() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "routing-validation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        let config = Data("model = \"keep-model\"\n".utf8)
        try config.write(to: active.appending(path: "config.toml"))
        let auth = Data("existing-auth".utf8)
        try auth.write(to: active.appending(path: "auth.json"))
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
        try await store.addManualConfiguration(
            name: "Gateway", domain: "example.test", key: "fixture-key", modelID: "model")
        let profile = try #require(try await store.loadRegistry().accounts.first)
        let client = ModelListClient { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
            let url = try #require(request.url)
            return (
                Data(),
                try #require(
                    HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))
            )
        }
        let coordinator = LocalRoutingCoordinator(
            store: store, manualConfigurationClient: client)
        await #expect(throws: ModelListError.authentication) {
            try await coordinator.route(to: profile.id)
        }
        #expect(!coordinator.requiresManualRestart)
        #expect(coordinator.target == nil)
        #expect(!coordinator.isBusy)
        #expect(try await store.routingConfigurationState() == nil)
        #expect(try Data(contentsOf: active.appending(path: "auth.json")) == auth)
        #expect(try Data(contentsOf: active.appending(path: "config.toml")) == config)
    }

    @Test func editingTheCurrentRouteRefreshesItsModelKeyAndProtocol() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "routing-edit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let active = root.appending(path: "active")
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
        try await store.addManualConfiguration(
            name: "Old", domain: "example.test", key: "old-secret", modelID: "old-model")
        let profile = try #require(try await store.loadRegistry().accounts.first)
        let coordinator = LocalRoutingCoordinator(
            store: store, manualConfigurationClient: RoutingValidationFixture())
        try await coordinator.route(to: profile.id)
        try await store.updateManualConfiguration(
            id: profile.id, name: "Edited", domain: "new.example.test",
            key: "new-secret", modelID: "new-model", upstreamAPIFormat: .chatCompletions)
        try await coordinator.route(to: profile.id)
        #expect(coordinator.target?.displayName == "Edited")
        #expect(coordinator.target?.modelID == "new-model")
        #expect(coordinator.target?.upstreamAPIFormat == .chatCompletions)
        #expect(try await store.routingUpstreamCredential(id: profile.id).key == "new-secret")
        #expect(
            try String(contentsOf: active.appending(path: "config.toml"), encoding: .utf8).contains(
                "web_search = \"disabled\""))
        #expect(coordinator.requiresManualRestart)
        try await coordinator.stop()
    }

    @Test func sameFormatSwitchesAreHotAndExitRestoresDirectFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "routing-coordinator-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        let configURL = active.appending(path: "config.toml")
        let original = Data("model = \"direct-model\"\nweb_search = \"cached\"\n".utf8)
        try original.write(to: configURL)
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
        for (name, format) in [("One", UpstreamAPIFormat.responses), ("Two", .responses), ("Chat", .chatCompletions)] {
            try await store.addManualConfiguration(
                name: name, domain: "example.test", key: "private-key", modelID: name, upstreamAPIFormat: format)
        }
        let profiles = try await store.loadRegistry().accounts
        let coordinator = LocalRoutingCoordinator(
            store: store, manualConfigurationClient: RoutingValidationFixture())
        try await coordinator.route(to: profiles[0].id)
        let firstConfig = try Data(contentsOf: configURL)
        let authURL = active.appending(path: "auth.json")
        let firstAuth = try Data(contentsOf: authURL)
        try await coordinator.route(to: profiles[1].id)
        #expect(try Data(contentsOf: configURL) == firstConfig)
        #expect(try Data(contentsOf: authURL) == firstAuth)
        #expect(coordinator.requiresManualRestart)
        try await coordinator.route(to: profiles[2].id)
        #expect(try String(contentsOf: configURL, encoding: .utf8).contains("web_search = \"disabled\""))
        #expect(coordinator.requiresManualRestart)
        try await coordinator.suspendForTermination()
        #expect(try Data(contentsOf: configURL) == original)
        #expect(!FileManager.default.fileExists(atPath: authURL.path))
        let resumed = LocalRoutingCoordinator(
            store: store, manualConfigurationClient: RoutingValidationFixture())
        try await resumed.resume()
        #expect(resumed.target?.id == profiles[2].id)
        #expect(try Data(contentsOf: authURL) == firstAuth)
        #expect(resumed.requiresManualRestart)
        try await resumed.stop()
        #expect(try await store.routingConfigurationState() == nil)
        #expect(try Data(contentsOf: configURL) == original)
    }
}

private struct RoutingValidationFixture: ModelListFetching {
    func fetchModels(domain: String, key: String) async throws -> [String] { ["test-model"] }
}

private struct DomainModels: ModelListFetching {
    func fetchModels(domain: String, key: String) async throws -> [String] {
        domain.contains("one.example.test") ? ["one-z", "one-a"] : ["two-only"]
    }
}

private struct RoutingModelClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        try await CredentialIdentity().readIdentity(profileHome: profileHome)
    }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage { throw CodexClientError.identityUnavailable }
    func login(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        throw CodexClientError.identityUnavailable
    }
}

private struct RejectDirectSwitch: SwitchServicing {
    func switchAccount(to targetID: UUID) async throws {
        throw CodexClientError.loginFailed("A manual configuration must never use the direct switch service.")
    }
}
