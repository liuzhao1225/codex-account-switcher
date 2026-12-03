import Foundation
import Testing

@testable import SwitcherCore

#if canImport(Darwin)
    import Darwin
#endif

struct ManualConfigurationTests {
    @Test(arguments: [
        "api.example.test", "https://api.example.test", "https://api.example.test/", "http://localhost:8080",
    ])
    func normalizesBareDomains(domain: String) throws {
        let input = try ManualAPIConfiguration(name: " Work ", domain: domain, key: " fixture-key ")
        #expect(input.name == "Work")
        #expect(input.baseURL.hasSuffix("/v1"))
        #expect(input.key == "fixture-key")
    }

    @Test(arguments: [
        "ftp://example.test", "https://user:pass@example.test/v1", "https://example.test?key=secret",
        "https://example.test/#fragment", "https://", "https://bad host/v1",
    ])
    func rejectsInvalidURLs(domain: String) throws {
        #expect(throws: ManualConfigurationError.self) {
            try ManualAPIConfiguration(name: "Work", domain: domain, key: "fixture-key")
        }
    }

    @Test(arguments: ["", "   ", "key\nsecond-line", "key with space"])
    func rejectsInvalidKeys(key: String) throws {
        #expect(throws: ManualConfigurationError.self) {
            try ManualAPIConfiguration(name: "Work", domain: "example.test", key: key)
        }
    }

    @Test func preservesExplicitPathsAndRejectsEmptyName() throws {
        let input = try ManualAPIConfiguration(name: "Work", domain: "https://example.test/custom/api", key: "key")
        #expect(input.baseURL == "https://example.test/custom/api")
        #expect(throws: ManualConfigurationError.self) {
            try ManualAPIConfiguration(name: " \n ", domain: "example.test", key: "key")
        }
    }

    @Test func savesPrivateKeyWithoutActivatingOrExposingItInMetadata() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let profile = try await fixture.add(name: "Work")
        #expect(profile.displayName == "Work")
        #expect(profile.apiBaseURL == "https://example.test/v1")
        #expect(try await fixture.store.loadRegistry().activeAccountID == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.auth.path))
        let home = await fixture.store.profileHome(id: profile.id)
        let auth = try Data(contentsOf: home.appending(path: "auth.json"))
        #expect(try CredentialIdentity.decode(auth)?.matches(profile) == true)
        let metadata = try String(contentsOf: fixture.root.appending(path: "store/accounts.json"), encoding: .utf8)
        #expect(!metadata.contains("fixture-secret"))
        #if !os(Windows)
            let permissions =
                try FileManager.default.attributesOfItem(atPath: home.appending(path: "auth.json").path)[
                    .posixPermissions] as? NSNumber
            #expect(permissions?.intValue == 0o600)
        #endif
    }

    @Test func switchesBetweenManualAndBrowserAccountsAndRestoresSettings() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let original = Data(
            "model = \"gpt-5\"\nmodel_provider = \"openai\" # preserve\n[features]\nshell_snapshot = false\n".utf8)
        try original.write(to: fixture.config)
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        let other = try await fixture.add(name: "Other", domain: "https://other.example.test/custom")
        for target in [api, other, browser] {
            try await fixture.service.switchAccount(to: target.id)
            #expect(try await fixture.store.loadRegistry().activeAccountID == target.id)
            #expect(try await CredentialIdentity().readIdentity(profileHome: fixture.active).matches(target))
            let config = try String(contentsOf: fixture.config, encoding: .utf8)
            if let baseURL = target.apiBaseURL {
                #expect(config.contains("base_url = \"\(baseURL)\""))
                #expect(config.contains("wire_api = \"responses\""))
                #expect(config.contains("model = \"gpt-5\""))
                #expect(config.contains("[features]\nshell_snapshot = false"))
                #expect(!config.contains("fixture-secret"))
                let synced = try await fixture.store.syncActiveCredential()
                #expect(synced.accounts.count == 3)
                #expect(synced.activeAccountID == target.id)
            }
        }
        #expect(try Data(contentsOf: fixture.config) == original)
        #expect(
            !FileManager.default.fileExists(atPath: fixture.root.appending(path: "store/manual-config-state.json").path)
        )
    }

    @Test func rollbackRestoresBothFilesAfterFailedVerification() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        let originalAuth = try Data(contentsOf: fixture.auth)
        let originalConfig = Data("model = \"gpt-5\"\n".utf8)
        try originalConfig.write(to: fixture.config)
        let failing = SwitchService(desktop: ManualDesktop(), store: fixture.store, codex: RejectManualIdentity())
        await #expect(throws: OperationError.self) { try await failing.switchAccount(to: api.id) }
        #expect(try Data(contentsOf: fixture.auth) == originalAuth)
        #expect(try Data(contentsOf: fixture.config) == originalConfig)
        #expect(try await fixture.store.loadRegistry().activeAccountID == browser.id)
    }

    @Test func firstActivationRollbackRestoresAbsenceOfFiles() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let api = try await fixture.add(name: "Work")
        let failing = SwitchService(desktop: ManualDesktop(), store: fixture.store, codex: RejectManualIdentity())
        await #expect(throws: OperationError.self) { try await failing.switchAccount(to: api.id) }
        #expect(!FileManager.default.fileExists(atPath: fixture.auth.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.config.path))
        #expect(try await fixture.store.loadRegistry().activeAccountID == nil)
    }

    @Test func rollbackFromBrowserToManualRestoresManualConfig() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        try await fixture.service.switchAccount(to: api.id)
        let config = try Data(contentsOf: fixture.config)
        let auth = try Data(contentsOf: fixture.auth)
        let home = await fixture.store.profileHome(id: browser.id)
        try Data("invalid".utf8).write(to: home.appending(path: "auth.json"))
        await #expect(throws: OperationError.self) { try await fixture.service.switchAccount(to: browser.id) }
        #expect(try Data(contentsOf: fixture.config) == config)
        #expect(try Data(contentsOf: fixture.auth) == auth)
        #expect(try await fixture.store.loadRegistry().activeAccountID == api.id)
    }

    #if canImport(Darwin)
        @Test func registryCommitFailureRestoresCredentialAndConfiguration() async throws {
            let fixture = try ManualFixture()
            defer { fixture.clean() }
            let browser = try await fixture.addBrowser()
            let api = try await fixture.add(name: "Work")
            let originalConfig = Data("model = \"gpt-5\"\n".utf8)
            try originalConfig.write(to: fixture.config)
            let originalAuth = try Data(contentsOf: fixture.auth)
            let registryURL = fixture.root.appending(path: "store/accounts.json")
            guard Darwin.chflags(registryURL.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
            defer { _ = Darwin.chflags(registryURL.path, 0) }
            do {
                try await fixture.service.switchAccount(to: api.id)
                Issue.record("The immutable registry must prevent committing the switch.")
            } catch let error as OperationError {
                #expect(error.stage == .commitActiveAccountID)
            }
            #expect(try Data(contentsOf: fixture.config) == originalConfig)
            #expect(try Data(contentsOf: fixture.auth) == originalAuth)
            #expect(try await fixture.store.loadRegistry().activeAccountID == browser.id)
        }
    #endif

    @Test func unsupportedConfigurationIsPreservedOnFailure() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        _ = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        let config = Data("model_providers = {}\n".utf8)
        try config.write(to: fixture.config)
        let auth = try Data(contentsOf: fixture.auth)
        await #expect(throws: OperationError.self) { try await fixture.service.switchAccount(to: api.id) }
        #expect(try Data(contentsOf: fixture.config) == config)
        #expect(try Data(contentsOf: fixture.auth) == auth)
    }

    @Test func editedProviderStopsSwitchWithoutOverwritingIt() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        try await fixture.service.switchAccount(to: api.id)
        let edited = Data(
            try String(contentsOf: fixture.config, encoding: .utf8)
                .replacingOccurrences(
                    of: "https://example.test/v1", with: "https://changed.example.test/v1"
                ).utf8)
        try edited.write(to: fixture.config)
        let auth = try Data(contentsOf: fixture.auth)
        await #expect(throws: OperationError.self) {
            try await fixture.service.switchAccount(to: browser.id)
        }
        #expect(try Data(contentsOf: fixture.config) == edited)
        #expect(try Data(contentsOf: fixture.auth) == auth)
        #expect(try await fixture.store.loadRegistry().activeAccountID == api.id)
    }

    @Test func supportsMultilineSettingsAndQuotedSelectors() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let api = try await fixture.add(name: "Work \"API\"")
        let original = Data(
            "\"model_provider\" = 'openai'\nprofile = \"work\"\nforced_login_method = \"chatgpt\"\ninstructions = '''\nmodel_provider = \"inside string\"\n[not_a_table]\n'''\n[profiles.work]\nmodel_provider = \"openai\"\n"
                .utf8)
        let generated = try String(
            decoding: ManualAPIConfiguration.config(original: original, profile: api), as: UTF8.self)
        #expect(generated.contains("model_provider = \"inside string\""))
        #expect(generated.contains("[profiles.work]\nmodel_provider = \"openai\""))
        #expect(!generated.contains("profile = \"work\""))
        #expect(!generated.contains("forced_login_method"))
        #expect(generated.contains("name = \"Work \\\"API\\\"\""))
        #expect(!generated.contains("\\/"))
    }

    @Test @MainActor func controllerSkipsRemoteQueriesAndSnapshotContainsNoKey() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let client = NoManualQueries()
        let model = AccountController(
            store: fixture.store, codex: client, switchService: fixture.service,
            subscriptionClient: client, manualConfigurationClient: ManualModelListFixture())
        await model.start()
        try await model.addManualConfiguration(name: "Work", domain: "example.test", key: "fixture-secret")
        #expect(model.accounts.count == 1)
        let profile = try #require(model.accounts.first)
        await model.switchAccount(to: profile.id)
        await model.waitForWeeklyUsageRefresh()
        #expect(model.activeAccountID == profile.id)
        #expect(model.activeIdentityConfirmed)
        #expect(model.visibleError == nil)
        #expect(await client.remoteCalls == 0)
        let snapshot = try JSONEncoder().encode(model.snapshot(includeStrings: true))
        #expect(!String(decoding: snapshot, as: UTF8.self).contains("fixture-secret"))
        model.stopBackgroundUsageRefresh()
        await model.waitForWeeklyUsageRefresh()
    }

    @Test func selectedModelPersistsAndOverridesOnlyTheManualConfiguration() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let original = Data("model = \"original-model\" # keep\n[features]\nplugins = false\n".utf8)
        try original.write(to: fixture.config)
        let browser = try await fixture.addBrowser()
        try await fixture.store.addManualConfiguration(
            name: "Selected", domain: "example.test",
            key: "fixture-secret", modelID: " provider/model-b ")
        let api = try #require(try await fixture.store.loadRegistry().accounts.last)
        #expect(api.modelID == "provider/model-b")
        let reopened = AccountStore(baseURL: fixture.root.appending(path: "store"), activeHomeURL: fixture.active)
        #expect(try await reopened.profile(id: api.id).modelID == "provider/model-b")
        try await fixture.service.switchAccount(to: api.id)
        let generated = try String(contentsOf: fixture.config, encoding: .utf8)
        #expect(generated.hasPrefix("model = \"provider/model-b\"\n"))
        #expect(!generated.contains("original-model"))
        #expect(generated.contains("[features]\nplugins = false"))
        try await fixture.service.switchAccount(to: browser.id)
        #expect(try Data(contentsOf: fixture.config) == original)
    }

    @Test(arguments: ["", " ", "model\nmalicious = true", String(repeating: "a", count: 513)])
    func rejectsInvalidSelectedModels(modelID: String) throws {
        #expect(throws: ManualConfigurationError.self) {
            try ManualAPIConfiguration(name: "Work", domain: "example.test", key: "key", modelID: modelID)
        }
    }

    @Test func missingProviderCanBeReappliedWithoutLosingNewUnrelatedSettings() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let manual = try await fixture.add(name: "Gateway")
        try await fixture.service.switchAccount(to: manual.id)
        let changed = Data("personality = \"friendly\"\n".utf8)
        try changed.write(to: fixture.config)
        #expect(try await fixture.store.syncActiveCredential().activeAccountID == manual.id)
        #expect(try Data(contentsOf: fixture.config) == changed)
        try await fixture.store.reapplyManualConfiguration(id: manual.id)
        let repaired = try String(contentsOf: fixture.config, encoding: .utf8)
        #expect(repaired.contains("base_url = \"https://example.test/v1\""))
        #expect(repaired.contains("model_provider = \"switcher_"))
        #expect(repaired.contains("personality = \"friendly\""))
        #expect(try await fixture.store.syncActiveCredential().activeAccountID == manual.id)
        try await fixture.service.switchAccount(to: browser.id)
        #expect(try Data(contentsOf: fixture.config) == changed)
    }

    @Test func switchingPreservesUnrelatedEditsAcrossManualAccountsAndRestart() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let original =
            "model = \"original\"\nmodel_provider = \"openai\"\n[features]\nshell_snapshot = false\n"
        try Data(original.utf8).write(to: fixture.config)
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        let other = try await fixture.add(name: "Other")
        try await fixture.service.switchAccount(to: api.id)
        let edited =
            try String(contentsOf: fixture.config, encoding: .utf8)
            .replacingOccurrences(
                of: "model = \"original\"",
                with: "model = \"user-model\"\nmodel_reasoning_effort = \"high\""
            )
            .replacingOccurrences(of: "shell_snapshot = false", with: "shell_snapshot = true")
            + "# keep my comment\n[projects.\"/tmp/project\"]\ntrust_level = \"trusted\"\n"
        try Data(edited.utf8).write(to: fixture.config)
        let reopened = AccountStore(
            baseURL: fixture.root.appending(path: "store"), activeHomeURL: fixture.active)
        #expect(try await reopened.syncActiveCredential().activeAccountID == api.id)
        let service = SwitchService(
            desktop: ManualDesktop(), store: reopened, codex: CredentialIdentity())
        for target in [other, browser] {
            try await service.switchAccount(to: target.id)
            let config = try String(contentsOf: fixture.config, encoding: .utf8)
            #expect(config.contains("model = \"user-model\""))
            #expect(config.contains("model_reasoning_effort = \"high\""))
            #expect(config.contains("shell_snapshot = true"))
            #expect(
                config.contains(
                    "# keep my comment\n[projects.\"/tmp/project\"]\ntrust_level = \"trusted\""))
        }
        let restored = try String(contentsOf: fixture.config, encoding: .utf8)
        #expect(restored.contains("model_provider = \"openai\""))
        #expect(!restored.contains("switcher_"))
    }

    @Test func externallyRemovedOverlayCanSwitchBackWithoutLosingEdits() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let original = Data("model = \"original\"\n".utf8)
        try original.write(to: fixture.config)
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        try await fixture.service.switchAccount(to: api.id)
        let edited = Data("model = \"new-model\"\n[features]\nplugins = false\n".utf8)
        try edited.write(to: fixture.config)
        try await fixture.service.switchAccount(to: browser.id)
        #expect(try Data(contentsOf: fixture.config) == edited)
    }

    @Test func mergeDoesNotInterpretMultilineContentsAsOverlayKeys() throws {
        let id = UUID()
        let profile = AccountProfile(
            id: id, displayName: "Work", email: nil, accountID: nil,
            createdAt: Date(), apiBaseURL: "https://example.test/v1", modelID: "selected")
        let original = Data(
            "model = \"original\"\ninstructions = '''\nmodel_provider = \"inside string\"\n[not_a_table]\n'''\n"
                .utf8)
        let installed = try ManualAPIConfiguration.config(original: original, profile: profile)
        let current = Data(
            String(decoding: installed, as: UTF8.self)
                .replacingOccurrences(of: "model = \"selected\"", with: "model = \"user-choice\"")
                .replacingOccurrences(of: "inside string", with: "edited instructions").utf8)
        let restored = try #require(
            try ManualConfigState(original: original, installed: installed).restoringOriginal(
                in: current))
        let text = String(decoding: restored, as: UTF8.self)
        #expect(text.contains("model = \"user-choice\""))
        #expect(text.contains("model_provider = \"edited instructions\"\n[not_a_table]"))
        #expect(!text.contains("switcher_"))
    }

    @Test func failedSwitchRetainsUnrelatedEditsWhenRestoringManualAccount() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        try await fixture.service.switchAccount(to: api.id)
        let edited =
            try Data(contentsOf: fixture.config)
            + Data("# user comment\n[features]\nplugins = false\n".utf8)
        try edited.write(to: fixture.config)
        let browserHome = await fixture.store.profileHome(id: browser.id)
        try Data("invalid".utf8).write(to: browserHome.appending(path: "auth.json"))
        await #expect(throws: OperationError.self) {
            try await fixture.service.switchAccount(to: browser.id)
        }
        #expect(try await fixture.store.loadRegistry().activeAccountID == api.id)
        #expect(
            try await CredentialIdentity().readIdentity(profileHome: fixture.active).matches(api))
        let config = try String(contentsOf: fixture.config, encoding: .utf8)
        #expect(config.contains("# user comment\n[features]\nplugins = false"))
        #expect(config.contains("base_url = \"https://example.test/v1\""))
    }

    @Test func mergePreservesDeletedSettingsArraysAndQuotedSelectors() throws {
        let profile = AccountProfile(
            id: UUID(), displayName: "Work", email: nil, accountID: nil,
            createdAt: Date(), apiBaseURL: "https://example.test/v1")
        let original = Data(
            "'model_provider' = 'openai' # original\npersonality = \"friendly\"\n".utf8)
        let installed = try ManualAPIConfiguration.config(original: original, profile: profile)
        let current = Data(
            String(decoding: installed, as: UTF8.self)
                .replacingOccurrences(of: "personality = \"friendly\"\n", with: "")
                .appending("[[tools]]\nname = \"first\"\n[[tools]]\nname = \"second\"\n").utf8)
        let result = try #require(
            try ManualConfigState(original: original, installed: installed).restoringOriginal(
                in: current))
        let text = String(decoding: result, as: UTF8.self)
        #expect(text.contains("'model_provider' = 'openai' # original"))
        #expect(!text.contains("personality"))
        #expect(text.contains("[[tools]]\nname = \"first\"\n[[tools]]\nname = \"second\""))
    }

    @Test func conflictingLoginSelectorLeavesConfigurationAndCredentialsUntouched() async throws {
        let fixture = try ManualFixture()
        defer { fixture.clean() }
        let browser = try await fixture.addBrowser()
        let api = try await fixture.add(name: "Work")
        try await fixture.service.switchAccount(to: api.id)
        let current = Data(
            try String(contentsOf: fixture.config, encoding: .utf8)
                .replacingOccurrences(
                    of: "cli_auth_credentials_store = \"file\"",
                    with: "cli_auth_credentials_store = \"keyring\""
                ).utf8)
        try current.write(to: fixture.config)
        let auth = try Data(contentsOf: fixture.auth)
        await #expect(throws: OperationError.self) {
            try await fixture.service.switchAccount(to: browser.id)
        }
        #expect(try Data(contentsOf: fixture.auth) == auth)
        #expect(try Data(contentsOf: fixture.config) == current)
    }

    @Test func oldRegistryStillDecodes() throws {
        let old = Data("{\"id\":\"\(UUID())\",\"displayName\":\"Old\",\"createdAt\":0}".utf8)
        #expect(try JSONDecoder().decode(AccountProfile.self, from: old).apiBaseURL == nil)
    }
}

private struct ManualFixture {
    let root: URL
    let active: URL
    let store: AccountStore
    var auth: URL { active.appending(path: "auth.json") }
    var config: URL { active.appending(path: "config.toml") }
    var service: SwitchService {
        SwitchService(desktop: ManualDesktop(), store: store, codex: CredentialIdentity())
    }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "manual-config-\(UUID())")
        active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
    func add(name: String, domain: String = "example.test") async throws -> AccountProfile {
        try await store.addManualConfiguration(name: name, domain: domain, key: "fixture-secret")
        return try #require(try await store.loadRegistry().accounts.last)
    }
    func addBrowser() async throws -> AccountProfile {
        try TestAuthFixture.authJSON(accountID: "browser", email: "person@example.test").write(to: auth)
        return try #require(try await store.syncActiveCredential().accounts.first)
    }
}

private struct ManualDesktop: DesktopControlling {
    func closeDesktop() async throws {}
    func reopenDesktop() async throws {}
}

private struct RejectManualIdentity: CodexIdentityReading {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        let identity = try await CredentialIdentity().readIdentity(profileHome: profileHome)
        if identity.accountID?.hasPrefix("api-key:") == true { throw CodexClientError.identityUnavailable }
        return identity
    }
}

private actor NoManualQueries: AccountClient, SubscriptionClient {
    private(set) var remoteCalls = 0
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        try await CredentialIdentity().readIdentity(profileHome: profileHome)
    }
    func login(profileHome: URL) async throws -> AccountIdentity { throw CodexClientError.identityUnavailable }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage {
        remoteCalls += 1
        throw CodexClientError.identityUnavailable
    }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws
        -> ResetCreditOutcome
    {
        remoteCalls += 1
        throw CodexClientError.identityUnavailable
    }
    func readSubscription(credential: Data, expectedAccountID: String?, expectedEmail: String?) async throws
        -> LiveSubscription
    {
        remoteCalls += 1
        throw CodexClientError.identityUnavailable
    }
}

private struct ManualModelListFixture: ModelListFetching {
    func fetchModels(domain: String, key: String) async throws -> [String] { ["test-model"] }
}
