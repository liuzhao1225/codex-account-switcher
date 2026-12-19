import Foundation
import Testing
@testable import SwitcherCore

/// Codex Desktop can switch workspace inside one sign-in by relabelling `tokens.account_id`.
/// Such a login is a valid account of its own, but it shares its sign-in with the original
/// workspace: it must never replace a separate sign-in, and once its access token falls back
/// to another workspace its usage would be wrong.
struct WorkspaceSwitchedLoginTests {
    @Test func separatesSwitchedLoginsFromRevertedOnes() throws {
        func parse(selected: String, home: String?, access: String?) throws -> ParsedCredential {
            try ParsedCredential.decode(WorkspaceFixture.login(selected: selected, home: home, access: access))
        }
        let own = try parse(selected: "personal", home: "personal", access: "personal")
        #expect(!own.isWorkspaceSwitchedCopy && !own.hasRevertedWorkspace)
        // Desktop has just switched: new label and a matching access token, original sign-in.
        let switched = try parse(selected: "team", home: "personal", access: "team")
        #expect(switched.isWorkspaceSwitchedCopy && !switched.hasRevertedWorkspace)
        // A refresh without workspace routing returned the original workspace.
        let reverted = try parse(selected: "team", home: "personal", access: "personal")
        #expect(reverted.isWorkspaceSwitchedCopy && reverted.hasRevertedWorkspace)
        let wrongAccess = try parse(selected: "personal", home: "personal", access: "team")
        #expect(!wrongAccess.isWorkspaceSwitchedCopy && wrongAccess.hasRevertedWorkspace)
        // Opaque access tokens and ID tokens without a workspace claim are not judged by claims they lack.
        let opaque = try parse(selected: "team", home: "personal", access: nil)
        #expect(opaque.isWorkspaceSwitchedCopy && !opaque.hasRevertedWorkspace)
        let noHomeClaim = try parse(selected: "personal", home: nil, access: nil)
        #expect(!noHomeClaim.isWorkspaceSwitchedCopy && !noHomeClaim.hasRevertedWorkspace)
        // Without an ID token only the access token can disagree with the label.
        let noIDToken = try ParsedCredential.decode(TestAuthFixture.authJSON(
            accountID: "personal", accessToken: WorkspaceFixture.accessToken("personal")))
        #expect(!noIDToken.isWorkspaceSwitchedCopy && !noIDToken.hasRevertedWorkspace)
        let noIDTokenWrongAccess = try ParsedCredential.decode(TestAuthFixture.authJSON(
            accountID: "personal", accessToken: WorkspaceFixture.accessToken("team")))
        #expect(!noIDTokenWrongAccess.isWorkspaceSwitchedCopy && noIDTokenWrongAccess.hasRevertedWorkspace)
        // Without a label there is nothing to compare either token against.
        let unlabelled = try ParsedCredential.decode(TestAuthFixture.authJSON(
            claimAccountID: "personal", email: WorkspaceFixture.email,
            accessToken: WorkspaceFixture.accessToken("team")))
        #expect(!unlabelled.isWorkspaceSwitchedCopy && !unlabelled.hasRevertedWorkspace)
    }

    @Test func syncNeverOverwritesASeparateSignInWithAWorkspaceSwitchedCopy() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "team", home: "team", access: "team")
        try await fixture.store.seedActiveProfile(team)
        let saved = try await fixture.savedLogin(team)

        // Desktop moves the personal sign-in onto the team workspace.
        try fixture.writeActive(selected: "team", home: "personal", access: "team")
        let registry = try await fixture.store.syncActiveCredential { _ in
            Issue.record("No saved login may be replaced.")
        }

        #expect(try await fixture.savedLogin(team) == saved)
        #expect(registry.activeAccountID == nil)
        #expect(registry.accounts.map(\.id) == [team.id])
        #expect(await fixture.store.activeLoginConflictsWithSavedSignIn())
    }

    @Test func syncSavesANewWorkspaceSwitchedLoginAsItsOwnAccount() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        let saved = try await fixture.savedLogin(personal)

        try fixture.writeActive(selected: "team", home: "personal", access: "team")
        #expect(await !fixture.store.activeLoginConflictsWithSavedSignIn())
        let registry = try await fixture.store.syncActiveCredential { _ in }
        let team = try #require(registry.accounts.first(where: { $0.accountID == "team" }))
        #expect(registry.accounts.count == 2)
        #expect(registry.activeAccountID == team.id)
        #expect(try await fixture.savedLogin(personal) == saved)
        #expect(try await fixture.savedLogin(team) == Data(contentsOf: fixture.auth))
        #expect(await fixture.store.revertedWorkspaceProfileIDs(for: registry.accounts).isEmpty)
        #expect(await !fixture.store.activeLoginConflictsWithSavedSignIn())
    }

    @Test func choosingTheWorkspaceAgainRepairsARevertedAccount() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "team", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(team)
        #expect(await fixture.store.revertedWorkspaceProfileIDs(for: [team]) == [team.id])

        // Choosing the workspace again in Codex mints a token for it inside the same sign-in.
        try fixture.writeActive(selected: "team", home: "personal", access: "team", token: "rechosen")
        let registry = try await fixture.store.syncActiveCredential { _ in }
        #expect(registry.activeAccountID == team.id)
        #expect(try await fixture.savedLogin(team) == Data(contentsOf: fixture.auth))
        #expect(await fixture.store.revertedWorkspaceProfileIDs(for: [team]).isEmpty)
    }

    @Test func savingBeforeASwitchRefusesToOverwriteASeparateSignIn() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "team", home: "team", access: "team")
        try await fixture.store.seedActiveProfile(team)
        let saved = try await fixture.savedLogin(team)

        try fixture.writeActive(selected: "team", home: "personal", access: "team")
        await #expect(throws: AccountStoreError.workspaceSwitchedLogin) {
            try await fixture.store.saveCurrentCredential()
        }
        #expect(try await fixture.savedLogin(team) == saved)
    }

    @Test func switchingIntoARevertedAccountStopsBeforeClosingDesktop() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        try await fixture.addSaved(team, selected: "team", home: "personal", access: "personal")
        let active = try Data(contentsOf: fixture.auth)
        let desktop = CountingDesktop()
        let service = SwitchService(desktop: desktop, store: fixture.store, codex: CredentialIdentity())

        do {
            try await service.switchAccount(to: team.id)
            Issue.record("Switching into a reverted account must fail.")
        } catch let error as OperationError {
            #expect(error.stage == .activateTargetCredential)
            #expect(error.message == AccountStoreError.workspaceRevertedProfile.localizedDescription)
        }
        #expect(await desktop.closes == 0)
        #expect(try Data(contentsOf: fixture.auth) == active)
        #expect(try await fixture.store.loadRegistry().activeAccountID == personal.id)
    }

    @Test func switchingIntoAWorkingWorkspaceSwitchedAccountSucceeds() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        try await fixture.addSaved(team, selected: "team", home: "personal", access: "team")
        let desktop = CountingDesktop()
        let service = SwitchService(desktop: desktop, store: fixture.store, codex: CredentialIdentity())

        try await service.switchAccount(to: team.id)

        #expect(await desktop.closes == 1)
        #expect(try await Data(contentsOf: fixture.auth) == fixture.savedLogin(team))
        #expect(try await fixture.store.loadRegistry().activeAccountID == team.id)
    }

    @Test func switchingAwayFromAnUnsavedSwitchedLoginExplainsWhy() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let team = fixture.profile("team")
        let other = AccountProfile(id: UUID(), displayName: "Other", email: "other@example.test",
                                   accountID: "other", createdAt: Date())
        try fixture.writeActive(selected: "team", home: "team", access: "team")
        try await fixture.store.seedActiveProfile(team)
        let otherHome = try await fixture.store.createProfileDirectory(id: other.id)
        try WorkspaceFixture.login(selected: "other", home: "other", access: "other", email: "other@example.test")
            .write(to: otherHome.appending(path: "auth.json"))
        try await fixture.store.addProfile(other)
        // A switched copy of another sign-in claims the label of the separate team sign-in.
        try fixture.writeActive(selected: "team", home: "personal", access: "team")
        _ = try await fixture.store.syncActiveCredential { _ in }
        let desktop = CountingDesktop()
        let service = SwitchService(desktop: desktop, store: fixture.store, codex: CredentialIdentity())

        do {
            try await service.switchAccount(to: other.id)
            Issue.record("Switching away from an unsaved switched login must fail.")
        } catch let error as OperationError {
            #expect(error.stage == .saveCurrentCredential)
            #expect(error.message == AccountStoreError.workspaceSwitchedLogin.localizedDescription)
        }
        #expect(await desktop.closes == 0)
    }

    /// Desktop moves to another workspace while it closes, so the live login no longer matches
    /// the active profile. Only a real collision with a separate sign-in may be reported as one.
    @Test(arguments: [false, true])
    func aWorkspaceSwitchDuringASwitchBlamesOnlyARealCollision(teamIsSeparateSignIn: Bool) async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        let team = fixture.profile("team")
        let edu = fixture.profile("edu")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        try await fixture.addSaved(team, selected: "team", home: teamIsSeparateSignIn ? "team" : "personal", access: "team")
        try await fixture.addSaved(edu, selected: "edu", home: "edu", access: "edu")
        let desktop = RewritingDesktop(
            auth: fixture.auth,
            login: try WorkspaceFixture.login(selected: "team", home: "personal", access: "team")
        )
        let service = SwitchService(desktop: desktop, store: fixture.store, codex: CredentialIdentity())

        do {
            try await service.switchAccount(to: edu.id)
            Issue.record("A login that changed during the switch must stop it.")
        } catch let error as OperationError {
            #expect(error.stage == .saveCurrentCredential)
            let expected: AccountStoreError = teamIsSeparateSignIn ? .workspaceSwitchedLogin : .activeCredentialMismatch
            #expect(error.message == expected.localizedDescription)
        }
        #expect(await desktop.closes == 1)
        #expect(try await fixture.store.loadRegistry().activeAccountID == personal.id)
    }

    @Test @MainActor func onlyRevertedAccountsAreFlaggedAndSkipped() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        let team = fixture.profile("team")
        let edu = fixture.profile("edu")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        try await fixture.addSaved(team, selected: "team", home: "personal", access: "personal")
        try await fixture.addSaved(edu, selected: "edu", home: "personal", access: "edu")
        let wrongUsage = WeeklyUsage(remainingPercent: 26, resetsAt: Date(timeIntervalSince1970: 2_000_000_000))
        try await fixture.store.cacheWeeklyUsage(wrongUsage, profileID: team.id)
        let client = UsageRecorder()
        let subscriptions = SubscriptionRecorder()
        let model = AccountController(store: fixture.store, codex: client,
                                      switchService: SwitchService(desktop: CountingDesktop(), store: fixture.store,
                                                                   codex: CredentialIdentity()),
                                      subscriptionClient: subscriptions)

        await model.start()
        model.refreshWeeklyUsage()
        await model.waitForWeeklyUsageRefresh()

        let personalHome = await fixture.store.profileHome(id: personal.id)
        let eduHome = await fixture.store.profileHome(id: edu.id)
        #expect(Set(await client.polledHomes) == [personalHome, eduHome])
        #expect(Set(await subscriptions.accountIDs) == ["personal", "edu"])
        #expect(model.revertedWorkspaceAccountIDs == [team.id])
        #expect(model.usageStates[team.id] == .unavailable(AccountStoreError.workspaceRevertedProfile.localizedDescription))
        #expect(model.usageStates[edu.id]?.displayedUsage?.remainingPercent == 59)
        #expect(try await Set(fixture.store.loadUsageCache().entries.map(\.profileID)) == [personal.id, edu.id])
        let rows = model.snapshot(includeStrings: false).accounts
        #expect(rows.first(where: { $0.profile.id == team.id })?.workspaceReverted == true)
        #expect(rows.first(where: { $0.profile.id == edu.id })?.workspaceReverted == false)
    }

    /// A reset credit tracked while the account was healthy must not keep waking the poller
    /// once the account reverts and is no longer polled.
    @Test @MainActor func aRevertedAccountsResetCheckpointDoesNotLoopRefreshes() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        try await fixture.addSaved(team, selected: "team", home: "personal", access: "team")
        let teamHome = await fixture.store.profileHome(id: team.id)
        // The 10-minute checkpoint of the team's banked reset falls due a few seconds after the
        // healthy poll reads it. Anchoring it to that read, not to the test's start, keeps a slow
        // machine from reaching the checkpoint during the healthy poll, which rightly consumes it.
        let client = UsageRecorder(creditHome: teamHome, checkpointLead: 3)
        let model = AccountController(store: fixture.store, codex: client,
                                      switchService: SwitchService(desktop: CountingDesktop(), store: fixture.store,
                                                                   codex: CredentialIdentity()))
        defer { model.stopBackgroundUsageRefresh() }

        await model.start()
        await model.setAutoResetEnabled(true)
        await model.waitForWeeklyUsageRefresh()
        #expect(await client.polledHomes.contains(teamHome))
        let checkpointAt = try #require(await client.creditExpiry).addingTimeInterval(-600)

        // A Codex CLI without workspace routing renews the team login back to the personal workspace.
        try WorkspaceFixture.login(selected: "team", home: "personal", access: "personal")
            .write(to: teamHome.appending(path: "auth.json"))
        await model.startBackgroundUsageRefresh(every: .seconds(3600))
        await model.waitForWeeklyUsageRefresh()
        #expect(model.revertedWorkspaceAccountIDs == [team.id])
        let pollsBefore = await client.polledHomes.count

        try await Task.sleep(for: .seconds(max(0.5, checkpointAt.timeIntervalSinceNow + 1.0)))
        await model.waitForWeeklyUsageRefresh()

        #expect(await client.polledHomes.count - pollsBefore <= 1)
        #expect(await client.consumeCalls == 0)
    }
}

private struct WorkspaceFixture {
    static let email = "same@example.test"
    let root: URL
    let active: URL
    let store: AccountStore
    var auth: URL { active.appending(path: "auth.json") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "workspace-switch-\(UUID())")
        active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
    }

    /// A readable access token issued for `workspace`.
    static func accessToken(_ workspace: String, token: String = "token") throws -> String {
        try TestAuthFixture.jwtToken(claims: ["https://api.openai.com/auth": ["chatgpt_account_id": workspace], "jti": token])
    }

    /// A ChatGPT login labelled `selected`, signed in to `home`, with an access token for `access`.
    static func login(
        selected: String,
        home: String?,
        access: String?,
        email: String = email,
        token: String = "token"
    ) throws -> Data {
        let accessJWT = try access.map { try Self.accessToken($0, token: token) } ?? token
        return try TestAuthFixture.authJSON(accountID: selected, claimAccountID: home, email: email,
                                            accessToken: accessJWT)
    }

    func profile(_ accountID: String) -> AccountProfile {
        AccountProfile(id: UUID(), displayName: accountID, email: Self.email, accountID: accountID, createdAt: Date())
    }

    func writeActive(selected: String, home: String?, access: String?, token: String = "token") throws {
        try Self.login(selected: selected, home: home, access: access, token: token).write(to: auth)
    }

    func addSaved(_ profile: AccountProfile, selected: String, home: String?, access: String?) async throws {
        let directory = try await store.createProfileDirectory(id: profile.id)
        try Self.login(selected: selected, home: home, access: access).write(to: directory.appending(path: "auth.json"))
        try await store.addProfile(profile)
    }

    func savedLogin(_ profile: AccountProfile) async throws -> Data {
        try Data(contentsOf: await store.profileHome(id: profile.id).appending(path: "auth.json"))
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

private actor CountingDesktop: DesktopControlling {
    private(set) var closes = 0
    func closeDesktop() async throws { closes += 1 }
    func reopenDesktop() async throws {}
}

/// Writes a new live login while Desktop closes, as Codex Desktop does when its workspace changes.
private actor RewritingDesktop: DesktopControlling {
    let auth: URL
    let login: Data
    private(set) var closes = 0
    init(auth: URL, login: Data) {
        self.auth = auth
        self.login = login
    }
    func closeDesktop() async throws {
        closes += 1
        try login.write(to: auth)
    }
    func reopenDesktop() async throws {}
}

private actor UsageRecorder: AccountClient {
    private(set) var polledHomes: [URL] = []
    private(set) var consumeCalls = 0
    /// Set by the first read of `creditHome`: its 10-minute checkpoint falls `checkpointLead` seconds later.
    private(set) var creditExpiry: Date?
    let creditHome: URL?
    let checkpointLead: TimeInterval?
    init(creditHome: URL? = nil, checkpointLead: TimeInterval? = nil) {
        self.creditHome = creditHome
        self.checkpointLead = checkpointLead
    }
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        guard let identity = try CredentialIdentity.read(from: profileHome) else { throw CodexClientError.identityUnavailable }
        return identity
    }
    func login(profileHome: URL) async throws -> AccountIdentity { try await readIdentity(profileHome: profileHome) }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        consumeCalls += 1
        return .noCredit
    }
    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        polledHomes.append(profileHome)
        if profileHome == creditHome, creditExpiry == nil, let checkpointLead {
            creditExpiry = Date().addingTimeInterval(600 + checkpointLead)
        }
        let credits = profileHome == creditHome ? creditExpiry.map {
            [BankedResetCredit(id: "team-credit", status: "available", resetType: "codexRateLimits", expiresAt: $0)]
        } : nil
        return WeeklyUsage(remainingPercent: 59, resetsAt: Date(timeIntervalSince1970: 2_000_000_000),
                           resetCreditsRemaining: credits.map { _ in 1 }, resetCredits: credits)
    }
}

private actor SubscriptionRecorder: SubscriptionClient {
    private(set) var accountIDs: [String] = []
    func readSubscription(credential: Data, expectedAccountID: String?,
                          expectedEmail: String?) async throws -> LiveSubscription {
        accountIDs.append(expectedAccountID ?? "")
        return LiveSubscription(activeUntil: nil, planType: "plus", isActive: true,
                                willRenew: nil, isDelinquent: nil, fetchedAt: Date())
    }
}
