import Foundation
import Testing

@testable import SwitcherCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@MainActor
struct ManualConfigurationValidationTests {
    @Test func addAndEverySwitchValidateAgainBeforeChangingActiveFiles() async throws {
        let fixture = try await ValidationFixture()
        defer { fixture.clean() }
        let probe = ValidationRequests(statuses: [200, 401, 200, 403])
        let controller = fixture.controller(probe)
        try await controller.addManualConfiguration(
            name: "Gateway", domain: "example.test", key: "fixture-key")
        let manual = try #require(controller.accounts.first(where: { $0.isManualConfiguration }))
        #expect(await probe.count == 1)
        #expect(await fixture.desktop.calls.isEmpty)
        #expect(try Data(contentsOf: fixture.auth) == fixture.originalAuth)
        #expect(try Data(contentsOf: fixture.config) == fixture.originalConfig)

        await controller.switchAccount(to: manual.id)
        #expect(await probe.count == 2)
        #expect(
            controller.visibleError?.message
                == ModelListError.authentication.message(language: controller.settings.language))
        #expect(await fixture.desktop.calls.isEmpty)
        #expect(try Data(contentsOf: fixture.auth) == fixture.originalAuth)
        #expect(try Data(contentsOf: fixture.config) == fixture.originalConfig)
        #expect(try await fixture.store.loadRegistry().activeAccountID == fixture.browser.id)

        await controller.switchAccount(to: manual.id)
        #expect(await probe.count == 3)
        #expect(try await fixture.store.loadRegistry().activeAccountID == manual.id)
        #expect(await fixture.desktop.calls == ["close", "open"])
        #expect(controller.visibleError == nil)

        await controller.switchAccount(to: fixture.browser.id)
        #expect(await probe.count == 3)  // Browser logins never send API-key validation requests.
        let auth = try Data(contentsOf: fixture.auth)
        let config = try Data(contentsOf: fixture.config)
        await controller.switchAccount(to: manual.id)
        #expect(await probe.count == 4)
        #expect(try Data(contentsOf: fixture.auth) == auth)
        #expect(try Data(contentsOf: fixture.config) == config)
        #expect(
            await probe.authorizationHeaders == Array(repeating: "Bearer fixture-key", count: 4))
        controller.stopBackgroundUsageRefresh()
        await controller.waitForWeeklyUsageRefresh()
    }

    @Test(arguments: [401, 403, 500])
    func invalidAddNeverCreatesProfileOrChangesActiveFiles(status: Int) async throws {
        let fixture = try await ValidationFixture()
        defer { fixture.clean() }
        let probe = ValidationRequests(statuses: [status])
        let controller = fixture.controller(probe)
        await #expect(throws: ModelListError.self) {
            try await controller.addManualConfiguration(
                name: "Gateway", domain: "example.test", key: "fixture-key")
        }
        #expect(await probe.count == 1)
        #expect(try await fixture.store.loadRegistry().accounts.count == 1)
        #expect(try Data(contentsOf: fixture.auth) == fixture.originalAuth)
        #expect(try Data(contentsOf: fixture.config) == fixture.originalConfig)
        #expect(!controller.isMutating)
        let directories = try FileManager.default.contentsOfDirectory(
            atPath: fixture.root.appending(path: "store/accounts").path)
        #expect(directories == [fixture.browser.id.uuidString])
    }

    @Test func malformedInputNeverSendsValidationRequest() async throws {
        let fixture = try await ValidationFixture()
        defer { fixture.clean() }
        let probe = ValidationRequests(statuses: [200])
        let controller = fixture.controller(probe)
        await #expect(throws: ManualConfigurationError.self) {
            try await controller.addManualConfiguration(
                name: "Gateway", domain: "https://user:password@example.test", key: "fixture-key")
        }
        #expect(await probe.count == 0)
        #expect(try await fixture.store.loadRegistry().accounts.count == 1)
    }

    @Test func configurationChangedDuringValidationMustBeValidatedAgain() async throws {
        let fixture = try await ValidationFixture()
        defer { fixture.clean() }
        try await fixture.store.addManualConfiguration(
            name: "Gateway", domain: "example.test", key: "original-key")
        let manual = try #require(try await fixture.store.loadRegistry().accounts.last)
        let store = fixture.store
        let client = ModelListClient { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer original-key")
            try await store.updateManualConfiguration(
                id: manual.id, name: "Gateway", domain: "example.test",
                key: "changed-key", modelID: nil, upstreamAPIFormat: .responses)
            let url = try #require(request.url)
            return (
                Data(#"{"data":[{"id":"test-model"}]}"#.utf8),
                try #require(
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        let controller = fixture.controller(client: client)
        await controller.switchAccount(to: manual.id)
        #expect(controller.visibleError != nil)
        #expect(await fixture.desktop.calls.isEmpty)
        #expect(try Data(contentsOf: fixture.auth) == fixture.originalAuth)
        #expect(try Data(contentsOf: fixture.config) == fixture.originalConfig)
        #expect(try await store.manualConfigurationDetails(id: manual.id).key == "changed-key")
        controller.stopBackgroundUsageRefresh()
        await controller.waitForWeeklyUsageRefresh()
    }

    @Test func timeoutAndCancellationNeverSaveOrSwitch() async throws {
        let fixture = try await ValidationFixture()
        defer { fixture.clean() }
        for cancellation in [false, true] {
            let client = ModelListClient { _ in
                if cancellation { throw CancellationError() }
                throw URLError(.timedOut)
            }
            let controller = fixture.controller(client: client)
            do {
                try await controller.addManualConfiguration(
                    name: "Gateway", domain: "example.test", key: "fixture-key")
                Issue.record("Validation must fail before saving")
            } catch is CancellationError { #expect(cancellation) } catch let error as ModelListError
            { #expect(error == .timedOut && !cancellation) }
            try await fixture.store.addManualConfiguration(
                name: "Existing", domain: "example.test", key: "fixture-key")
            let manual = try #require(try await fixture.store.loadRegistry().accounts.last)
            await controller.switchAccount(to: manual.id)
            #expect(await fixture.desktop.calls.isEmpty)
            #expect(try Data(contentsOf: fixture.auth) == fixture.originalAuth)
            #expect(try Data(contentsOf: fixture.config) == fixture.originalConfig)
            #expect(!controller.isMutating)
            controller.stopBackgroundUsageRefresh()
            await controller.waitForWeeklyUsageRefresh()
        }
    }
}

@MainActor
private struct ValidationFixture {
    let root: URL
    let store: AccountStore
    let desktop = ValidationDesktop()
    let browser: AccountProfile
    let originalAuth: Data
    let originalConfig = Data("model = \"keep-model\"\n[features]\nplugins = false\n".utf8)
    var active: URL { root.appending(path: "active") }
    var auth: URL { active.appending(path: "auth.json") }
    var config: URL { active.appending(path: "config.toml") }

    init() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "api-validation-\(UUID())")
        let active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        originalAuth = try TestAuthFixture.authJSON(
            accountID: "browser", email: "browser@example.test")
        try originalAuth.write(to: active.appending(path: "auth.json"))
        try originalConfig.write(to: active.appending(path: "config.toml"))
        store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
        browser = try #require(try await store.syncActiveCredential().accounts.first)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
    func controller(_ probe: ValidationRequests) -> AccountController {
        controller(client: ModelListClient { request in try await probe.respond(request) })
    }
    func controller(client: ModelListClient) -> AccountController {
        AccountController(
            store: store, codex: ValidationAccountClient(),
            switchService: SwitchService(
                desktop: desktop, store: store, codex: CredentialIdentity()),
            manualConfigurationClient: client)
    }
}

private actor ValidationRequests {
    let statuses: [Int]
    private(set) var authorizationHeaders: [String] = []
    var count: Int { authorizationHeaders.count }
    init(statuses: [Int]) { self.statuses = statuses }
    func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let status = statuses[min(count, statuses.count - 1)]
        authorizationHeaders.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
        let url = try #require(request.url)
        #expect(url.absoluteString == "https://example.test/v1/models")
        return (
            Data(#"{"data":[{"id":"test-model"}]}"#.utf8),
            try #require(
                HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        )
    }
}

private actor ValidationDesktop: DesktopControlling {
    private(set) var calls: [String] = []
    func closeDesktop() async throws { calls.append("close") }
    func reopenDesktop() async throws { calls.append("open") }
}

private struct ValidationAccountClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        try await CredentialIdentity().readIdentity(profileHome: profileHome)
    }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage {
        throw CodexClientError.identityUnavailable
    }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws
        -> ResetCreditOutcome
    { throw CodexClientError.identityUnavailable }
    func login(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.identityUnavailable
    }
}
