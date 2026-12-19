@testable import SwitcherCore
import Darwin
import Foundation
import Testing
@testable import CodexAccountSwitcher

struct AccountStoreTests {
    @Test func firstActivationCommitFailureRestoresUnsignedInState() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let auth = fixture.activeHome.appending(path: "auth.json")
        try FileManager.default.removeItem(at: auth)
        let profile = AccountProfile(id: UUID(), displayName: "First", email: nil, accountID: "first", createdAt: Date())
        let home = try await fixture.store.createProfileDirectory(id: profile.id)
        let bytes = Data(#"{"accountId":"first"}"#.utf8)
        try bytes.write(to: home.appending(path: "auth.json"))
        try await fixture.store.addProfile(profile)
        let registry = fixture.support.appending(path: "accounts.json")
        guard Darwin.chflags(registry.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.chflags(registry.path, 0) }
        let service = SwitchService(desktop: StoreTestDesktop(), store: fixture.store, codex: StoreTestMatchingCodex())
        await #expect(throws: OperationError.self) { try await service.switchAccount(to: profile.id) }
        #expect(try await fixture.store.loadRegistry().activeAccountID == nil)
        #expect(!FileManager.default.fileExists(atPath: auth.path))
        #expect(try Data(contentsOf: home.appending(path: "auth.json")) == bytes)
    }

    @Test func duplicateIdentityIsRejectedButDifferentWorkspaceIsAllowed() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let profiles = try await prepareSwitchProfiles(fixture)
        for accountID in [profiles.target.accountID!, "other-workspace"] {
            let profile = AccountProfile(id: UUID(), displayName: "Another", email: profiles.target.email,
                                         accountID: accountID, createdAt: Date())
            let home = try await fixture.store.createProfileDirectory(id: profile.id)
            try Data("test-only".utf8).write(to: home.appending(path: "auth.json"))
            if accountID == profiles.target.accountID {
                await #expect(throws: AccountStoreError.duplicateAccount) { try await fixture.store.addProfile(profile) }
                try await fixture.store.discardUnregisteredProfile(id: profile.id)
                #expect(!FileManager.default.fileExists(atPath: home.path))
            } else {
                try await fixture.store.addProfile(profile)
                try await fixture.store.discardUnregisteredProfile(id: profile.id)
                #expect(FileManager.default.fileExists(atPath: home.path))
            }
        }
        #expect(try await fixture.store.loadRegistry().accounts.count == 3)
    }

    @Test @MainActor func failedLoginRemovesOnlyItsUnregisteredProfile() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let profiles = try await prepareSwitchProfiles(fixture)
        let executable = fixture.root.appending(path: "fake-login")
        try Data(#"""
        #!/bin/sh
        read -r line
        printf '%s' 'test-only' > "$CODEX_HOME/auth.json"
        printf '%s\n' 'malformed handshake'
        """#.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let model = AppModel(store: fixture.store, codex: CodexClient(locator: .init(explicitURL: executable)),
            switchService: SwitchService(desktop: StoreTestDesktop(), store: fixture.store, codex: StoreTestMatchingCodex()))
        model.addAccount()
        for _ in 0..<200 where model.isAddingAccount { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.isAddingAccount)
        #expect(model.visibleError != nil)
        let directories = try FileManager.default.contentsOfDirectory(atPath: fixture.support.appending(path: "accounts").path)
        #expect(Set(directories) == Set([profiles.original.id.uuidString, profiles.target.id.uuidString]))
    }

    @Test func failedAccountListWriteDoesNotDeleteCredentials() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let profiles = try await prepareSwitchProfiles(fixture)
        let registry = fixture.support.appending(path: "accounts.json")
        guard Darwin.chflags(registry.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.chflags(registry.path, 0) }
        await #expect(throws: (any Error).self) { try await fixture.store.removeAccount(id: profiles.target.id) }
        let home = await fixture.store.profileHome(id: profiles.target.id)
        #expect(FileManager.default.fileExists(atPath: home.appending(path: "auth.json").path))
        #expect(try await fixture.store.loadRegistry().accounts.contains(profiles.target))
    }

    @Test func failedCredentialDeletionKeepsAccountInList() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let profiles = try await prepareSwitchProfiles(fixture)
        let auth = await fixture.store.profileHome(id: profiles.target.id).appending(path: "auth.json")
        guard Darwin.chflags(auth.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.chflags(auth.path, 0) }
        await #expect(throws: (any Error).self) { try await fixture.store.removeAccount(id: profiles.target.id) }
        #expect(FileManager.default.fileExists(atPath: auth.path))
        #expect(try await fixture.store.loadRegistry().accounts.contains(profiles.target))
    }

    @Test func switchingPreservesThreadHistoryAndSidebarFiles() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let profiles = try await prepareSwitchProfiles(fixture)
        let paths = [
            "sessions/2026/09/05/rollout.jsonl", "archived_sessions/rollout.jsonl",
            "state_5.sqlite", "state_5.sqlite-wal", "thread_history_1.sqlite",
            "thread_history_1.sqlite-wal", "session_index.jsonl", ".codex-global-state.json",
        ]
        for path in paths {
            let url = fixture.activeHome.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("unchanged:\(path)".utf8).write(to: url)
        }
        for target in [profiles.target, profiles.original] {
            try await SwitchService(
                desktop: StoreTestDesktop(), store: fixture.store,
                codex: StoreTestMatchingCodex()
            ).switchAccount(to: target.id)
            for path in paths {
                #expect(try Data(contentsOf: fixture.activeHome.appending(path: path)) == Data("unchanged:\(path)".utf8))
            }
        }
    }

    @Test func writesCredentialsWithRestrictedPermissionsAndAtomicTargetName() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let store = fixture.store
        let first = AccountProfile(
            id: UUID(), displayName: "First", email: "first@example.com",
            accountID: "account-first", createdAt: Date(), lastUsedAt: nil
        )
        try await store.seedActiveProfile(first)
        let firstHome = await store.profileHome(id: first.id)
        #expect(try permissions(firstHome.appending(path: "auth.json")) == 0o600)

        let second = AccountProfile(
            id: UUID(), displayName: "Second", email: "second@example.com",
            accountID: "account-second", createdAt: Date(), lastUsedAt: nil
        )
        let secondHome = try await store.createProfileDirectory(id: second.id)
        let secondBytes = Data("{\"account\":\"second\"}".utf8)
        try secondBytes.write(to: secondHome.appending(path: "auth.json"))
        try await store.addProfile(second)
        try await store.activateTargetCredential(id: second.id)

        let activeAuth = fixture.activeHome.appending(path: "auth.json")
        #expect(try Data(contentsOf: activeAuth) == secondBytes)
        #expect(try permissions(activeAuth) == 0o600)
        let credentialTemps = try FileManager.default.contentsOfDirectory(atPath: fixture.activeHome.path)
            .filter { $0.hasPrefix("auth.json.switcher-") }
        #expect(credentialTemps.isEmpty)
        let unexpected = try FileManager.default.contentsOfDirectory(atPath: fixture.activeHome.path)
            .filter { $0.contains("backup") || $0.contains("rollback") || $0.contains("journal") }
        #expect(unexpected.isEmpty)
    }

    @Test func realStoreRestoresAfterRegistryCommitFailure() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        let profiles = try await prepareSwitchProfiles(fixture)
        let accountsURL = fixture.support.appending(path: "accounts.json")
        guard Darwin.chflags(accountsURL.path, UInt32(UF_IMMUTABLE)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = Darwin.chflags(accountsURL.path, 0) }
        let service = SwitchService(
            desktop: StoreTestDesktop(),
            store: fixture.store,
            codex: StoreTestMatchingCodex()
        )

        do {
            try await service.switchAccount(to: profiles.target.id)
            Issue.record("Expected registry commit to fail")
        } catch let error as OperationError {
            #expect(error.stage == .commitActiveAccountID)
        } catch {
            Issue.record("Expected OperationError, got \(error)")
        }

        let activeAuth = fixture.activeHome.appending(path: "auth.json")
        #expect(try Data(contentsOf: activeAuth) == profiles.originalBytes)
        #expect(try await fixture.store.loadRegistry().activeAccountID == profiles.original.id)
    }

    @Test func cachesWeeklyUsageBatchWithPermissionsAndDecodesLegacyFormat() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }

        let firstID = UUID()
        let secondID = UUID()
        let unknownID = UUID()
        let firstProfile = AccountProfile(
            id: firstID, displayName: "One", email: "one@example.com",
            accountID: "account-1", createdAt: Date(), lastUsedAt: nil
        )
        let secondProfile = AccountProfile(
            id: secondID, displayName: "Two", email: "two@example.com",
            accountID: "account-2", createdAt: Date(), lastUsedAt: nil
        )
        try await fixture.store.seedActiveProfile(firstProfile)
        let secondHome = try await fixture.store.createProfileDirectory(id: secondID)
        try Data("second-fixture".utf8).write(to: secondHome.appendingPathComponent("auth.json"))
        try await fixture.store.addProfile(secondProfile)

        let firstEntry = UsageCacheEntry(
            profileID: firstID,
            usage: WeeklyUsage(remainingPercent: 80, resetsAt: Date(timeIntervalSince1970: 1_750_000_000),
                               resetCreditsRemaining: 2, codexCreditBalance: "45910.76"),
            fetchedAt: Date(timeIntervalSince1970: 1_749_000_000)
        )
        let secondEntry = UsageCacheEntry(
            profileID: secondID,
            usage: WeeklyUsage(remainingPercent: 35, resetsAt: Date(timeIntervalSince1970: 1_750_100_000), fiveHourRemainingPercent: 60),
            fetchedAt: Date(timeIntervalSince1970: 1_749_000_100)
        )
        let unknownEntry = UsageCacheEntry(
            profileID: unknownID,
            usage: WeeklyUsage(remainingPercent: 10, resetsAt: Date(timeIntervalSince1970: 1_750_200_000)),
            fetchedAt: Date(timeIntervalSince1970: 1_749_000_200)
        )

        try await fixture.store.cacheWeeklyUsage([firstEntry, secondEntry, unknownEntry])
        let reloadedStore = AccountStore(baseURL: fixture.support, activeHomeURL: fixture.activeHome)
        let cache = try await reloadedStore.loadUsageCache()

        #expect(cache.entries == [firstEntry, secondEntry])
        #expect(try permissions(fixture.support.appending(path: "usage-cache.json")) == 0o600)

        let legacyCache = """
        {"entries":[{"profileID":"\(firstID.uuidString)","usage":{"remainingPercent":73,"resetsAt":"2025-06-15T15:06:40Z"},"fetchedAt":"2025-06-04T01:20:00Z"}]}
        """
        try Data(legacyCache.utf8).write(to: fixture.support.appending(path: "usage-cache.json"))
        let legacyDecoded = try await AccountStore(baseURL: fixture.support, activeHomeURL: fixture.activeHome).loadUsageCache()
        #expect(legacyDecoded.entries.count == 1)
        #expect(legacyDecoded.entries[0].usage.remainingPercent == 73)
        #expect(legacyDecoded.entries[0].usage.fiveHourRemainingPercent == nil)
        #expect(legacyDecoded.entries[0].usage.resetCreditsRemaining == nil)
        #expect(legacyDecoded.entries[0].usage.codexCreditBalance == nil)
    }

    @Test func persistsSettingsAndLoadsLegacyDefaults() async throws {
        let fixture = try StoreFixture()
        defer { fixture.remove() }
        try FileManager.default.createDirectory(
            at: fixture.support,
            withIntermediateDirectories: true
        )
        let settingsURL = fixture.support.appending(path: "settings.json")
        try Data(#"{"language":"english","resetExpiryExperimentEnabled":true}"#.utf8).write(to: settingsURL)

        let legacySettings = try await fixture.store.loadSettings()
        #expect(legacySettings.language == .english)
        #expect(legacySettings.showsMenuBarPercentage)
        #expect(!legacySettings.showsFiveHourUsage)
        #expect(!legacySettings.autoResetEnabled)
        #expect(!AppSettings.default.showsFiveHourUsage)
        #expect(!AppSettings.default.autoResetEnabled)
        #expect(legacySettings.statusBarUsageWindow == .fiveHour)
        #expect(legacySettings.popoverAccountRows == .three)
        #expect(legacySettings.lowUsageThreshold == nil)

        let updatedSettings = AppSettings(
            language: .simplifiedChinese,
            showsMenuBarPercentage: false,
            showsFiveHourUsage: true,
            statusBarUsageWindow: .weekly,
            popoverAccountRows: .eight,
            lowUsageThreshold: 15
        )
        try await fixture.store.saveSettings(updatedSettings)
        let reloadedStore = AccountStore(
            baseURL: fixture.support,
            activeHomeURL: fixture.activeHome
        )
        #expect(try await reloadedStore.loadSettings() == updatedSettings)
        #expect(try permissions(settingsURL) == 0o600)

        for invalid in [0, 100] {
            try Data(#"{"lowUsageThreshold":\#(invalid)}"#.utf8).write(to: settingsURL)
            do {
                _ = try await fixture.store.loadSettings()
                Issue.record("Out-of-range threshold \(invalid) should fail decoding.")
            } catch is DecodingError {}
        }
    }

    @Test func migratesLegacyApplicationSupportDirectory() async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "codex-switcher-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appending(path: "Codex Account Switcher Lite", directoryHint: .isDirectory)
        let current = root.appending(path: "Codex Account Switcher", directoryHint: .isDirectory)
        let activeHome = root.appending(path: "active", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: activeHome, withIntermediateDirectories: true)
        try Data(#"{"accounts":[],"version":1}"#.utf8).write(
            to: legacy.appending(path: "accounts.json")
        )

        let store = AccountStore(
            baseURL: current,
            legacyBaseURL: legacy,
            activeHomeURL: activeHome
        )
        _ = try await store.loadRegistry()

        #expect(FileManager.default.fileExists(atPath: current.appending(path: "accounts.json").path))
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func prepareSwitchProfiles(
        _ fixture: StoreFixture
    ) async throws -> (original: AccountProfile, target: AccountProfile, originalBytes: Data) {
        let original = AccountProfile(
            id: UUID(), displayName: "Original", email: "original@example.com",
            accountID: "original-id", createdAt: Date(), lastUsedAt: nil
        )
        try Data(#"{"accountId":"original-id","email":"original@example.com"}"#.utf8)
            .write(to: fixture.activeHome.appending(path: "auth.json"))
        try await fixture.store.seedActiveProfile(original)
        let originalAuth = await fixture.store.profileHome(id: original.id).appending(path: "auth.json")
        let originalBytes = try Data(contentsOf: originalAuth)

        let target = AccountProfile(
            id: UUID(), displayName: "Target", email: "target@example.com",
            accountID: "target-id", createdAt: Date(), lastUsedAt: nil
        )
        let targetHome = try await fixture.store.createProfileDirectory(id: target.id)
        try Data(#"{"accountId":"target-id","email":"target@example.com"}"#.utf8)
            .write(to: targetHome.appending(path: "auth.json"))
        try await fixture.store.addProfile(target)
        return (original, target, originalBytes)
    }
}

private struct StoreTestDesktop: DesktopControlling {
    func closeDesktop() async throws {}
    func reopenDesktop() async throws {}
}

private struct StoreTestMatchingCodex: CodexIdentityReading {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        let fields = try JSONSerialization.jsonObject(with: Data(contentsOf: profileHome.appending(path: "auth.json"))) as! [String: String]
        return AccountIdentity(accountID: fields["accountId"], email: fields["email"])
    }
}

private struct StoreFixture {
    let root: URL
    let activeHome: URL
    let support: URL
    let store: AccountStore

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appending(path: "codex-switcher-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        activeHome = root.appending(path: "active", directoryHint: .isDirectory)
        support = root.appending(path: "support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: activeHome, withIntermediateDirectories: true)
        try Data("{\"account\":\"first\"}".utf8).write(to: activeHome.appending(path: "auth.json"))
        store = AccountStore(baseURL: support, activeHomeURL: activeHome)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
