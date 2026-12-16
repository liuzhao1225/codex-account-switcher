import Foundation
import Testing
@testable import SwitcherCore

@MainActor
struct AccountControllerTests {
    @Test(arguments: [true, false], [true, false])
    func switchesAtEightPercentInEitherQuota(weeklyIsLow: Bool, activeOnly: Bool) async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        for (accountID, fiveHour) in [("blocked-weekly", 50), ("blocked-five-hour", 8), ("available", 50)] {
            let email = "\(accountID)@example.test"
            let profile = AccountProfile(
                id: UUID(), displayName: email, email: email, accountID: accountID, createdAt: Date()
            )
            let home = try await fixture.store.createProfileDirectory(id: profile.id)
            try TestAuthFixture.authJSON(accountID: accountID, email: email, accessToken: accountID)
                .write(to: home.appendingPathComponent("auth.json"))
            try await fixture.store.addProfile(profile)
            await fixture.client.setAccountQuota(
                accountID, weekly: accountID == "blocked-weekly" ? 8 : 50, fiveHour: fiveHour
            )
        }
        await fixture.client.setAccountQuota("available", weekly: 9, fiveHour: 8)
        await fixture.client.setQuota(weekly: 9, fiveHour: 9)
        await fixture.model.start()
        let source = try #require(fixture.model.activeAccountID)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.activeAccountID == source)

        // An inactive account can regain headroom before its next scheduled poll.
        await fixture.client.setAccountQuota("available", weekly: 9, fiveHour: 9)
        await fixture.client.setQuota(weekly: weeklyIsLow ? 8 : 9, fiveHour: weeklyIsLow ? 9 : 8)
        fixture.model.refreshWeeklyUsage(activeOnly: activeOnly)
        await fixture.model.waitForWeeklyUsageRefresh()
        await fixture.model.waitForWeeklyUsageRefresh()
        let registry = try await fixture.store.loadRegistry()
        let target = try #require(registry.accounts.first { $0.accountID == "available" })
        #expect(registry.activeAccountID == target.id)
        #expect(fixture.model.activeAccountID == target.id)
    }

    @Test func movingAnAccountUpdatesTheListAndPersistsItsOrder() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.model.start()
        let active = try #require(fixture.model.activeAccountID)
        let otherIDs = [UUID(), UUID()]
        for (index, id) in otherIDs.enumerated() {
            let profile = AccountProfile(id: id, displayName: "Account \(index)", email: nil,
                                         accountID: "account-\(index)", createdAt: Date())
            let home = try await fixture.store.createProfileDirectory(id: id)
            try Data("fixture".utf8).write(to: home.appendingPathComponent("auth.json"))
            try await fixture.store.addProfile(profile)
        }

        await fixture.model.moveAccount(id: otherIDs[1], to: active)
        #expect(fixture.model.snapshot(includeStrings: true).accounts.map(\.profile.id) == [otherIDs[1], active, otherIDs[0]])
        await fixture.model.moveAccount(id: otherIDs[1], to: otherIDs[0])
        #expect(fixture.model.accounts.map(\.id) == [active, otherIDs[0], otherIDs[1]])

        await fixture.model.moveAccount(id: otherIDs[1], to: UUID())
        #expect(fixture.model.visibleError != nil)
        await fixture.model.moveAccount(id: active, to: otherIDs[0])
        #expect(fixture.model.visibleError == nil)
        #expect(fixture.model.activeAccountID == active)

        let reopened = AccountStore(baseURL: fixture.root.appendingPathComponent("store"), activeHomeURL: fixture.active)
        let registry = try await reopened.loadRegistry()
        #expect(registry.accounts.map(\.id) == [otherIDs[0], active, otherIDs[1]])
        #expect(registry.activeAccountID == active)
    }

    @Test func accountNotePersistsAndClearsWithoutChangingIdentity() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.model.start()
        let original = try #require(fixture.model.accounts.first)

        try await fixture.model.setAccountNote(id: original.id, note: "  Work \n")
        let renamed = try #require(fixture.model.accounts.first)
        #expect(renamed.note == "Work")
        #expect(renamed.preferredTitle == "Work")
        #expect(renamed.confirmationTitle == "Work")
        #expect(renamed.labeledEmail == original.email)
        #expect(renamed.accountID == original.accountID)
        #expect(fixture.model.activeAccountID == original.id)
        #expect(fixture.model.snapshot(includeStrings: false).accounts.first?.title == "Work")

        let reopened = AccountStore(baseURL: fixture.root.appendingPathComponent("store"), activeHomeURL: fixture.active)
        #expect(try await reopened.profile(id: original.id).note == "Work")
        try await fixture.model.setAccountNote(id: original.id, note: "  ")
        #expect(fixture.model.accounts.first?.note == nil)
        #expect(fixture.model.accounts.first?.preferredTitle == original.email)
        #expect(fixture.model.accounts.first?.labeledEmail == nil)

        let emptyEmailProfile = AccountProfile(
            id: UUID(),
            displayName: "Fallback Name",
            email: "",
            accountID: "empty-email",
            createdAt: Date(),
            note: "Pinned"
        )
        #expect(emptyEmailProfile.preferredTitle == "Pinned")
        #expect(emptyEmailProfile.labeledEmail == nil)
        #expect(emptyEmailProfile.confirmationTitle == "Pinned")
    }

    @Test func startupHandlesEmptyAndImportsLocalLoginOnce() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        await fixture.model.start()
        #expect(fixture.model.accounts.isEmpty)
        #expect(fixture.model.visibleError == nil)

        let credential = Data(#"{"tokens":{"account_id":"different-workspace"}}"#.utf8)
        try credential.write(to: fixture.active.appendingPathComponent("auth.json"))
        let second = AccountController(
            store: fixture.store,
            codex: fixture.client,
            switchService: SwitchService(desktop: NoopDesktop(), store: fixture.store, codex: fixture.client)
        )
        await second.start()
        await second.start()
        let activeID = second.activeAccountID
        #expect(second.accounts.count == 1)
        #expect(second.accounts.first?.accountID == "different-workspace")
        #expect(activeID == second.accounts.first?.id)
        #expect(second.activeIdentityConfirmed)
        #expect(second.visibleError == nil)
        #expect(try Data(contentsOf: fixture.active.appendingPathComponent("auth.json")) == credential)

        // Registering the already-active credential stays local without issuing an identity RPC.
        await second.registerCurrentAccount()
        await second.waitForWeeklyUsageRefresh()
        #expect(second.accounts.count == 1)
        #expect(second.activeAccountID == activeID)
        #expect(await fixture.client.identityReads == 0)
    }

    @Test(arguments: [false, true])
    func registerReportsMissingOrMalformedCredentials(malformed: Bool) async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        await fixture.model.start()
        if malformed {
            try Data("invalid-test-credential".utf8).write(to: fixture.active.appendingPathComponent("auth.json"))
        }
        await fixture.model.registerCurrentAccount()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.accounts.isEmpty)
        #expect(fixture.model.visibleError?.message == (malformed
            ? CodexClientError.identityUnavailable.localizedDescription
            : AccountStoreError.activeCredentialMissing.localizedDescription))
        #expect(await fixture.client.identityReads == 0)
    }

    @Test func refreshKeepsLastGoodUsageWhenTheServerFails() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.model.start()
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        let id = try #require(fixture.model.activeAccountID)
        #expect(fixture.model.usageStates[id]?.displayedUsage?.remainingPercent == 72)
        await fixture.client.failUsage()
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.usageStates[id]?.displayedUsage?.remainingPercent == 72)
        #expect(fixture.model.usageStates[id]?.refreshError != nil)
        #expect(try await fixture.store.loadUsageCache().entries.first?.usage.remainingPercent == 72)
    }

    @Test func italianFollowsSystemLanguageAndPersistsWhenSelected() async throws {
        #expect(L10n.systemLanguage(for: "it-IT") == .italian)
        #expect(L10n.systemLanguage(for: "IT_it") == .italian)
        #expect(L10n.systemLanguage(for: "zh-Hans-CN") == .simplifiedChinese)
        #expect(L10n.systemLanguage(for: "fr-FR") == .english)
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        await fixture.model.start()
        await fixture.model.setLanguage(.italian)
        #expect(fixture.model.text("manage") == "Gestisci account")
        #expect(fixture.model.snapshot(includeStrings: true).strings?["subscription_live_free"] == "Piano gratuito")
        let reopened = AccountStore(baseURL: fixture.root.appendingPathComponent("store"), activeHomeURL: fixture.active)
        #expect(try await reopened.loadSettings().language == .italian)
    }

    @Test func lowUsageRemindsOnlyAcrossTheThresholdInTheSelectedWindow() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.model.start()
        #expect(fixture.model.settings.lowUsageThreshold == nil)
        await fixture.model.setLanguage(.english)

        do {
            try await fixture.model.setLowUsageThreshold(0)
            Issue.record("0% threshold should fail validation.")
        } catch let error as AccountStoreError {
            #expect(error == .invalidUsageThreshold)
        }
        do {
            try await fixture.model.setLowUsageThreshold(100)
            Issue.record("100% threshold should fail validation.")
        } catch let error as AccountStoreError {
            #expect(error == .invalidUsageThreshold)
        }

        try await fixture.model.setLowUsageThreshold(10)
        var messages: [String] = []
        fixture.model.onLowUsage = { _, message in messages.append(message) }

        for percent in [18, 10, 9, 14, 7] {
            await fixture.client.setFiveHourRemaining(percent)
            fixture.model.refreshWeeklyUsage()
            await fixture.model.waitForWeeklyUsageRefresh()
        }
        #expect(fixture.model.activeRemainingPercent == 7)
        #expect(messages.count == 2)
        #expect(messages.first?.contains("10%") == true)
        #expect(messages.last?.contains("7%") == true)

        await fixture.model.setStatusBarUsageWindow(.weekly)
        #expect(fixture.model.activeRemainingPercent == 72)
        await fixture.client.setFiveHourRemaining(25)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        await fixture.client.setFiveHourRemaining(5)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(messages.count == 2)

        let reopened = AccountStore(baseURL: fixture.root.appendingPathComponent("store"), activeHomeURL: fixture.active)
        #expect(try await reopened.loadSettings().lowUsageThreshold == 10)
        try await fixture.model.setLowUsageThreshold(nil)
        #expect(fixture.model.settings.lowUsageThreshold == nil)
    }

    @Test func autoResetConsumesBeforeOrdinaryPollAndStopsWhenDisabled() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.model.stopBackgroundUsageRefresh(); fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.client.setResetExpiry(Date().addingTimeInterval(600.2))
        await fixture.model.startBackgroundUsageRefresh(every: .seconds(3600))
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(!FileManager.default.fileExists(atPath: fixture.store.resetExpiryLogURL.path))
        await fixture.model.setAutoResetEnabled(true)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(try await fixture.store.loadSettings().autoResetEnabled)
        await fixture.client.waitForConsumeCalls(atLeast: 1)
        await fixture.model.waitForWeeklyUsageRefresh()
        let events = try await fixture.store.loadResetExpiryLog()
        #expect(events.contains { $0.checkpointMinutes == 10 && $0.decision == "attempt" })
        #expect(events.contains { $0.event == "reset_result" && $0.outcome == .reset && $0.resetAttempted })
        #expect(events.contains { $0.event == "reset_verified" && $0.usage?.remainingPercent == 100 })
        #expect(await fixture.client.consumeCalls == 1)
        #expect(fixture.model.usageStates.values.first?.displayedUsage?.resetCreditsRemaining == 0)
        // Reopening the store must reflect the verified post-reset usage rather than the pre-reset poll snapshot.
        let reopened = AccountStore(baseURL: fixture.root.appendingPathComponent("store"), activeHomeURL: fixture.active)
        let persisted = try #require(try await reopened.loadUsageCache().entries.first?.usage)
        #expect(persisted.remainingPercent == 100)
        #expect(persisted.resetCreditsRemaining == 0)
        await fixture.model.setAutoResetEnabled(false)
        let count = try await fixture.store.loadResetExpiryLog().count
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(try await fixture.store.loadResetExpiryLog().count == count)
        #expect(try await !fixture.store.loadSettings().autoResetEnabled)
        #expect(fixture.model.visibleError == nil)
    }

    @Test func weeklyOnlyFallbackTracksEffectiveWindowAndMigratingLowUsageAlerts() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.model.start()
        await fixture.model.setLanguage(.english)
        try await fixture.model.setLowUsageThreshold(10)

        var alerts: [String] = []
        fixture.model.onLowUsage = { _, message in alerts.append(message) }

        // Start with dual-window quota (5h=60%, 7d=12%) under the default 5-hour preference.
        await fixture.client.setQuota(weekly: 12, fiveHour: 60)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.activeRemainingPercent == 60)
        #expect(fixture.model.activeUsageWindow == .fiveHour)
        #expect(fixture.model.snapshot(includeStrings: false).activeUsageWindow == .fiveHour)
        #expect(alerts.isEmpty)

        // Transition to weekly-only quota (5h=nil, 7d=8%): effective window falls back to weekly
        // and the real 12% -> 8% weekly threshold crossing must still alert.
        await fixture.client.setQuota(weekly: 8, fiveHour: nil)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.activeRemainingPercent == 8)
        #expect(fixture.model.activeUsageWindow == .weekly)
        #expect(fixture.model.snapshot(includeStrings: false).activeUsageWindow == .weekly)
        #expect(alerts.count == 1)
        #expect(alerts.first?.contains("8%") == true)
        #expect(alerts.first?.contains("7d") == true)

        // Staying below the threshold must not re-alert.
        await fixture.client.setQuota(weekly: 6, fiveHour: nil)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(alerts.count == 1)

        // First appearance of a 5-hour window without prior 5-hour evidence must not spuriously alert.
        await fixture.client.setQuota(weekly: 6, fiveHour: 5)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.activeRemainingPercent == 5)
        #expect(fixture.model.activeUsageWindow == .fiveHour)
        #expect(alerts.count == 1)
    }

    @Test func expectedAccountIDIsForwardedAndMismatchBlocksUsageCachingAndReset() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.client.setResetExpiry(Date().addingTimeInterval(590))
        await fixture.client.setQuota(weekly: 8, fiveHour: nil)
        await fixture.model.start()
        await fixture.model.setAutoResetEnabled(true)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.client.lastExpectedAccountID == "demo-account")

        // Reset fixture state and simulate a quota response whose accountId does not match the profile.
        let fixture2 = try ControllerFixture()
        defer { fixture2.clean() }
        try fixture2.writeActiveCredential()
        await fixture2.client.setResetExpiry(Date().addingTimeInterval(590))
        await fixture2.client.setUsageError(CodexClientError.identityUnavailable)
        await fixture2.model.start()
        await fixture2.model.setAutoResetEnabled(true)
        await fixture2.model.waitForWeeklyUsageRefresh()
        let id = try #require(fixture2.model.activeAccountID)
        #expect(fixture2.model.usageStates[id]?.displayedUsage == nil)
        #expect(try await fixture2.store.loadUsageCache().entries.isEmpty)
        #expect(await fixture2.client.consumeCalls == 0)
    }

    @Test func experimentLogFailureIsVisible() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        await fixture.model.start()
        try FileManager.default.createDirectory(at: fixture.store.resetExpiryLogURL, withIntermediateDirectories: false)
        await fixture.model.setAutoResetEnabled(true)
        #expect(fixture.model.visibleError != nil)
    }

    @Test func resetFailurePreservesOriginalErrorAndNeverRetriesAfterRestart() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.client.setResetExpiry(Date().addingTimeInterval(590))
        await fixture.client.failReset()
        await fixture.model.start()
        await fixture.model.setAutoResetEnabled(true)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.client.consumeCalls == 1)
        #expect(fixture.model.visibleError?.message.contains("fixture reset unavailable") == true)
        let events = try await fixture.store.loadResetExpiryLog()
        #expect(events.last?.event == "reset_result")
        #expect(events.last?.error?.contains("503") == true)
        // Reinitializing from saved history must retain the failed attempt.
        await fixture.model.setAutoResetEnabled(false)
        await fixture.model.setAutoResetEnabled(true)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.client.consumeCalls == 1)
    }

    @Test(arguments: [true, false])
    func allSavedAccountsConsumeWithoutChangingTheActiveLogin(hasActiveLogin: Bool) async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        if hasActiveLogin { try fixture.writeActiveCredential() }
        for index in 1...2 {
            let profile = AccountProfile(id: UUID(), displayName: "Saved \(index)", email: "saved\(index)@example.test",
                accountID: "saved-\(index)", createdAt: Date())
            let home = try await fixture.store.createProfileDirectory(id: profile.id)
            try Data("saved-fixture".utf8).write(to: home.appending(path: "auth.json"))
            try await fixture.store.addProfile(profile)
        }
        await fixture.model.start()
        let originalActiveID = fixture.model.activeAccountID
        await fixture.client.setResetExpiry(Date().addingTimeInterval(590))
        await fixture.model.setAutoResetEnabled(true)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.client.consumeCalls == (hasActiveLogin ? 3 : 2))
        #expect(fixture.model.activeAccountID == originalActiveID)
        #expect(fixture.model.usageStates.values.allSatisfy { $0.displayedUsage?.resetCreditsRemaining == 0 })
        let events = try await fixture.store.loadResetExpiryLog()
        #expect(Set(events.filter { $0.event == "reset_verified" }.compactMap(\.profileID)) == Set(fixture.model.accounts.map(\.id)))
        #expect(fixture.model.visibleError == nil)
    }

    @Test func successfulReplyWithoutConsumptionIsLoggedAsVerificationFailure() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.client.setResetExpiry(Date().addingTimeInterval(590))
        await fixture.client.doNotConfirmConsumption()
        await fixture.model.start()
        await fixture.model.setAutoResetEnabled(true)
        await fixture.model.waitForWeeklyUsageRefresh()
        let events = try await fixture.store.loadResetExpiryLog()
        #expect(events.contains { $0.event == "reset_result" && $0.outcome == .reset })
        #expect(events.last?.event == "reset_verification_failed")
        #expect(events.last?.usage?.resetCreditsRemaining == 1)
        #expect(fixture.model.visibleError?.message.contains("did not confirm") == true)
        #expect(!events.contains { $0.event == "reset_verified" })
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.client.consumeCalls == 1)
    }

    @Test func snapshotContainsPresentationButNoCredentialContents() async throws {
        let fixture = try ControllerFixture()
        defer { fixture.clean() }
        try fixture.writeActiveCredential()
        await fixture.model.start()
        let data = try JSONEncoder().encode(fixture.model.snapshot(includeStrings: true))
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains("fixture-secret-token"))
        #expect(json.contains("demo@example.test"))
    }

    @Test func switchAndRemoveAreBlockedWhileAddingAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-adding-guard-\(UUID())")
        let active = root.appendingPathComponent("active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = AccountStore(baseURL: root.appendingPathComponent("store"), activeHomeURL: active)
        let client = BlockingLoginClient()
        let desktop = CountingDesktop()
        let model = AccountController(
            store: store,
            codex: client,
            switchService: SwitchService(desktop: desktop, store: store, codex: client)
        )

        let firstID = UUID()
        let secondID = UUID()
        for (id, accountID, email) in [(firstID, "acc-1", "one@example.test"), (secondID, "acc-2", "two@example.test")] {
            let profile = AccountProfile(id: id, displayName: email, email: email, accountID: accountID, createdAt: Date())
            let home = try await store.createProfileDirectory(id: id)
            try TestAuthFixture.authJSON(accountID: accountID, email: email, accessToken: accountID)
                .write(to: home.appendingPathComponent("auth.json"))
            try await store.addProfile(profile)
        }
        try TestAuthFixture.authJSON(accountID: "acc-1", email: "one@example.test", accessToken: "acc-1")
            .write(to: active.appendingPathComponent("auth.json"))
        try await store.commitActiveAccountID(firstID)

        await model.start()
        model.addAccount()
        await client.waitForLoginStart()
        #expect(model.isAddingAccount)

        await model.switchAccount(to: secondID)
        await model.removeAccount(id: secondID)
        do {
            try await model.setAccountNote(id: firstID, note: "Blocked")
            Issue.record("Editing a note while adding an account should fail.")
        } catch let error as AccountStoreError {
            #expect(error == .accountOperationInProgress)
        }

        #expect(model.activeAccountID == firstID)
        #expect(model.accounts.count == 2)
        #expect(model.accounts.first(where: { $0.id == firstID })?.note == nil)
        #expect(await desktop.closeCount == 0)

        model.cancelAddingAccount()
        await client.releaseLogin()
        for _ in 0..<100 where model.isAddingAccount {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.isAddingAccount)
    }
}

private actor BlockingLoginClient: AccountClient {
    private var loginStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForLoginStart() async {
        if loginStarted { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseLogin() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        AccountIdentity(accountID: "acc-1", email: "one@example.test")
    }

    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        WeeklyUsage(remainingPercent: 50, resetsAt: Date(timeIntervalSince1970: 2_000_000_000))
    }

    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        .nothingToReset
    }

    func login(profileHome: URL) async throws -> AccountIdentity {
        loginStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
        try Task.checkCancellation()
        throw CancellationError()
    }
}

private actor CountingDesktop: DesktopControlling {
    private(set) var closeCount = 0
    func closeDesktop() async throws { closeCount += 1 }
    func reopenDesktop() async throws {}
}

@MainActor
private struct ControllerFixture {
    let root: URL
    let active: URL
    let store: AccountStore
    let client: FixtureClient
    let model: AccountController
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("switcher-core-test-\(UUID())")
        active = root.appendingPathComponent("active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appendingPathComponent("store"), activeHomeURL: active)
        client = FixtureClient()
        model = AccountController(store: store, codex: client,
            switchService: SwitchService(desktop: NoopDesktop(), store: store, codex: client))
    }
    func writeActiveCredential() throws {
        try TestAuthFixture.authJSON(
            accountID: "demo-account",
            email: "demo@example.test",
            accessToken: "fixture-secret-token"
        ).write(to: active.appendingPathComponent("auth.json"))
    }
    func clean() { try? FileManager.default.removeItem(at: root) }
}

private actor FixtureClient: AccountClient {
    private(set) var identityReads = 0
    private var usageFails = false
    private var usageError: (any Error)?
    private var accountQuotas: [String: (weekly: Int, fiveHour: Int)] = [:]
    private var weeklyRemaining = 72
    private var fiveHourRemaining: Int? = 18
    private var resetExpiry: Date?
    private var consumedHomes: Set<URL> = []
    private var resetFails = false
    private var confirmsConsumption = true
    private(set) var consumeCalls = 0
    private(set) var lastExpectedAccountID: String?
    private var consumeWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
    func failReset() { resetFails = true }
    func doNotConfirmConsumption() { confirmsConsumption = false }
    func waitForConsumeCalls(atLeast count: Int) async {
        if consumeCalls >= count { return }
        await withCheckedContinuation { consumeWaiters.append((count, $0)) }
    }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        consumeCalls += 1
        let matching = consumeWaiters.filter { consumeCalls >= $0.target }
        consumeWaiters.removeAll { consumeCalls >= $0.target }
        for waiter in matching { waiter.continuation.resume() }
        #expect(creditID == "fixture-credit")
        #expect(UUID(uuidString: idempotencyKey) != nil)
        if resetFails { throw CodexClientError.remoteError(code: 503, message: "fixture reset unavailable") }
        if confirmsConsumption { consumedHomes.insert(profileHome) }
        return .reset
    }
    func failUsage() { usageFails = true }
    func setUsageError(_ error: (any Error)?) { usageError = error }
    func setFiveHourRemaining(_ percent: Int) { fiveHourRemaining = percent }
    func setQuota(weekly: Int, fiveHour: Int?) {
        weeklyRemaining = weekly
        fiveHourRemaining = fiveHour
    }
    func setAccountQuota(_ id: String, weekly: Int, fiveHour: Int) {
        accountQuotas[id] = (weekly, fiveHour)
    }
    func setResetExpiry(_ date: Date) { resetExpiry = date }
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        identityReads += 1
        if !accountQuotas.isEmpty, let identity = try CredentialIdentity.read(from: profileHome) {
            return identity
        }
        return AccountIdentity(accountID: "demo-account", email: "demo@example.test")
    }
    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        lastExpectedAccountID = expectedAccountID
        if let usageError { throw usageError }
        if usageFails { throw CodexClientError.connectionClosed }
        if let expectedAccountID, let quota = accountQuotas[expectedAccountID] {
            return WeeklyUsage(
                remainingPercent: quota.weekly,
                resetsAt: Date(timeIntervalSince1970: 2_000_000_000),
                fiveHourRemainingPercent: quota.fiveHour
            )
        }
        let resetConsumed = consumedHomes.contains(profileHome)
        return WeeklyUsage(
            remainingPercent: resetConsumed ? 100 : weeklyRemaining,
            resetsAt: Date(timeIntervalSince1970: 2_000_000_000),
            fiveHourRemainingPercent: fiveHourRemaining,
            resetCreditsRemaining: resetExpiry == nil ? nil : (resetConsumed ? 0 : 1),
            resetCredits: resetConsumed ? [] : resetExpiry.map { [BankedResetCredit(id: "fixture-credit", status: "available", resetType: "codexRateLimits", expiresAt: $0)] }
        )
    }
    func login(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.loginFailed("Fixture login is disabled.")
    }
}
