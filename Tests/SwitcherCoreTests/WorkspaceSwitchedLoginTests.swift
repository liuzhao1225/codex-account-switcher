import Foundation
import Testing
@testable import SwitcherCore

/// Codex Desktop can switch workspace inside one sign-in by relabelling `tokens.account_id`.
/// Such a login shares its refresh token with the original sign-in, and token refresh returns
/// the original workspace, so it must never be saved as, or over, a separate account.
struct WorkspaceSwitchedLoginTests {
    @Test func detectsLoginsLabelledWithAnotherWorkspace() throws {
        func switched(selected: String, home: String?, access: String?) throws -> Bool {
            try ParsedCredential.decode(WorkspaceFixture.login(selected: selected, home: home, access: access))
                .isWorkspaceSwitchedCopy
        }
        #expect(try !switched(selected: "personal", home: "personal", access: "personal"))
        // Desktop has just switched: new label and a matching access token, original sign-in.
        #expect(try switched(selected: "team", home: "personal", access: "team"))
        // A refresh already returned the original workspace while the label stayed.
        #expect(try switched(selected: "team", home: "personal", access: "personal"))
        #expect(try switched(selected: "personal", home: "personal", access: "team"))
        // Opaque access tokens and logins without an ID token are not judged by claims they lack.
        #expect(try !switched(selected: "personal", home: "personal", access: nil))
        #expect(try !switched(selected: "personal", home: nil, access: nil))
        let unlabelled = try ParsedCredential.decode(TestAuthFixture.authJSON(
            claimAccountID: "personal", email: WorkspaceFixture.email, accessToken: "opaque"))
        #expect(!unlabelled.isWorkspaceSwitchedCopy)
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
    }

    @Test func syncDoesNotImportAWorkspaceSwitchedCopyAndRecoversWhenSwitchedBack() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        let saved = try await fixture.savedLogin(personal)

        try fixture.writeActive(selected: "team", home: "personal", access: "team")
        let detached = try await fixture.store.syncActiveCredential { _ in }
        #expect(detached.accounts.map(\.id) == [personal.id])
        #expect(detached.activeAccountID == nil)
        #expect(try await fixture.savedLogin(personal) == saved)
        #expect(await fixture.store.activeLoginIsWorkspaceSwitched())

        try fixture.writeActive(selected: "personal", home: "personal", access: "personal", token: "newer")
        let restored = try await fixture.store.syncActiveCredential { _ in }
        #expect(restored.activeAccountID == personal.id)
        #expect(try await fixture.savedLogin(personal) == Data(contentsOf: fixture.auth))
    }

    @Test func syncStillRefreshesAnAccountThatAlreadyHoldsTheSameSwitchedLogin() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "team", home: "personal", access: "team")
        try await fixture.store.seedActiveProfile(team)

        // Replacing a copy of the same switched login keeps its newest refresh token.
        try fixture.writeActive(selected: "team", home: "personal", access: "personal", token: "rotated")
        let registry = try await fixture.store.syncActiveCredential { _ in }
        #expect(registry.activeAccountID == team.id)
        #expect(try await fixture.savedLogin(team) == Data(contentsOf: fixture.auth))
        #expect(await fixture.store.workspaceSwitchedProfileIDs(for: [team]) == [team.id])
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

    @Test func switchingIntoAWorkspaceSwitchedAccountStopsBeforeClosingDesktop() async throws {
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
            Issue.record("Switching into a workspace-switched account must fail.")
        } catch let error as OperationError {
            #expect(error.stage == .activateTargetCredential)
            #expect(error.message == AccountStoreError.workspaceSwitchedProfile.localizedDescription)
        }
        #expect(await desktop.closes == 0)
        #expect(try Data(contentsOf: fixture.auth) == active)
        #expect(try await fixture.store.loadRegistry().activeAccountID == personal.id)
    }

    @Test func switchingAwayFromAnUnsavedSwitchedLoginExplainsWhy() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        let other = AccountProfile(id: UUID(), displayName: "Other", email: "other@example.test",
                                   accountID: "other", createdAt: Date())
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        let otherHome = try await fixture.store.createProfileDirectory(id: other.id)
        try WorkspaceFixture.login(selected: "other", home: "other", access: "other", email: "other@example.test")
            .write(to: otherHome.appending(path: "auth.json"))
        try await fixture.store.addProfile(other)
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

    @Test @MainActor func workspaceSwitchedAccountsAreFlaggedAndNeverPolled() async throws {
        let fixture = try WorkspaceFixture()
        defer { fixture.clean() }
        let personal = fixture.profile("personal")
        let team = fixture.profile("team")
        try fixture.writeActive(selected: "personal", home: "personal", access: "personal")
        try await fixture.store.seedActiveProfile(personal)
        try await fixture.addSaved(team, selected: "team", home: "personal", access: "personal")
        let wrongUsage = WeeklyUsage(remainingPercent: 26, resetsAt: Date(timeIntervalSince1970: 2_000_000_000))
        try await fixture.store.cacheWeeklyUsage(wrongUsage, profileID: team.id)
        let client = UsageRecorder()
        let model = AccountController(store: fixture.store, codex: client,
                                      switchService: SwitchService(desktop: CountingDesktop(), store: fixture.store,
                                                                   codex: CredentialIdentity()))

        await model.start()
        model.refreshWeeklyUsage()
        await model.waitForWeeklyUsageRefresh()

        let personalHome = await fixture.store.profileHome(id: personal.id)
        #expect(await client.polledHomes == [personalHome])
        #expect(model.workspaceSwitchedAccountIDs == [team.id])
        #expect(model.usageStates[team.id] == .unavailable(AccountStoreError.workspaceSwitchedProfile.localizedDescription))
        #expect(model.usageStates[personal.id]?.displayedUsage?.remainingPercent == 59)
        #expect(try await fixture.store.loadUsageCache().entries.map(\.profileID) == [personal.id])
        let rows = model.snapshot(includeStrings: false).accounts
        #expect(rows.first(where: { $0.profile.id == team.id })?.needsSignIn == true)
        #expect(rows.first(where: { $0.profile.id == personal.id })?.needsSignIn == false)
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

    /// A ChatGPT login labelled `selected`, signed in to `home`, with an access token for `access`.
    static func login(
        selected: String,
        home: String?,
        access: String?,
        email: String = email,
        token: String = "token"
    ) throws -> Data {
        let accessToken = try access.map {
            try TestAuthFixture.jwtToken(claims: ["https://api.openai.com/auth": ["chatgpt_account_id": $0], "jti": token])
        } ?? token
        return try TestAuthFixture.authJSON(accountID: selected, claimAccountID: home, email: email,
                                            accessToken: accessToken)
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

private actor UsageRecorder: AccountClient {
    private(set) var polledHomes: [URL] = []
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        guard let identity = try CredentialIdentity.read(from: profileHome) else { throw CodexClientError.identityUnavailable }
        return identity
    }
    func login(profileHome: URL) async throws -> AccountIdentity { try await readIdentity(profileHome: profileHome) }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        .noCredit
    }
    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        polledHomes.append(profileHome)
        return WeeklyUsage(remainingPercent: 59, resetsAt: Date(timeIntervalSince1970: 2_000_000_000))
    }
}
