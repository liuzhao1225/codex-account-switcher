import Foundation
import Testing
@testable import SwitcherCore

struct AutoSwitchSettingsTests {
    @Test func autoSwitchOffByDefault() throws {
        #expect(AppSettings.default.autoSwitchThreshold == nil)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"language":"english"}"#.utf8))
        #expect(legacy.autoSwitchThreshold == nil)
    }

    @Test func autoSwitchThresholdDecodeRange() throws {
        for valid in [1, 99] {
            let settings = try JSONDecoder().decode(
                AppSettings.self, from: Data(#"{"autoSwitchThreshold":\#(valid)}"#.utf8)
            )
            #expect(settings.autoSwitchThreshold == valid)
        }
        for invalid in [0, 100, -5] {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"autoSwitchThreshold":\#(invalid)}"#.utf8))
            }
        }
    }
}

@MainActor
struct AutoSwitchControllerTests {
    @Test func setterValidatesAndPersists() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        try await fixture.start(threshold: nil)
        for invalid in [0, 100] {
            do {
                try await fixture.model.setAutoSwitchThreshold(invalid)
                Issue.record("threshold \(invalid) was accepted")
            } catch let error as OperationError {
                #expect(error.messageKey == "auto_switch_invalid_threshold")
            }
        }
        try await fixture.model.setAutoSwitchThreshold(30)
        #expect(try await fixture.store.loadSettings().autoSwitchThreshold == 30)
        try await fixture.model.setAutoSwitchThreshold(nil)
        #expect(fixture.model.settings.autoSwitchThreshold == nil)
        await fixture.finish()
    }

    @Test func autoSwitchStaysOffWithoutThreshold() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(5) }
        try await fixture.start(threshold: nil)
        await fixture.settle()
        #expect(fixture.committed.isEmpty)
        #expect(fixture.messages.isEmpty)
        await fixture.finish()
    }

    @Test func autoSwitchPicksBestLoadedCandidate() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5, weekly: 80)
            $0.usage[fixture.b] = fixture.usage(60, weekly: 90)   // bottleneck 60
            $0.usage[fixture.c] = fixture.usage(80, weekly: 40)   // bottleneck 40
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()

        #expect(fixture.committed == [fixture.b])
        #expect(fixture.model.activeAccountID == fixture.b)
        #expect(fixture.messages.count == 1)
        #expect(fixture.messages[0].contains("two@example.test"))
        #expect(fixture.messages[0].contains("60%"))
        await fixture.finish()
    }

    @Test func autoSwitchSkipsCandidatesBelowThreshold() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.usage[fixture.b] = fixture.usage(90, weekly: 15)   // weekly under threshold
            $0.usage[fixture.c] = fixture.usage(15, weekly: 90)   // 5h under threshold
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()

        #expect(fixture.committed.isEmpty)
        await fixture.finish()
    }

    @Test func autoSwitchSkipsStaleCandidates() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(80)
            $0.usage[fixture.b] = fixture.usage(95)
            $0.usage[fixture.c] = fixture.usage(50)
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.committed.isEmpty)

        // B keeps its cached 95% but its read fails this cycle, so it is stale, not fresh.
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(10)
            $0.failing = [fixture.b]
        }
        await fixture.refresh()

        #expect(fixture.committed == [fixture.c])
        await fixture.finish()
    }

    @Test func autoSwitchDefersWhileBusy() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.busy = 2
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        await fixture.refresh()

        #expect(fixture.committed.isEmpty)
        #expect(fixture.messages.count == 1)   // one notification per episode

        fixture.env.with { $0.busy = 0 }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func autoSwitchDefersWhenProbeUnknown() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.busy = nil
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()

        #expect(fixture.committed.isEmpty)
        #expect(fixture.messages.count == 1)
        await fixture.finish()
    }

    // Host.swift reports Desktop as always running so a hand-edited settings file cannot auto-switch there.
    @Test func autoSwitchInertWhenDesktopAlwaysRunning() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.desktopRunning = true
        }
        try await fixture.start(threshold: 20)
        for _ in 0..<3 { await fixture.refresh() }

        #expect(fixture.env.with { $0.switchAttempts }.isEmpty)
        #expect(fixture.committed.isEmpty)
        #expect(fixture.model.pendingAppServerRestart == false)
        await fixture.finish()
    }

    @Test func autoSwitchDefersWhileDesktopRunning() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.desktopRunning = true
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        await fixture.refresh()

        #expect(fixture.committed.isEmpty)
        #expect(fixture.env.with { $0.switchAttempts }.isEmpty)
        #expect(fixture.messages.count == 1)

        fixture.env.with { $0.desktopRunning = false }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func autoSwitchRechecksAfterLock() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        // Closed at evaluation time (call 1), open by the time the lock is held (call 2).
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.desktopTrueAfterCalls = 1
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()

        #expect(fixture.env.with { $0.desktopCalls } >= 2)
        #expect(fixture.env.with { $0.switchAttempts }.isEmpty)
        #expect(fixture.committed.isEmpty)
        #expect(fixture.model.activeAccountID == fixture.a)
        #expect(!fixture.model.isMutating)
        await fixture.finish()
    }

    @Test func autoSwitchDoesNotPingPong() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.usage[fixture.b] = fixture.usage(90)
            $0.usage[fixture.c] = fixture.usage(10)
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.committed == [fixture.b])

        // B drops while A has recovered: A is a valid candidate but the cooldown still holds.
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(90)
            $0.usage[fixture.b] = fixture.usage(5)
        }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])

        fixture.env.with { $0.now = $0.now.addingTimeInterval(16 * 60) }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b, fixture.a])
        await fixture.finish()
    }

    @Test func manualSwitchDisarmsAutoSwitch() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(90)
            $0.usage[fixture.b] = fixture.usage(5)
            $0.usage[fixture.c] = fixture.usage(90)
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.committed.isEmpty)

        await fixture.model.switchAccount(to: fixture.b)
        await fixture.settle()
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])   // the manual switch to a low account stands
        #expect(fixture.model.activeAccountID == fixture.b)

        // Recovering re-arms; dropping again then fires.
        fixture.env.with { $0.usage[fixture.b] = fixture.usage(90) }
        await fixture.refresh()
        fixture.env.with { $0.usage[fixture.b] = fixture.usage(5) }
        await fixture.refresh()
        #expect(fixture.committed.count == 2)
        #expect(fixture.model.activeAccountID != fixture.b)
        await fixture.finish()
    }

    @Test func autoSwitchDetectsFlipBack() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.usage[fixture.b] = fixture.usage(90)
            $0.usage[fixture.c] = fixture.usage(10)
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.committed == [fixture.b])
        #expect(fixture.messages.count == 1)

        // A running Codex process rewrites its older credential over the one just activated.
        try TestAuthFixture.authJSON(accountID: "acc-1", email: "one@example.test", accessToken: "acc-1")
            .write(to: fixture.active.appendingPathComponent("auth.json"))
        await fixture.refresh()

        #expect(fixture.model.activeAccountID == fixture.a)
        #expect(fixture.messages.count == 2)
        #expect(fixture.messages[1].contains("two@example.test"))

        // Disarmed: the low account it flipped back to is not switched away from again.
        fixture.env.with { $0.now = $0.now.addingTimeInterval(60 * 60) }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func autoSwitchFailureBacksOff() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.switchFails = true
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.env.with { $0.switchAttempts }.count == 1)

        await fixture.refresh()
        #expect(fixture.env.with { $0.switchAttempts }.count == 1)   // inside the 30 min backoff

        fixture.env.with {
            $0.now = $0.now.addingTimeInterval(31 * 60)
            $0.switchFails = false
        }
        await fixture.refresh()
        #expect(fixture.env.with { $0.switchAttempts }.count == 2)
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func noCandidateNotifiesOncePerEpisode() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.usage[fixture.b] = fixture.usage(10)
            $0.usage[fixture.c] = fixture.usage(15)
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        await fixture.refresh()
        #expect(fixture.committed.isEmpty)
        #expect(fixture.messages.count == 1)

        fixture.env.with { $0.usage[fixture.a] = fixture.usage(90) }
        await fixture.refresh()
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(5) }
        await fixture.refresh()
        #expect(fixture.messages.count == 2)
        await fixture.finish()
    }
}

final class AutoSwitchEnv: @unchecked Sendable {
    struct State {
        var busy: Int? = 0
        var desktopRunning = false
        var desktopTrueAfterCalls: Int?
        var desktopCalls = 0
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var usage: [UUID: WeeklyUsage] = [:]
        var failing: Set<UUID> = []
        var switchAttempts: [UUID] = []
        var switchFails = false
        var committed: [UUID] = []
        var messages: [String] = []
    }

    private let lock = NSLock()
    private var state = State()

    @discardableResult
    func with<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }
}

private struct AutoSwitchClient: AccountClient {
    let env: AutoSwitchEnv

    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        AccountIdentity(accountID: "acc-1", email: "one@example.test")
    }
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage {
        guard let id = UUID(uuidString: profileHome.lastPathComponent) else { throw PostSwitchError() }
        let result = env.with { state in state.failing.contains(id) ? nil : state.usage[id] }
        guard let result else { throw PostSwitchError() }
        return result
    }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        .nothingToReset
    }
    func login(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.loginFailed("Fixture login is disabled.")
    }
}

private struct AutoSwitchService: SwitchServicing {
    let store: AccountStore
    let env: AutoSwitchEnv

    func switchAccount(to id: UUID) async throws {
        try await switchAccount(to: id, reopenDesktop: true)
    }

    func switchAccount(to id: UUID, reopenDesktop: Bool) async throws {
        let fails = env.with { state -> Bool in
            state.switchAttempts.append(id)
            return state.switchFails
        }
        if fails { throw OperationError.stage(.activateTargetCredential, PostSwitchError()) }
        try await store.activateTargetCredential(id: id)
        try await store.commitActiveAccountID(id)
        env.with { $0.committed.append(id) }
    }
}

@MainActor
private struct AutoSwitchFixture {
    let root: URL
    let active: URL
    let store: AccountStore
    let model: AccountController
    let env = AutoSwitchEnv()
    let a = UUID()
    let b = UUID()
    let c = UUID()

    var committed: [UUID] { env.with { $0.committed } }
    var messages: [String] { env.with { $0.messages } }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-auto-switch-\(UUID())")
        active = root.appendingPathComponent("active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appendingPathComponent("store"), activeHomeURL: active)
        let env = env
        model = AccountController(
            store: store,
            codex: AutoSwitchClient(env: env),
            switchService: AutoSwitchService(store: store, env: env),
            activityProbe: { env.with { $0.busy } },
            desktopRunningProbe: {
                env.with { state in
                    state.desktopCalls += 1
                    if let after = state.desktopTrueAfterCalls { return state.desktopCalls > after }
                    return state.desktopRunning
                }
            },
            now: { env.with { $0.now } }
        )
        try TestAuthFixture.authJSON(accountID: "acc-1", email: "one@example.test", accessToken: "acc-1")
            .write(to: active.appendingPathComponent("auth.json"))
        let (a, b, c) = (self.a, self.b, self.c)
        env.with {
            $0.usage = [a: Self.usageValue(80), b: Self.usageValue(90), c: Self.usageValue(50)]
        }
    }

    /// Five-hour window is what the status bar reads by default; weekly defaults to the same value.
    func usage(_ fiveHour: Int, weekly: Int? = nil) -> WeeklyUsage { Self.usageValue(fiveHour, weekly: weekly) }

    private static func usageValue(_ fiveHour: Int, weekly: Int? = nil) -> WeeklyUsage {
        WeeklyUsage(
            remainingPercent: weekly ?? fiveHour,
            resetsAt: Date(timeIntervalSince1970: 2_000_000_000),
            fiveHourRemainingPercent: fiveHour,
            fiveHourResetsAt: Date(timeIntervalSince1970: 2_000_000_000)
        )
    }

    func start(threshold: Int?) async throws {
        let accounts = [(a, "acc-1", "one@example.test"), (b, "acc-2", "two@example.test"), (c, "acc-3", "three@example.test")]
        for (id, accountID, email) in accounts {
            let profile = AccountProfile(id: id, displayName: email, email: email, accountID: accountID, createdAt: Date())
            let home = try await store.createProfileDirectory(id: id)
            try TestAuthFixture.authJSON(accountID: accountID, email: email, accessToken: accountID)
                .write(to: home.appendingPathComponent("auth.json"))
            try await store.addProfile(profile)
        }
        try await store.commitActiveAccountID(a)
        await model.start()
        #expect(model.activeAccountID == a)
        model.onLowUsage = { [env] _, message in env.with { $0.messages.append(message) } }
        if let threshold { try await model.setAutoSwitchThreshold(threshold) }
        await model.startBackgroundUsageRefresh(every: .seconds(3600))
    }

    /// Waits out a refresh, an auto-switch it triggers, and the refresh that switch triggers in turn.
    func settle() async {
        for _ in 0..<3 { await model.waitForWeeklyUsageRefresh() }
    }

    func refresh() async {
        await settle()
        model.refreshWeeklyUsage()
        await settle()
    }

    func finish() async {
        model.stopBackgroundUsageRefresh()
        await settle()
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}
