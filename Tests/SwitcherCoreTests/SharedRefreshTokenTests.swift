import Foundation
import Testing
@testable import SwitcherCore

/// Workspace copies of one sign-in share one refresh token, and OpenAI rotates it on every
/// renewal. When any copy renews, the others must get the new token or need a fresh sign-in.
struct SharedRefreshTokenTests {
    @Test func credentialsExposeTheRefreshTokenAndReplaceOnlyIt() throws {
        let login = try SignIn.login(selected: "team", refresh: "r0", renewed: SignIn.t0, userID: "user-1")
        let parsed = try ParsedCredential.decode(login)
        #expect(parsed.refreshToken == "r0")
        #expect(parsed.lastRefresh == ISO8601Timestamp.parse(SignIn.t0))
        #expect(parsed.userID == "user-1")

        let updated = try #require(ParsedCredential.replacingRefreshToken(in: login, with: "r1"))
        #expect(String(decoding: updated, as: UTF8.self)
            == String(decoding: login, as: UTF8.self).replacingOccurrences(of: "\"r0\"", with: "\"r1\""))
        let renewed = try ParsedCredential.decode(updated)
        #expect(renewed.refreshToken == "r1")
        #expect(renewed.selectedAccountID == "team" && renewed.rawAccessToken == parsed.rawAccessToken)
        #expect(renewed.lastRefresh == parsed.lastRefresh)

        // Ambiguous or missing tokens are never guessed at.
        let twice = Data(#"{"OPENAI_API_KEY":"r0","tokens":{"account_id":"team","refresh_token":"r0"}}"#.utf8)
        #expect(ParsedCredential.replacingRefreshToken(in: twice, with: "r1") == nil)
        let none = try SignIn.login(selected: "team", refresh: nil, renewed: SignIn.t0)
        #expect(ParsedCredential.replacingRefreshToken(in: none, with: "r1") == nil)
        // Codex escapes quotes and backslashes; the token is found as it is written.
        let escaped = Data(#"{"tokens":{"account_id":"team","refresh_token":"a\"b\\c"}}"#.utf8)
        let replaced = try #require(ParsedCredential.replacingRefreshToken(in: escaped, with: "r1"))
        #expect(String(decoding: replaced, as: UTF8.self) == #"{"tokens":{"account_id":"team","refresh_token":"r1"}}"#)
        // A last_refresh Codex did not write as text is unknown, not a parse failure.
        let numeric = Data(#"{"last_refresh":12,"tokens":{"account_id":"team","refresh_token":"r0"}}"#.utf8)
        #expect(try ParsedCredential.decode(numeric).lastRefresh == nil)
    }

    @Test func aRenewalReachesTheSignInsOtherWorkspaces() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        let personal = try await fixture.save("personal", refresh: "r0", renewed: SignIn.t0)
        let team = try await fixture.save("team", refresh: "r0", renewed: SignIn.t0)
        let edu = try await fixture.save("edu", refresh: "r0", renewed: SignIn.t0)
        let teamBefore = try await fixture.login(team)
        try await fixture.share()

        // A usage read renews the personal copy.
        try await fixture.write(personal, SignIn.login(selected: "personal", access: "fresh", refresh: "r1", renewed: SignIn.t1))
        let stopped = StopRecorder(fixture: fixture)
        try await fixture.store.shareRenewedRefreshTokens(beforeUpdatingProfile: stopped.stop)

        // Each copy keeps its workspace, access token, ID token and renewal time.
        #expect(try await fixture.login(team) == ParsedCredential.replacingRefreshToken(in: teamBefore, with: "r1"))
        #expect(try await fixture.parsed(edu).refreshToken == "r1")
        #expect(try await fixture.parsed(edu).selectedAccountID == "edu")
        // Each reader was stopped while its login still held the old token, and only those.
        let teamHome = await fixture.store.profileHome(id: team.id)
        let eduHome = await fixture.store.profileHome(id: edu.id)
        #expect(Set(await stopped.homes) == [teamHome, eduHome])
        #expect(await stopped.tokensAtStop.allSatisfy { $0 == "r0" })

        // Nothing changed since, so the next pass leaves everything alone.
        let unchanged = StopRecorder(fixture: fixture)
        try await fixture.store.shareRenewedRefreshTokens(beforeUpdatingProfile: unchanged.stop)
        #expect(await unchanged.homes.isEmpty)
    }

    @Test func aSeparateSignInOrAnOlderLoginIsNeverTouched() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        let personal = try await fixture.save("personal", refresh: "r0", renewed: SignIn.t0)
        // The same user signed in separately: another token family.
        let separate = try await fixture.save("edu", refresh: "s0", renewed: SignIn.t0)
        // Another user cannot share the token; even if a file claimed so, it is left alone.
        let other = try await fixture.save("other", email: "other@example.test", home: "other", refresh: "r0", renewed: SignIn.t0)
        // A copy holding an older token than the renewal replaced is not that renewal's sibling.
        let older = try await fixture.save("team", refresh: "r-old", renewed: SignIn.t0)
        let sibling = try await fixture.save("lab", refresh: "r0", renewed: SignIn.t0)
        let before = try await [fixture.login(separate), fixture.login(other), fixture.login(older)]
        try await fixture.share()

        try await fixture.write(personal, SignIn.login(selected: "personal", refresh: "r1", renewed: SignIn.t1))
        try await fixture.share()
        #expect(try await [fixture.login(separate), fixture.login(other), fixture.login(older)] == before)
        #expect(try await fixture.parsed(sibling).refreshToken == "r1")

        // A token change without a later renewal time is no renewal (an older login restored).
        try await fixture.write(personal, SignIn.login(selected: "personal", refresh: "r-restored", renewed: SignIn.t0))
        try await fixture.share()
        #expect(try await fixture.parsed(sibling).refreshToken == "r1")
    }

    @Test func switchingAccountsIsNotARenewal() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        // Codex is on the personal login; the team account is a separate, newer sign-in of the same user.
        try fixture.writeLive(SignIn.login(selected: "personal", refresh: "r0", renewed: SignIn.t0))
        let personal = fixture.profile("personal")
        try await fixture.store.seedActiveProfile(personal)
        let team = try await fixture.save("team", refresh: "s0", renewed: SignIn.t1)
        let savedPersonal = try await fixture.login(personal)
        _ = try await fixture.store.syncActiveCredential { _ in }
        try await fixture.share()

        let service = SwitchService(desktop: NoopDesktop(), store: fixture.store, codex: CredentialIdentity())
        try await service.switchAccount(to: team.id)
        _ = try await fixture.store.syncActiveCredential { _ in }
        try await fixture.share()

        #expect(try await fixture.login(personal) == savedPersonal)
        #expect(try await fixture.login(team) == fixture.liveLogin())
    }

    @Test func codexsRenewalReachesSavedWorkspacesThroughSync() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        try fixture.writeLive(SignIn.login(selected: "personal", refresh: "r0", renewed: SignIn.t0))
        let personal = fixture.profile("personal")
        try await fixture.store.seedActiveProfile(personal)
        let team = try await fixture.save("team", refresh: "r0", renewed: SignIn.t0)

        // Codex Desktop renews its login.
        try fixture.writeLive(SignIn.login(selected: "personal", access: "desktop", refresh: "r1", renewed: SignIn.t1))
        _ = try await fixture.store.syncActiveCredential { _ in }
        let stopped = StopRecorder(fixture: fixture)
        try await fixture.store.shareRenewedRefreshTokens(beforeUpdatingProfile: stopped.stop)

        #expect(try await fixture.login(personal) == fixture.liveLogin())
        #expect(try await fixture.parsed(team).refreshToken == "r1")
        #expect(await stopped.homes == [fixture.store.profileHome(id: team.id)])
    }

    @Test func aStaleLiveLoginNeverOverwritesARenewedSavedCopy() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        let live = try SignIn.login(selected: "personal", access: "desktop", refresh: "r0", renewed: SignIn.t0)
        try fixture.writeLive(live)
        let personal = fixture.profile("personal")
        try await fixture.store.seedActiveProfile(personal)
        let team = try await fixture.save("team", refresh: "r0", renewed: SignIn.t0)
        try await fixture.share()

        // The usage read of the active account renews it; Codex still holds the old token.
        let renewed = try SignIn.login(selected: "personal", access: "usage", refresh: "r1", renewed: SignIn.t1)
        try await fixture.write(personal, renewed)
        _ = try await fixture.store.syncActiveCredential { _ in }
        try await fixture.share()

        #expect(try await fixture.login(personal) == renewed)
        // Codex keeps its own access token and gets the token that still works.
        #expect(try fixture.liveLogin() == ParsedCredential.replacingRefreshToken(in: live, with: "r1"))
        #expect(try await fixture.parsed(team).refreshToken == "r1")

        // Saving before a switch keeps the renewed copy too.
        try await fixture.store.saveCurrentCredential()
        #expect(try await fixture.login(personal) == renewed)
        // Once Codex renews again, its login is the newest and is saved as usual.
        let desktop = try SignIn.login(selected: "personal", access: "desktop-2", refresh: "r2", renewed: SignIn.t2)
        try fixture.writeLive(desktop)
        _ = try await fixture.store.syncActiveCredential { _ in }
        try await fixture.share()
        #expect(try await fixture.login(personal) == desktop)
        #expect(try await fixture.parsed(team).refreshToken == "r2")
    }

    @Test func choosingTheWorkspaceAgainStillRepairsARenewedRevertedCopy() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        let live = try SignIn.login(selected: "team", access: "desktop", refresh: "r0", renewed: SignIn.t0)
        try fixture.writeLive(live)
        let team = fixture.profile("team")
        try await fixture.store.seedActiveProfile(team)
        // A CLI without workspace routing renewed the saved copy back to the personal workspace.
        try await fixture.write(team, SignIn.login(selected: "team", workspace: "personal", access: "usage", refresh: "r1", renewed: SignIn.t1))
        #expect(await fixture.store.profileLoginHasRevertedWorkspace(id: team.id))

        _ = try await fixture.store.syncActiveCredential { _ in }
        let repaired = try #require(ParsedCredential.replacingRefreshToken(in: live, with: "r1"))
        #expect(try await fixture.login(team) == repaired)
        #expect(try fixture.liveLogin() == repaired)
        #expect(await !fixture.store.profileLoginHasRevertedWorkspace(id: team.id))
    }

    @Test func aReaderThatCannotStopKeepsItsLoginUntilTheNextPass() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        let personal = try await fixture.save("personal", refresh: "r0", renewed: SignIn.t0)
        let team = try await fixture.save("team", refresh: "r0", renewed: SignIn.t0)
        let teamBefore = try await fixture.login(team)
        try await fixture.share()
        try await fixture.write(personal, SignIn.login(selected: "personal", refresh: "r1", renewed: SignIn.t1))

        await #expect(throws: CodexClientError.timeout) {
            try await fixture.store.shareRenewedRefreshTokens { _ in throw CodexClientError.timeout }
        }
        #expect(try await fixture.login(team) == teamBefore)
        try await fixture.share()
        #expect(try await fixture.parsed(team).refreshToken == "r1")
    }

    @Test @MainActor func accountsSharingATokenAreReadOneAtATime() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        try fixture.writeLive(SignIn.login(selected: "personal", access: "desktop", refresh: "r0", renewed: SignIn.t0))
        let personal = fixture.profile("personal")
        try await fixture.store.seedActiveProfile(personal)
        let team = try await fixture.save("team", refresh: "r0", renewed: SignIn.t0)
        let separate = try await fixture.save("edu", refresh: "s0", renewed: SignIn.t0)
        // The first read of the shared sign-in renews it, as a read with an expired access token does.
        let client = RenewingClient(renewOnFirstRead: ["r0"])
        let model = AccountController(store: fixture.store, codex: client,
                                      switchService: SwitchService(desktop: NoopDesktop(), store: fixture.store,
                                                                   codex: CredentialIdentity()))
        await model.start()
        model.refreshWeeklyUsage()
        await model.waitForWeeklyUsageRefresh()

        let personalHome = await fixture.store.profileHome(id: personal.id)
        let teamHome = await fixture.store.profileHome(id: team.id)
        let separateHome = await fixture.store.profileHome(id: separate.id)
        // The second copy was read only after it had the renewed token.
        #expect(await client.tokensAtRead[personalHome] == "r0")
        #expect(await client.tokensAtRead[teamHome] == "r1")
        #expect(await client.tokensAtRead[separateHome] == "s0")
        #expect(await client.overlappingSharedReads == 0)
        #expect(await client.stoppedHomes.contains(teamHome))
        // Codex's live login of the renewed account got the token too, with its own access token.
        let live = try ParsedCredential.decode(fixture.liveLogin())
        #expect(live.refreshToken == "r1")
        #expect(try live.rawAccessToken == SignIn.accessToken("personal", mark: "desktop"))
        #expect(model.usageStates[team.id]?.displayedUsage != nil)
    }

    @Test @MainActor func aForcedRenewalReachesTheSignInsOtherWorkspaces() async throws {
        let fixture = try SignIn()
        defer { fixture.clean() }
        // Codex is on another user's login, so the saved sign-in may be renewed in the background.
        try fixture.writeLive(SignIn.login(selected: "other", email: "other@example.test", home: "other",
                                           refresh: "o0", renewed: SignIn.t0))
        let personal = try await fixture.save("personal", refresh: "r0", renewed: SignIn.t0)
        let team = try await fixture.save("team", refresh: "r0", renewed: SignIn.t0)
        let client = RenewingClient(renewOnFirstRead: [])
        let subscriptions = RejectingSubscriptions(rejectOnce: "team")
        let model = AccountController(store: fixture.store, codex: client,
                                      switchService: SwitchService(desktop: NoopDesktop(), store: fixture.store,
                                                                   codex: CredentialIdentity()),
                                      subscriptionClient: subscriptions)
        await model.start()
        model.refreshWeeklyUsage()
        await model.waitForWeeklyUsageRefresh()

        #expect(await client.renewedHomes == [fixture.store.profileHome(id: team.id)])
        #expect(try await fixture.parsed(team).refreshToken == "r1")
        #expect(try await fixture.parsed(personal).refreshToken == "r1")
        #expect(await client.stoppedHomes.contains(fixture.store.profileHome(id: personal.id)))
        #expect(model.subscriptionStates[team.id]?.displayedSubscription != nil)
    }
}

/// Saved logins of one ChatGPT user (signed in to the `personal` workspace) and Codex's live login.
private struct SignIn {
    static let email = "shared@example.test"
    static let t0 = "2026-12-01T08:00:00.123456Z"
    static let t1 = "2026-12-11T08:00:00Z"
    static let t2 = "2026-12-12T08:00:00Z"
    let root: URL
    let active: URL
    let store: AccountStore

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "shared-refresh-\(UUID())")
        active = root.appending(path: "active")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: active)
    }

    /// An access token minted for `workspace`; `mark` only tells tokens apart.
    static func accessToken(_ workspace: String, mark: String = "") throws -> String {
        try TestAuthFixture.jwtToken(claims: ["https://api.openai.com/auth": ["chatgpt_account_id": workspace], "jti": mark])
    }

    /// A login labelled `selected` of the sign-in to `home`, with an access token (marked
    /// `access`) minted for `workspace`, by default the label's own.
    static func login(
        selected: String,
        email: String = email,
        home: String = "personal",
        workspace: String? = nil,
        access: String = "",
        refresh: String?,
        renewed: String,
        userID: String? = nil
    ) throws -> Data {
        try TestAuthFixture.authJSON(accountID: selected, claimAccountID: home, email: email,
                                     accessToken: accessToken(workspace ?? selected, mark: access),
                                     refreshToken: refresh, lastRefresh: renewed, userID: userID)
    }

    func profile(_ accountID: String, email: String = email) -> AccountProfile {
        AccountProfile(id: UUID(), displayName: accountID, email: email, accountID: accountID, createdAt: Date())
    }

    func save(_ accountID: String, email: String = email, home: String = "personal",
              refresh: String, renewed: String) async throws -> AccountProfile {
        let profile = profile(accountID, email: email)
        let directory = try await store.createProfileDirectory(id: profile.id)
        try Self.login(selected: accountID, email: email, home: home, refresh: refresh, renewed: renewed)
            .write(to: directory.appending(path: "auth.json"))
        try await store.addProfile(profile)
        return profile
    }

    func write(_ profile: AccountProfile, _ login: Data) async throws {
        try login.write(to: await store.profileHome(id: profile.id).appending(path: "auth.json"))
    }

    func writeLive(_ login: Data) throws { try login.write(to: active.appending(path: "auth.json")) }
    func liveLogin() throws -> Data { try Data(contentsOf: active.appending(path: "auth.json")) }

    func login(_ profile: AccountProfile) async throws -> Data {
        try Data(contentsOf: await store.profileHome(id: profile.id).appending(path: "auth.json"))
    }

    func parsed(_ profile: AccountProfile) async throws -> ParsedCredential {
        try await ParsedCredential.decode(login(profile))
    }

    func share() async throws {
        try await store.shareRenewedRefreshTokens { _ in }
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
}

/// Records which readers were stopped, and the token each login held at that moment.
private actor StopRecorder {
    let fixture: SignIn
    private(set) var homes: [URL] = []
    private(set) var tokensAtStop: [String?] = []
    init(fixture: SignIn) { self.fixture = fixture }

    nonisolated var stop: @Sendable (URL) async throws -> Void {
        { [self] home in await self.record(home) }
    }

    private func record(_ home: URL) {
        homes.append(home)
        let login = try? ParsedCredential.decode(Data(contentsOf: home.appending(path: "auth.json")))
        tokensAtStop.append(login?.refreshToken)
    }
}

/// Usage reads that renew a login the first time its token is seen, as Codex does when the
/// access token has expired, and forced renewals that always renew.
private actor RenewingClient: AccountClient {
    private var renewOnFirstRead: Set<String>
    private(set) var tokensAtRead: [URL: String] = [:]
    private(set) var stoppedHomes: [URL] = []
    private(set) var renewedHomes: [URL] = []
    private(set) var overlappingSharedReads = 0
    private var readingTokens: [String] = []

    init(renewOnFirstRead: Set<String>) { self.renewOnFirstRead = renewOnFirstRead }

    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        let login = try ParsedCredential.decode(Data(contentsOf: profileHome.appending(path: "auth.json")))
        let token = login.refreshToken ?? ""
        tokensAtRead[profileHome] = token
        if readingTokens.contains(token) { overlappingSharedReads += 1 }
        readingTokens.append(token)
        // Give a concurrent read of the same sign-in the chance to start.
        try await Task.sleep(for: .milliseconds(50))
        readingTokens.remove(at: readingTokens.firstIndex(of: token)!)
        if renewOnFirstRead.remove(token) != nil { try renew(profileHome) }
        return WeeklyUsage(remainingPercent: 70, resetsAt: Date(timeIntervalSince1970: 2_000_000_000))
    }

    func refreshIdentity(profileHome: URL) async throws -> AccountIdentity {
        renewedHomes.append(profileHome)
        try renew(profileHome)
        guard let identity = try CredentialIdentity.read(from: profileHome) else { throw CodexClientError.identityUnavailable }
        return identity
    }

    func stopUsageSession(profileHome: URL) async throws { stoppedHomes.append(profileHome) }

    private func renew(_ home: URL) throws {
        let path = home.appending(path: "auth.json")
        let login = try ParsedCredential.decode(Data(contentsOf: path))
        let next = (login.refreshToken ?? "r").dropLast() + "1"
        try SignIn.login(selected: login.selectedAccountID!, email: login.email!, home: login.tokenAccountID!,
                         access: "renewed", refresh: String(next), renewed: SignIn.t1)
            .write(to: path)
    }

    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        guard let identity = try CredentialIdentity.read(from: profileHome) else { throw CodexClientError.identityUnavailable }
        return identity
    }
    func login(profileHome: URL) async throws -> AccountIdentity { try await readIdentity(profileHome: profileHome) }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        .noCredit
    }
}

/// Refuses one account's first subscription read as unauthenticated.
private actor RejectingSubscriptions: SubscriptionClient {
    private var reject: String?
    init(rejectOnce accountID: String) { reject = accountID }

    func readSubscription(credential: Data, expectedAccountID: String?,
                          expectedEmail: String?) async throws -> LiveSubscription {
        if let reject, reject == expectedAccountID {
            self.reject = nil
            throw LiveSubscriptionError.unauthenticated
        }
        return LiveSubscription(activeUntil: nil, planType: "plus", isActive: true,
                                willRenew: nil, isDelinquent: nil, fetchedAt: Date())
    }
}
