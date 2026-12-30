@testable import SwitcherCore
@testable import SwitcherHost
import Foundation
import Testing

struct AntigravityTests {
    private static func makeTokenBytes(email: String, access: String = "acc-1", refresh: String = "ref-1") -> Data {
        let json = """
        {"token":{"access_token":"\(access)","token_type":"Bearer","refresh_token":"\(refresh)","expiry":"2026-12-17T22:06:40+08:00"},"auth_method":"consumer","id_token_email":"\(email)","writer_id":"writer-1"}
        """
        return Data(json.utf8)
    }

    @Test func credentialDecodeAndKeyringCodecRoundTrip() throws {
        let bytes = Self.makeTokenBytes(email: "User@Example.com")
        let parsed = try AntigravityCredential.decode(bytes)
        #expect(parsed.email == "User@Example.com")
        #expect(parsed.authMethod == "consumer")
        #expect(parsed.identity == AccountIdentity(provider: .antigravity, accountID: "user@example.com", email: "User@Example.com"))

        let encoded = AntigravityCredential.encodeMacOSKeyringPayload(bytes)
        #expect(encoded.hasPrefix(AntigravityCredential.goKeyringBase64Prefix))
        let decoded = try AntigravityCredential.decodeKeyringPayload(encoded)
        #expect(decoded == bytes)

        // Plain JSON without go-keyring-base64 prefix is also accepted.
        let rawDecoded = try AntigravityCredential.decodeKeyringPayload(String(decoding: bytes, as: UTF8.self))
        #expect(rawDecoded == bytes)

        // Reject missing email and missing tokens.
        #expect(throws: AntigravityClientError.invalidCredential) {
            _ = try AntigravityCredential.decode(Data(#"{"token":{"refresh_token":"r"}}"#.utf8))
        }
        #expect(throws: AntigravityClientError.invalidCredential) {
            _ = try AntigravityCredential.decode(Data(#"{"token":{},"id_token_email":"a@b.com"}"#.utf8))
        }
    }

    #if os(macOS)
    @Test func unifiedLoginIsDiscoveredAfterStartupAndSwitchesLeaveLegacyLoginIntact() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "agy-slots-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = ["ANTIGRAVITY_HOME": home.path]
        let store = SystemAntigravityActiveCredentialStore.resolved(environment: environment)
        let legacy = home.appending(path: "antigravity-oauth-token")
        let unified = home.appending(path: "antigravity-oauth-token-unified")
        let old = Self.makeTokenBytes(email: "old@example.com")
        let current = Self.makeTokenBytes(email: "current@example.com")
        let target = Self.makeTokenBytes(email: "target@example.com")
        #expect(try store.readActiveCredential() == nil)
        try store.writeActiveCredential(old)
        #expect(try Data(contentsOf: legacy) == old)
        #expect(try store.readActiveCredential() == old)

        try current.write(to: unified)
        #expect(try store.readActiveCredential() == current)
        try store.writeActiveCredential(target)
        #expect(try Data(contentsOf: unified) == target)
        #expect(try Data(contentsOf: legacy) == old)
        try store.clearActiveCredential()
        #expect(!FileManager.default.fileExists(atPath: unified.path))
        #expect(try store.readActiveCredential() == old)
    }

    @Test func unifiedOnlyLoginConfirmsSavedProfileWithoutDuplicatingIt() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-unified-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "cli")
        let live = SystemAntigravityActiveCredentialStore.resolved(environment: ["ANTIGRAVITY_HOME": home.path])
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "codex"),
                                 antigravityStore: live)
        let profile = AccountProfile(id: UUID(), provider: .antigravity, displayName: "AG",
                                     email: "me@example.com", accountID: "me@example.com", createdAt: Date())
        let saved = try await store.createProfileDirectory(id: profile.id)
        let token = saved.appending(path: AntigravityCredential.tokenFileName)
        try Self.makeTokenBytes(email: "me@example.com").write(to: token)
        try await store.addProfile(profile)
        #expect(try await store.syncActiveAntigravityCredential().activeAntigravityAccountID == nil)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let current = Data(#"{"token":{"refresh_token":"updated"},"id_token_email":"me@example.com","unified":true}"#.utf8)
        try current.write(to: home.appending(path: "antigravity-oauth-token-unified"))
        let registry = try await store.syncActiveAntigravityCredential()
        #expect(registry.activeAntigravityAccountID == profile.id)
        #expect(registry.accounts.count == 1)
        #expect(try Data(contentsOf: token) == current)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "antigravity-oauth-token").path))
    }

    @Test func explicitLoginModeAndUnreadableUnifiedStoreNeverFallThroughToAnotherAccount() throws {
        let home = FileManager.default.temporaryDirectory.appending(path: "agy-explicit-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        func resolve(_ mode: String) -> any AntigravityActiveCredentialStore {
            SystemAntigravityActiveCredentialStore.resolved(environment: [
                "ANTIGRAVITY_HOME": home.path, "AGY_UNIFIED_LOGIN": mode,
            ])
        }
        let legacy = resolve("0")
        let unified = resolve("1")
        let old = Self.makeTokenBytes(email: "old@example.com")
        try legacy.writeActiveCredential(old)
        #expect(try unified.readActiveCredential() == nil)
        let path = home.appending(path: "antigravity-oauth-token-unified")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let automatic = resolve("")
        #expect(throws: (any Error).self) { try automatic.readActiveCredential() }
        #expect(throws: (any Error).self) { try automatic.writeActiveCredential(Self.makeTokenBytes(email: "new@example.com")) }
        #expect(throws: (any Error).self) { try automatic.clearActiveCredential() }
        #expect(try legacy.readActiveCredential() == old)
    }
    #endif

    @Test func parsesAntigravityUsageJSONWithGeminiAndClaudeGroups() throws {
        let sample = """
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.2547, "reset_time": "2026-12-20T07:49:53Z"},
                    {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.6684, "reset_time": "2026-12-17T15:50:39Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.8164, "reset_time": "2026-12-19T11:20:10Z"},
                    {"id": "3p-5h", "window": "5h", "remaining_fraction": 0.8044, "reset_time": "2026-12-17T17:59:32Z"}
                  ]
                }
              ]
            }
          }
        }
        """
        let usage = try AntigravityClient.parseUsageJSON(Data(sample.utf8))
        #expect(usage.primaryGroupName == "Gemini")
        #expect(usage.remainingPercent == 25)
        #expect(usage.fiveHourRemainingPercent == 67)
        let secondary = try #require(usage.secondaryGroups)
        #expect(secondary.count == 1)
        #expect(secondary[0].name == "Claude")
        #expect(secondary[0].remainingPercent == 82)
        #expect(secondary[0].fiveHourRemainingPercent == 80)

        let failedSample = #"{"status":"ERROR","error":"Not signed in"}"#
        #expect(throws: AntigravityClientError.usageUnavailable("Not signed in")) {
            _ = try AntigravityClient.parseUsageJSON(Data(failedSample.utf8))
        }
    }

    @Test func parsesAntigravityUsageWhenSomeGroupsMissResetTime() throws {
        let sample = """
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.42, "reset_time": "2026-12-20T07:49:53Z"},
                    {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "2026-12-17T15:50:39Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 1},
                    {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1}
                  ]
                }
              ]
            }
          }
        }
        """
        let usage = try AntigravityClient.parseUsageJSON(Data(sample.utf8))
        #expect(usage.primaryGroupName == "Gemini")
        #expect(usage.remainingPercent == 42)
        #expect(usage.resetsAt == ISO8601Timestamp.parse("2026-12-20T07:49:53Z"))
        #expect(usage.fiveHourRemainingPercent == 75)
        #expect(usage.fiveHourResetsAt == ISO8601Timestamp.parse("2026-12-17T15:50:39Z"))

        let secondary = try #require(usage.secondaryGroups)
        #expect(secondary.count == 1)
        #expect(secondary[0].name == "Claude")
        #expect(secondary[0].remainingPercent == 100)
        #expect(secondary[0].resetsAt == nil)
        #expect(secondary[0].fiveHourRemainingPercent == 100)
        #expect(secondary[0].fiveHourResetsAt == nil)

        // Verify cache/snapshot JSON round-trip preserves nil resetsAt alongside present resetsAt.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = ISO8601Timestamp.encodeDateStrategy
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = ISO8601Timestamp.decodeDateStrategy
        let roundTripped = try decoder.decode(WeeklyUsage.self, from: encoder.encode(usage))
        #expect(roundTripped == usage)
    }

    @Test func parsesAntigravityUsageWhenAllGroupsMissResetTime() throws {
        let sample = """
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 1, "reset_time": null},
                    {"id": "gemini-5h", "window": "5h", "remaining_fraction": 1, "reset_time": ""}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 1},
                    {"id": "3p-5h", "window": "5h", "remaining_fraction": 1}
                  ]
                }
              ]
            }
          }
        }
        """
        let usage = try AntigravityClient.parseUsageJSON(Data(sample.utf8))
        #expect(usage.primaryGroupName == "Gemini")
        #expect(usage.remainingPercent == 100)
        #expect(usage.resetsAt == nil)
        #expect(usage.fiveHourRemainingPercent == 100)
        #expect(usage.fiveHourResetsAt == nil)

        let secondary = try #require(usage.secondaryGroups)
        #expect(secondary.count == 1)
        #expect(secondary[0].name == "Claude")
        #expect(secondary[0].remainingPercent == 100)
        #expect(secondary[0].resetsAt == nil)
        #expect(secondary[0].fiveHourRemainingPercent == 100)
        #expect(secondary[0].fiveHourResetsAt == nil)

        // A non-empty malformed reset_time string is still rejected rather than silently accepted.
        let malformedReset = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 1, "reset_time": "not-a-date"}
                  ]
                }
              ]
            }
          }
        }
        """
        #expect(throws: AntigravityClientError.usageUnavailable("Antigravity did not return usable quota buckets.")) {
            _ = try AntigravityClient.parseUsageJSON(Data(malformedReset.utf8))
        }
    }

    @Test func legacyAccountsJSONDefaultsProviderToCodex() throws {
        let legacyJSON = """
        {
          "activeAccountID": "11111111-1111-1111-1111-111111111111",
          "accounts": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "displayName": "legacy",
              "email": "legacy@example.test",
              "accountID": "acct-1",
              "createdAt": "2026-09-15T00:00:00Z"
            }
          ]
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = ISO8601Timestamp.decodeDateStrategy
        let registry = try decoder.decode(AccountRegistry.self, from: Data(legacyJSON.utf8))
        #expect(registry.activeAccountID == UUID(uuidString: "11111111-1111-1111-1111-111111111111"))
        #expect(registry.activeAntigravityAccountID == nil)
        #expect(registry.accounts.count == 1)
        #expect(registry.accounts[0].provider == .codex)
    }

    @Test @MainActor func codexAndAntigravityCoexistSwitchWithoutTouchingDesktopAndKeepOrderIsolated() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-e2e-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let codexHome = root.appending(path: "codex-home", directoryHint: .isDirectory)
        let agTokenFile = root.appending(path: "ag-active/antigravity-oauth-token")
        let agActiveStore = FileOnlyAntigravityCredentialStore(tokenFileURL: agTokenFile)

        // Seed both Codex and Antigravity active logins with the EXACT same email to prove zero collision.
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try writeCodexAuth(to: codexHome.appending(path: "auth.json"), email: "shared@example.com", accountID: "codex-acct-1")
        try agActiveStore.writeActiveCredential(Self.makeTokenBytes(email: "shared@example.com", access: "ag-acc-1"))

        let store = AccountStore(
            baseURL: root.appending(path: "store", directoryHint: .isDirectory),
            activeHomeURL: codexHome,
            antigravityStore: agActiveStore
        )
        let desktop = CountingDesktop()
        let codexClient = FakeCodexClient()
        let agClient = FakeAntigravityClient(nextLoginEmail: "second@example.com")
        let switchService = SwitchService(desktop: desktop, store: store, codex: CredentialIdentity())
        let controller = AccountController(
            store: store,
            codex: codexClient,
            switchService: switchService,
            antigravity: agClient
        )

        await controller.start()
        #expect(controller.visibleError == nil)
        #expect(controller.codexAccounts.count == 1)
        #expect(controller.antigravityAccounts.count == 1)
        #expect(controller.activeAccountID == controller.codexAccounts[0].id)
        #expect(controller.activeAntigravityAccountID == controller.antigravityAccounts[0].id)

        // Add a second Antigravity account via browser login flow.
        controller.addAccount(provider: .antigravity)
        while controller.isAddingAccount {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.visibleError == nil)
        #expect(controller.antigravityAccounts.count == 2)
        let firstAG = controller.antigravityAccounts[0]
        let secondAG = controller.antigravityAccounts[1]
        #expect(controller.activeAntigravityAccountID == firstAG.id)

        // Refresh usage populates both Codex and Antigravity rows.
        controller.refreshWeeklyUsage()
        await controller.waitForWeeklyUsageRefresh()
        #expect(controller.usageStates[controller.codexAccounts[0].id]?.displayedUsage?.remainingPercent == 80)
        let agUsage = try #require(controller.usageStates[firstAG.id]?.displayedUsage)
        #expect(agUsage.primaryGroupName == "Gemini")
        #expect(agUsage.remainingPercent == 40)
        #expect(agUsage.secondaryGroups?.first?.name == "Claude")

        // Switch Antigravity account -> must NOT close/reopen Codex Desktop, must NOT touch Codex active ID.
        await controller.switchAccount(to: secondAG.id)
        #expect(controller.visibleError == nil)
        #expect(controller.activeAntigravityAccountID == secondAG.id)
        #expect(controller.activeAccountID == controller.codexAccounts[0].id)
        #expect(await desktop.closeCount == 0)
        #expect(await desktop.reopenCount == 0)

        let liveBytes = try #require(try agActiveStore.readActiveCredential())
        #expect(try AntigravityCredential.decode(liveBytes).email == "second@example.com")

        // Cross-provider reorder is ignored; same-provider reorder works.
        await controller.moveAccount(id: secondAG.id, to: controller.codexAccounts[0].id)
        #expect(controller.antigravityAccounts.map(\.id) == [firstAG.id, secondAG.id])
        await controller.moveAccount(id: secondAG.id, to: firstAG.id)
        #expect(controller.antigravityAccounts.map(\.id) == [secondAG.id, firstAG.id])

        // Removing active Antigravity account is rejected; removing inactive one succeeds.
        await controller.removeAccount(id: secondAG.id)
        #expect(controller.visibleError != nil)
        #expect(controller.antigravityAccounts.count == 2)
        controller.dismissError()

        await controller.removeAccount(id: firstAG.id)
        #expect(controller.visibleError == nil)
        #expect(controller.antigravityAccounts.count == 1)
        #expect(controller.antigravityAccounts[0].id == secondAG.id)
    }

    @Test func switchAntigravityRollsBackOnVerificationMismatch() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-rollback-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let activeStore = FailingVerifyAntigravityStore(
            initial: Self.makeTokenBytes(email: "first@example.com")
        )
        let store = AccountStore(
            baseURL: root.appending(path: "store", directoryHint: .isDirectory),
            activeHomeURL: root.appending(path: "codex-home", directoryHint: .isDirectory),
            antigravityStore: activeStore
        )

        _ = try await store.syncActiveAntigravityCredential()
        let firstID = try #require(try await store.loadRegistry().activeAntigravityAccountID)

        let secondID = UUID()
        let secondHome = try await store.createProfileDirectory(id: secondID)
        try Self.makeTokenBytes(email: "second@example.com")
            .write(to: secondHome.appending(path: AntigravityCredential.tokenFileName))
        try await store.addProfile(AccountProfile(
            id: secondID,
            provider: .antigravity,
            displayName: "second",
            email: "second@example.com",
            accountID: "second@example.com",
            createdAt: Date()
        ))

        let service = SwitchService(desktop: CountingDesktop(), store: store, codex: CredentialIdentity())
        do {
            try await service.switchAccount(to: secondID)
            Issue.record("Expected verification failure")
        } catch let error as OperationError {
            #expect(error.stage == .verifyTargetIdentity)
        }

        // Active credential must have been restored to first@example.com.
        let restored = try #require(try activeStore.readActiveCredential())
        #expect(try AntigravityCredential.decode(restored).email == "first@example.com")
        #expect(try await store.loadRegistry().activeAntigravityAccountID == firstID)
    }

    @Test @MainActor func hostSnapshotIncludesAntigravityState() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-host-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let agHome = root.appending(path: "ag-home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: agHome, withIntermediateDirectories: true)
        try Self.makeTokenBytes(email: "host-ag@example.com")
            .write(to: agHome.appending(path: AntigravityCredential.tokenFileName))

        let recorder = OutputRecorder()
        let host = Host(
            environment: [
                "CODEX_SWITCHER_DATA_HOME": root.appending(path: "data").path,
                "CODEX_HOME": root.appending(path: "codex").path,
                "ANTIGRAVITY_HOME": agHome.path,
            ],
            writeOutput: { data in recorder.append(data) }
        )
        host.accept(#"{"id":1,"command":"initialize"}"#)
        await host.waitForIdle()
        host.shutdown()

        let snapshots = recorder.lines().compactMap { line -> [String: Any]? in
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  (obj["kind"] as? String) == "snapshot" else { return nil }
            return obj["state"] as? [String: Any]
        }
        let state = try #require(snapshots.first)
        let activeAG = state["activeAntigravityAccountID"] as? String
        #expect(activeAG != nil)
        let accounts = try #require(state["accounts"] as? [[String: Any]])
        #expect(accounts.count == 1)
        let profile = try #require(accounts[0]["profile"] as? [String: Any])
        #expect(profile["provider"] as? String == "antigravity")
        #expect(profile["email"] as? String == "host-ag@example.com")
    }

    #if !os(Windows)
    @Test func clientLoginUsesIsolatedConsumerLoopbackFlow() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-login-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let fakeBinary = root.appending(path: "fake-antigravity")
        let profileHome = root.appending(path: "profile", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: profileHome, withIntermediateDirectories: true)

        let script = """
        #!/bin/sh
        set -eu
        if [ "$1" != "login" ]; then
          echo "unexpected command: $*" >&2
          exit 2
        fi
        if [ "${AGY_UNIFIED_LOGIN:-}" != "0" ]; then
          echo "expected AGY_UNIFIED_LOGIN=0" >&2
          exit 3
        fi
        if [ "${AGY_CLI_FORCE_FILE_TOKEN_STORAGE:-}" != "1" ]; then
          echo "expected AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1" >&2
          exit 4
        fi
        if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
          echo "SSH env should be stripped" >&2
          exit 5
        fi
        mkdir -p "$HOME/.gemini/antigravity-cli"
        cat <<'JSON' > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
        {"token":{"access_token":"acc-login","token_type":"Bearer","refresh_token":"ref-login","expiry":"2026-12-17T22:06:40+08:00"},"auth_method":"consumer","id_token_email":"oauth-user@example.com","writer_id":"w-login"}
        JSON
        """
        try Data(script.utf8).write(to: fakeBinary, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)

        let client = AntigravityClient(
            executableURL: fakeBinary,
            environment: [
                "PATH": "/usr/bin:/bin",
                "SSH_CONNECTION": "1.2.3.4 1234 5.6.7.8 22",
                "SSH_CLIENT": "1.2.3.4 1234 22",
                "SSH_TTY": "/dev/ttys001",
            ],
            loginTimeout: .seconds(10)
        )

        let identity = try await client.login(profileHome: profileHome)
        #expect(identity == AccountIdentity(provider: .antigravity, accountID: "oauth-user@example.com", email: "oauth-user@example.com"))

        let savedTokenURL = profileHome.appending(path: AntigravityCredential.tokenFileName)
        let savedBytes = try Data(contentsOf: savedTokenURL)
        #expect(try AntigravityCredential.decode(savedBytes).email == "oauth-user@example.com")
    }
    #endif

    @Test @MainActor func antigravitySwitchIsIsolatedFromBrokenCodexCredentialAndRegisterSurfacesErrors() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "agy-isolation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }

        let codexHome = root.appending(path: "codex-home", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        // Corrupt Codex auth.json; Antigravity switching must remain unaffected.
        try Data("not-json".utf8).write(to: codexHome.appending(path: "auth.json"))

        let agTokenFile = root.appending(path: "ag-active/antigravity-oauth-token")
        let agActiveStore = FileOnlyAntigravityCredentialStore(tokenFileURL: agTokenFile)
        try agActiveStore.writeActiveCredential(Self.makeTokenBytes(email: "first@example.com"))

        let store = AccountStore(
            baseURL: root.appending(path: "store", directoryHint: .isDirectory),
            activeHomeURL: codexHome,
            antigravityStore: agActiveStore
        )
        let controller = AccountController(
            store: store,
            codex: FakeCodexClient(),
            switchService: SwitchService(desktop: CountingDesktop(), store: store, codex: CredentialIdentity()),
            antigravity: FakeAntigravityClient(nextLoginEmail: "second@example.com")
        )

        _ = try await store.syncActiveAntigravityCredential()
        let secondID = UUID()
        let secondHome = try await store.createProfileDirectory(id: secondID)
        try Self.makeTokenBytes(email: "second@example.com")
            .write(to: secondHome.appending(path: AntigravityCredential.tokenFileName))
        try await store.addProfile(AccountProfile(
            id: secondID,
            provider: .antigravity,
            displayName: "second",
            email: "second@example.com",
            accountID: "second@example.com",
            createdAt: Date()
        ))

        await controller.start()
        controller.dismissError()

        // Switch to second Antigravity account despite broken Codex auth.json.
        await controller.switchAccount(to: secondID)
        #expect(controller.visibleError == nil)
        #expect(controller.activeAntigravityAccountID == secondID)

        // Corrupt Antigravity active credential and remove Codex auth.json:
        // registerCurrentAccount must surface the error instead of clearing visibleError.
        try FileManager.default.removeItem(at: codexHome.appending(path: "auth.json"))
        try agActiveStore.writeActiveCredential(Data("{bad".utf8))
        await controller.registerCurrentAccount()
        #expect(controller.visibleError != nil)
        #expect(controller.antigravityActiveIdentityConfirmed == false)
    }

    private func writeCodexAuth(to url: URL, email: String, accountID: String) throws {
        let header = Data(#"{"alg":"none","typ":"JWT"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let payloadJSON = #"{"email":"\#(email)","https://api.openai.com/auth":{"chatgpt_account_id":"\#(accountID)"}}"#
        let payload = Data(payloadJSON.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let jwt = "\(header).\(payload).sig"
        let authJSON = #"{"tokens":{"id_token":"\#(jwt)","access_token":"\#(jwt)","account_id":"\#(accountID)"}}"#
        try Data(authJSON.utf8).write(to: url, options: .atomic)
    }
}

private actor CountingDesktop: DesktopControlling {
    var closeCount = 0
    var reopenCount = 0
    func closeDesktop() async throws { closeCount += 1 }
    func reopenDesktop() async throws { reopenCount += 1 }
}

private struct FakeCodexClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        guard let identity = try CredentialIdentity.read(from: profileHome) else {
            throw CodexClientError.identityUnavailable
        }
        return identity
    }
    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        WeeklyUsage(remainingPercent: 80, resetsAt: Date().addingTimeInterval(86_400))
    }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        .nothingToReset
    }
    func login(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.loginFailed("unused")
    }
}

private struct FakeAntigravityClient: AntigravityAccountClient {
    let nextLoginEmail: String
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        let data = try Data(contentsOf: profileHome.appending(path: AntigravityCredential.tokenFileName))
        return try AntigravityCredential.decode(data).identity
    }
    func readWeeklyUsage(profileHome: URL, expectedEmail: String?) async throws -> WeeklyUsage {
        WeeklyUsage(
            remainingPercent: 40,
            resetsAt: Date().addingTimeInterval(172_800),
            fiveHourRemainingPercent: 75,
            fiveHourResetsAt: Date().addingTimeInterval(7_200),
            primaryGroupName: "Gemini",
            secondaryGroups: [
                UsageGroup(
                    name: "Claude",
                    remainingPercent: 90,
                    resetsAt: Date().addingTimeInterval(86_400),
                    fiveHourRemainingPercent: 95,
                    fiveHourResetsAt: Date().addingTimeInterval(3_600)
                ),
            ]
        )
    }
    func login(profileHome: URL) async throws -> AccountIdentity {
        let json = """
        {"token":{"access_token":"acc-new","token_type":"Bearer","refresh_token":"ref-new","expiry":"2026-12-17T22:06:40+08:00"},"auth_method":"consumer","id_token_email":"\(nextLoginEmail)","writer_id":"w-new"}
        """
        let data = Data(json.utf8)
        try data.write(to: profileHome.appending(path: AntigravityCredential.tokenFileName), options: .atomic)
        return try AntigravityCredential.decode(data).identity
    }
}

private final class FailingVerifyAntigravityStore: AntigravityActiveCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Data?
    private var writes = 0

    init(initial: Data) {
        self.current = initial
    }

    func readActiveCredential() throws -> Data? {
        lock.withLock {
            // On the read right after the first target write, return a mismatched email to trigger rollback.
            if writes == 1 {
                return Data(#"{"token":{"refresh_token":"r"},"id_token_email":"wrong@example.com"}"#.utf8)
            }
            return current
        }
    }

    func writeActiveCredential(_ bytes: Data) throws {
        lock.withLock {
            writes += 1
            current = bytes
        }
    }

    func clearActiveCredential() throws {
        lock.withLock { current = nil }
    }
}

private final class OutputRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    func append(_ data: Data) { lock.withLock { buffer.append(data) } }
    func lines() -> [String] {
        lock.withLock {
            String(decoding: buffer, as: UTF8.self)
                .split(separator: "\n")
                .map(String.init)
        }
    }
}
