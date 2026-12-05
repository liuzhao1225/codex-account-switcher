import Foundation
import Testing
@testable import SwitcherCore

struct PostSwitchSettingsTests {
    @Test func settingsDecodeMissingPostSwitchKeys() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"language":"english"}"#.utf8))
        #expect(legacy.reopensDesktopAfterSwitch == AppSettings.defaultReopensDesktopAfterSwitch)
        #expect(legacy.restartsAppServerDaemonAfterSwitch == AppSettings.defaultRestartsAppServerDaemonAfterSwitch)
        #expect(legacy.reopensDesktopAfterSwitch)
        #expect(!legacy.restartsAppServerDaemonAfterSwitch)

        var changed = legacy
        changed.reopensDesktopAfterSwitch = false
        changed.restartsAppServerDaemonAfterSwitch = true
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(changed))
        #expect(decoded == changed)
    }
}

@MainActor
struct PostSwitchControllerTests {
    @Test func restartRunsAfterCommittedSwitch() async throws {
        let fixture = try PostSwitchFixture()
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        let outcome = await fixture.model.performSwitch(to: fixture.secondID)

        #expect(outcome == .committed)
        #expect(await fixture.restarts.count == 1)
        #expect(fixture.model.activeAccountID == fixture.secondID)
        #expect(fixture.model.visibleError == nil)
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func restartReceivesActiveCodexHome() async throws {
        let fixture = try PostSwitchFixture()
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        await fixture.model.switchAccount(to: fixture.secondID)

        #expect(await fixture.restarts.homes == [fixture.active])
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func reopenFailureNoticeSurvivesRestartFailure() async throws {
        let fixture = try PostSwitchFixture(reopenFails: true, restartFails: true)
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        await fixture.model.switchAccount(to: fixture.secondID)

        #expect(await fixture.restarts.count == 1)
        #expect(fixture.model.visibleError?.titleKey == "switched_reopen_title")
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func restartFailureKeepsSwitch() async throws {
        let fixture = try PostSwitchFixture(restartFails: true)
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        await fixture.model.switchAccount(to: fixture.secondID)

        #expect(await fixture.restarts.count == 1)
        #expect(fixture.model.activeAccountID == fixture.secondID)
        #expect(try await fixture.store.loadRegistry().activeAccountID == fixture.secondID)
        #expect(fixture.model.visibleError?.titleKey == "switched_restart_failed_title")
        #expect(fixture.model.visibleError?.underlyingDescription?.isEmpty == false)
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func restartRunsAfterReopenFailure() async throws {
        let fixture = try PostSwitchFixture(reopenFails: true)
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        let outcome = await fixture.model.performSwitch(to: fixture.secondID)

        #expect(outcome == .committed)
        #expect(await fixture.restarts.count == 1)
        #expect(fixture.model.activeAccountID == fixture.secondID)
        #expect(fixture.model.visibleError?.titleKey == "switched_reopen_title")
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func restartNotCalledWhenSwitchFails() async throws {
        let fixture = try PostSwitchFixture(switchFails: true)
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        let outcome = await fixture.model.performSwitch(to: fixture.secondID)

        #expect(outcome == .failed)
        #expect(await fixture.restarts.count == 0)
        #expect(fixture.model.activeAccountID == fixture.firstID)
        #expect(fixture.model.visibleError != nil)
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func restartNotCalledWhenSwitchIsNotAttempted() async throws {
        let fixture = try PostSwitchFixture()
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        let outcome = await fixture.model.performSwitch(to: fixture.firstID)

        #expect(outcome == .notAttempted)
        #expect(await fixture.restarts.count == 0)
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func restartNotCalledWhenSettingOff() async throws {
        let fixture = try PostSwitchFixture()
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: false)

        await fixture.model.switchAccount(to: fixture.secondID)

        #expect(fixture.model.activeAccountID == fixture.secondID)
        #expect(await fixture.restarts.count == 0)
        await fixture.model.waitForWeeklyUsageRefresh()
    }

    @Test func controllerPassesReopenSettingToSwitchService() async throws {
        let fixture = try PostSwitchFixture()
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: false)
        #expect(fixture.model.settings.reopensDesktopAfterSwitch)

        await fixture.model.setReopensDesktopAfterSwitch(false)
        await fixture.model.switchAccount(to: fixture.secondID)

        #expect(await fixture.restarts.reopenFlags == [false])
        #expect(try await fixture.store.loadSettings().reopensDesktopAfterSwitch == false)
        await fixture.model.waitForWeeklyUsageRefresh()
    }
}

actor PostSwitchRecorder {
    private(set) var count = 0
    private(set) var homes: [URL] = []
    private(set) var reopenFlags: [Bool] = []
    func restarted(home: URL) { count += 1; homes.append(home) }
    func switched(reopen: Bool) { reopenFlags.append(reopen) }
}

struct PostSwitchError: LocalizedError, Sendable {
    var errorDescription: String? { "Injected post-switch failure" }
}

struct PostSwitchService: SwitchServicing {
    let store: AccountStore
    let recorder: PostSwitchRecorder
    let switchFails: Bool
    let reopenFails: Bool

    func switchAccount(to id: UUID) async throws {
        try await switchAccount(to: id, reopenDesktop: true)
    }

    func switchAccount(to id: UUID, reopenDesktop: Bool) async throws {
        await recorder.switched(reopen: reopenDesktop)
        if switchFails { throw OperationError.stage(.activateTargetCredential, PostSwitchError()) }
        try await store.activateTargetCredential(id: id)
        try await store.commitActiveAccountID(id)
        if reopenFails { throw OperationError.stage(.reopenDesktop, PostSwitchError()) }
    }
}

struct PostSwitchClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        AccountIdentity(accountID: "acc-1", email: "one@example.test")
    }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage {
        WeeklyUsage(remainingPercent: 50, resetsAt: Date(timeIntervalSince1970: 2_000_000_000))
    }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        .nothingToReset
    }
    func login(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.loginFailed("Fixture login is disabled.")
    }
}

@MainActor
struct PostSwitchFixture {
    let root: URL
    let active: URL
    let store: AccountStore
    let model: AccountController
    let restarts = PostSwitchRecorder()
    let firstID = UUID()
    let secondID = UUID()

    init(
        switchFails: Bool = false, reopenFails: Bool = false, restartFails: Bool = false,
        activityProbe: @escaping @Sendable () async -> Int? = { 0 }
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-post-switch-\(UUID())")
        active = root.appendingPathComponent("active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appendingPathComponent("store"), activeHomeURL: active)
        let recorder = restarts
        model = AccountController(
            store: store,
            codex: PostSwitchClient(),
            switchService: PostSwitchService(
                store: store, recorder: recorder, switchFails: switchFails, reopenFails: reopenFails
            ),
            appServerRestarter: { home in
                await recorder.restarted(home: home)
                if restartFails { throw PostSwitchError() }
            },
            activityProbe: activityProbe
        )
        try TestAuthFixture.authJSON(accountID: "acc-1", email: "one@example.test", accessToken: "acc-1")
            .write(to: active.appendingPathComponent("auth.json"))
    }

    func start(restartEnabled: Bool) async throws {
        for (id, accountID, email) in [(firstID, "acc-1", "one@example.test"), (secondID, "acc-2", "two@example.test")] {
            let profile = AccountProfile(id: id, displayName: email, email: email, accountID: accountID, createdAt: Date())
            let home = try await store.createProfileDirectory(id: id)
            try TestAuthFixture.authJSON(accountID: accountID, email: email, accessToken: accountID)
                .write(to: home.appendingPathComponent("auth.json"))
            try await store.addProfile(profile)
        }
        try await store.commitActiveAccountID(firstID)
        await model.start()
        #expect(model.activeAccountID == firstID)
        if restartEnabled { await model.setRestartsAppServerDaemonAfterSwitch(true) }
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}
