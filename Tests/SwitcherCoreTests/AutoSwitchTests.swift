import Foundation
import Testing
@testable import SwitcherCore

struct AutoSwitchSettingsTests {
    @Test func autoSwitchOffByDefault() throws {
        #expect(AppSettings.default.autoSwitchThreshold == nil)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"language":"english"}"#.utf8))
        #expect(legacy.autoSwitchThreshold == nil)
        #expect(legacy.autoSwitchWeeklyThreshold == nil)
    }

    @Test func weeklyThresholdDecodeRange() throws {
        let settings = try JSONDecoder().decode(
            AppSettings.self, from: Data(#"{"autoSwitchThreshold":5,"autoSwitchWeeklyThreshold":20}"#.utf8)
        )
        #expect(settings.autoSwitchWeeklyThreshold == 20)
        for invalid in [0, 100] {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode(
                    AppSettings.self, from: Data(#"{"autoSwitchWeeklyThreshold":\#(invalid)}"#.utf8)
                )
            }
        }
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

    @Test func weeklySetterValidatesAndKeepsValueWhenMainTurnsOff() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        try await fixture.start(threshold: 5)
        do {
            try await fixture.model.setAutoSwitchWeeklyThreshold(0)
            Issue.record("weekly threshold 0 was accepted")
        } catch let error as OperationError {
            #expect(error.messageKey == "auto_switch_invalid_threshold")
        }
        try await fixture.model.setAutoSwitchWeeklyThreshold(20)
        try await fixture.model.setAutoSwitchThreshold(nil)
        #expect(try await fixture.store.loadSettings().autoSwitchWeeklyThreshold == 20)
        await fixture.finish()
    }

    @Test func weeklyThresholdTriggersWhileFiveHourIsHigh() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(95, weekly: 15) }
        try await fixture.start(threshold: 5, weeklyThreshold: 20)
        await fixture.settle()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func weeklyFallsBackToMainThreshold() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(95, weekly: 10) }
        try await fixture.start(threshold: 10)
        await fixture.settle()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func weeklyThresholdEqualTriggersAndAboveDoesNot() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(95, weekly: 21) }
        try await fixture.start(threshold: 5, weeklyThreshold: 20)
        await fixture.settle()
        #expect(fixture.committed.isEmpty)

        fixture.env.with { $0.usage[fixture.a] = fixture.usage(95, weekly: 20) }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func candidateMustClearWeeklyThreshold() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(3, weekly: 80)
            $0.usage[fixture.b] = fixture.usage(90, weekly: 18)   // weekly under the weekly threshold
            $0.usage[fixture.c] = fixture.usage(15, weekly: 25)   // lower bottleneck, but clears both
        }
        try await fixture.start(threshold: 5, weeklyThreshold: 20)
        await fixture.settle()
        #expect(fixture.committed == [fixture.c])
        await fixture.finish()
    }

    @Test func fiveHourRecoveryDoesNotRearmWhileWeeklyIsLow() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(90)
            $0.usage[fixture.b] = fixture.usage(3, weekly: 10)
            $0.usage[fixture.c] = fixture.usage(90)
        }
        try await fixture.start(threshold: 5, weeklyThreshold: 20)
        await fixture.settle()
        await fixture.model.switchAccount(to: fixture.b)   // manual switch to a low account disarms
        await fixture.settle()

        // 5h recovers but weekly stays low: still low, so no re-arm and no switch.
        fixture.env.with { $0.usage[fixture.b] = fixture.usage(100, weekly: 10) }
        await fixture.refresh()
        fixture.env.with { $0.usage[fixture.b] = fixture.usage(3, weekly: 10) }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])
        #expect(fixture.model.activeAccountID == fixture.b)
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

@MainActor
struct AutoSwitchReviewTests {
    @Test func autoSwitchNeverReopensDesktop() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(5) }
        try await fixture.start(threshold: 20)
        #expect(fixture.model.settings.reopensDesktopAfterSwitch)
        await fixture.settle()
        #expect(fixture.committed == [fixture.b])
        #expect(fixture.env.with { $0.reopenFlags } == [false])

        await fixture.model.switchAccount(to: fixture.c)   // manual keeps the setting
        #expect(fixture.env.with { $0.reopenFlags } == [false, true])
        await fixture.finish()
    }

    @Test func autoSwitchRechecksBusyUnderLock() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        // Probe calls: 1 cycle check, 2 evaluation, 3 under the lock.
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.busyAfterCalls = (2, 1)
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()

        #expect(fixture.env.with { $0.switchAttempts }.isEmpty)
        #expect(fixture.model.activeAccountID == fixture.a)
        await fixture.finish()
    }

    @Test func autoSwitchSkipsWhenActiveChangedBeforeLock() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        let authURL = fixture.active.appendingPathComponent("auth.json")
        let other = try TestAuthFixture.authJSON(accountID: "acc-3", email: "three@example.test", accessToken: "acc-3")
        // A stale writer re-points auth.json at C after evaluation chose B for A.
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.probeHook = (2, { try? other.write(to: authURL) })
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()

        #expect(fixture.env.with { $0.switchAttempts }.isEmpty)
        #expect(fixture.model.activeAccountID == fixture.c)
        await fixture.finish()
    }

    @Test func flipBackWatchExpiresAfterThirtyMinutes() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(5) }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.committed == [fixture.b])
        #expect(fixture.messages.count == 1)

        fixture.env.with {
            $0.now = $0.now.addingTimeInterval(31 * 60)
            $0.usage[fixture.a] = fixture.usage(90)
        }
        try fixture.flipActiveToA()
        await fixture.refresh()

        #expect(fixture.model.activeAccountID == fixture.a)
        #expect(fixture.messages.count == 1)   // no "switched back" notice after the deadline
        await fixture.finish()
    }

    @Test func manualSwitchClearsFlipBackWatch() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(5) }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.committed == [fixture.b])

        await fixture.model.switchAccount(to: fixture.c)
        await fixture.refresh()

        #expect(fixture.model.activeAccountID == fixture.c)
        #expect(fixture.messages.count == 1)   // only the auto-switch notice
        await fixture.finish()
    }

    @Test func thresholdChangeClearsFlipBackWatchAndEpisode() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(5) }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.messages.count == 1)

        try await fixture.model.setAutoSwitchThreshold(25)
        try fixture.flipActiveToA()
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(90) }
        await fixture.refresh()

        #expect(fixture.model.activeAccountID == fixture.a)
        #expect(fixture.messages.count == 1)
        await fixture.finish()
    }

    @Test func stopCancelsPendingEvaluation() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.blockAtCall = 2   // the evaluation's probe
        }
        try await fixture.start(threshold: 20)
        for _ in 0..<500 where !(await fixture.env.gate.isWaiting) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await fixture.env.gate.isWaiting)

        fixture.model.stopBackgroundUsageRefresh()
        await fixture.env.gate.release()
        await fixture.settle()

        #expect(fixture.env.with { $0.switchAttempts }.isEmpty)
        #expect(fixture.model.activeAccountID == fixture.a)
    }

    @Test func readingEqualToThresholdTriggers() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with { $0.usage[fixture.a] = fixture.usage(21) }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        #expect(fixture.committed.isEmpty)

        fixture.env.with { $0.usage[fixture.a] = fixture.usage(20) }
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }

    @Test func noNoticeWhenACandidateReadFailed() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.usage[fixture.c] = fixture.usage(10)
            $0.failing = [fixture.b]
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()
        await fixture.refresh()
        #expect(fixture.committed.isEmpty)
        #expect(fixture.messages.isEmpty)   // B might have been fine: no "none left", no episode flag

        fixture.env.with {
            $0.failing = []
            $0.usage[fixture.b] = fixture.usage(10)
        }
        await fixture.refresh()
        #expect(fixture.messages.count == 1)   // now every account is known: genuinely none left
        await fixture.finish()
    }

    @Test func failedPreparationOfAutoSwitchDoesNotBackOff() async throws {
        let fixture = try AutoSwitchFixture()
        defer { fixture.clean() }
        // A corrupt auth.json makes syncActiveIdentity throw inside performSwitch, after evaluation passed.
        let authURL = fixture.active.appendingPathComponent("auth.json")
        let unknown = Data("not json".utf8)
        fixture.env.with {
            $0.usage[fixture.a] = fixture.usage(5)
            $0.probeHook = (2, { try? unknown.write(to: authURL) })
        }
        try await fixture.start(threshold: 20)
        await fixture.settle()

        #expect(fixture.env.with { $0.switchAttempts }.isEmpty)

        // Not a failed attempt: no 30 min backoff, so the next cycle may switch right away.
        try fixture.flipActiveToA()
        await fixture.refresh()
        #expect(fixture.committed == [fixture.b])
        await fixture.finish()
    }
}

actor ProbeGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    var isWaiting: Bool { continuation != nil }

    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

final class AutoSwitchEnv: @unchecked Sendable {
    struct State {
        var busy: Int? = 0
        var probeCalls = 0
        var busyAfterCalls: (calls: Int, busy: Int?)?
        var probeHook: (calls: Int, run: @Sendable () -> Void)?
        var blockAtCall: Int?
        var desktopRunning = false
        var desktopTrueAfterCalls: Int?
        var desktopCalls = 0
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var usage: [UUID: WeeklyUsage] = [:]
        var failing: Set<UUID> = []
        var switchAttempts: [UUID] = []
        var reopenFlags: [Bool] = []
        var switchFails = false
        var committed: [UUID] = []
        var messages: [String] = []
    }

    let gate = ProbeGate()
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
            state.reopenFlags.append(reopenDesktop)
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
            activityProbe: {
                let (busy, hook, block) = env.with { state -> (Int?, (@Sendable () -> Void)?, Bool) in
                    state.probeCalls += 1
                    let calls = state.probeCalls
                    var busy = state.busy
                    if let flip = state.busyAfterCalls, calls > flip.calls { busy = flip.busy }
                    let hook = state.probeHook.flatMap { $0.calls == calls ? $0.run : nil }
                    return (busy, hook, state.blockAtCall == calls)
                }
                hook?()
                if block { await env.gate.wait() }
                return busy
            },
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

    func start(threshold: Int?, weeklyThreshold: Int? = nil) async throws {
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
        if let weeklyThreshold { try await model.setAutoSwitchWeeklyThreshold(weeklyThreshold) }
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

    /// Writes A's credential over the active auth.json, as a stale running Codex process would.
    func flipActiveToA() throws {
        try TestAuthFixture.authJSON(accountID: "acc-1", email: "one@example.test", accessToken: "acc-1")
            .write(to: active.appendingPathComponent("auth.json"))
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}
