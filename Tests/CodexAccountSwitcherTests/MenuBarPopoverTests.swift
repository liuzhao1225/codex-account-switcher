import AppKit
import SwiftUI
import Testing
import SwitcherCore
@testable import CodexAccountSwitcher

@MainActor
struct MenuBarPopoverTests {
    @Test(arguments: [false, true], [false, true])
    func warningsNameOnlyUnconfirmedProviders(codexMissing: Bool, antigravityMissing: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "popover-identities-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "home"))
        for provider in AccountProvider.allCases {
            guard provider == .codex ? codexMissing : antigravityMissing else { continue }
            let profile = AccountProfile(id: UUID(), provider: provider, displayName: "User",
                                         email: "me@example.test", accountID: "me@example.test", createdAt: Date())
            let home = try await store.createProfileDirectory(id: profile.id)
            let file = provider == .codex ? "auth.json" : AntigravityCredential.tokenFileName
            try Data("fixture".utf8).write(to: home.appending(path: file))
            try await store.addProfile(profile)
        }
        let model = AppModel(store: store, codex: LayoutClient(), switchService: LayoutSwitch())
        await model.start()
        await model.setLanguage(.simplifiedChinese)
        let view = MenuBarPopover(model: model, updater: AppUpdater())
        var expected: [String] = []
        if codexMissing { expected.append("无法确认当前 Codex 账号") }
        if antigravityMissing { expected.append("无法确认当前 Antigravity 账号") }
        #expect(view.identityWarnings == expected)
    }

    @Test(arguments: [false, true])
    func accountHeightIsIndependentOfPreviousPageAndCappedAtThreeRows(
        expandedUsage: Bool
    ) async throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "popover-layout-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        var heights: [Int: CGFloat] = [:]
        var manageHeights: [Int: CGFloat] = [:]
        for count in [0, 1, 3, 4, 6, 7] {
            let model = try await makeModel(root: root.appending(path: "\(count)"), accountCount: count)
            await model.setShowsFiveHourUsage(expandedUsage)
            let updater = AppUpdater()
            let host = NSHostingController(rootView: MenuBarPopover(
                model: model, updater: updater
            ))
            let maximumSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
            let manageHost = NSHostingController(rootView: ManageAccountsView(model: model, onBack: {}).frame(width: 400))
            let manageSize = manageHost.sizeThatFits(in: maximumSize)
            manageHeights[count] = manageSize.height
            let settingsSize = NSHostingController(rootView: SettingsView(model: model, updater: updater, onBack: {}))
                .sizeThatFits(in: maximumSize)

            let firstSize = host.sizeThatFits(in: NSSize(width: 400, height: 0))
            heights[count] = firstSize.height
            for proposal in [manageSize, settingsSize, maximumSize] {
                let size = host.sizeThatFits(in: proposal)
                #expect(abs(size.height - firstSize.height) < 1)
                #expect(size.width == 400)
            }
        }
        let empty = try #require(heights[0])
        let one = try #require(heights[1])
        let three = try #require(heights[3])
        #expect(one > empty)
        #expect(three > one)
        #expect(heights[4] == three)
        #expect(heights[7] == three)
        // ManageAccountsView also caps its list height at 6 rows instead of overflowing off-screen.
        #expect(manageHeights[7] == manageHeights[6])
    }

    @Test func choosingMoreRowsGrowsTheViewportAndCapsOverflow() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "popover-rows-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let large = try await makeModel(root: root.appending(path: "large"), accountCount: 6)
        let five = try await makeModel(root: root.appending(path: "five"), accountCount: 5)
        let offer = NSSize(width: 400, height: 0)
        func height(_ model: AppModel) -> CGFloat {
            NSHostingController(rootView: MenuBarPopover(
                model: model, updater: AppUpdater()
            )).sizeThatFits(in: offer).height
        }
        let originalHeight = height(large)
        await large.setPopoverAccountRows(.five)
        await five.setPopoverAccountRows(.five)
        #expect(height(large) > originalHeight)
        #expect(abs(height(large) - height(five)) < 1)
        let reopened = AccountStore(baseURL: root.appending(path: "large/store"), activeHomeURL: root.appending(path: "large/home"))
        #expect(try await reopened.loadSettings().popoverAccountRows == .five)
    }

    @Test func mixedWeeklyOnlyAndDualWindowRowsSizeStablyWhenExpanded() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "popover-mixed-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "home"))
        let entries: [(String, Int?)] = [("pro@example.test", nil), ("plus@example.test", 82)]
        for (index, entry) in entries.enumerated() {
            let profile = AccountProfile(id: UUID(), displayName: "Account \(index)",
                                         email: entry.0, accountID: "account-\(index)", createdAt: Date())
            let home = try await store.createProfileDirectory(id: profile.id)
            try Data("fixture".utf8).write(to: home.appending(path: "auth.json"))
            try await store.addProfile(profile)
            try await store.cacheWeeklyUsage(
                WeeklyUsage(
                    remainingPercent: 95 - index * 20,
                    resetsAt: Date().addingTimeInterval(86_400),
                    fiveHourRemainingPercent: entry.1,
                    fiveHourResetsAt: entry.1 == nil ? nil : Date().addingTimeInterval(3_600)
                ),
                profileID: profile.id
            )
        }
        let model = AppModel(store: store, codex: LayoutClient(), switchService: LayoutSwitch())
        await model.start()
        let compactSize = NSHostingController(rootView: MenuBarPopover(model: model, updater: AppUpdater()))
            .sizeThatFits(in: NSSize(width: 400, height: 0))
        await model.setShowsFiveHourUsage(true)
        let expandedSize = NSHostingController(rootView: MenuBarPopover(model: model, updater: AppUpdater()))
            .sizeThatFits(in: NSSize(width: 400, height: 0))
        #expect(compactSize.width == 400 && expandedSize.width == 400)
        #expect(expandedSize.height > compactSize.height)
    }

    @Test func groupedCodexAndAntigravityAccountsSizeStablyInCompactAndExpandedModes() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "popover-grouped-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "home"))

        let codexProfile = AccountProfile(
            id: UUID(), provider: .codex, displayName: "Codex User",
            email: "user@example.test", accountID: "codex-1", createdAt: Date()
        )
        let codexHome = try await store.createProfileDirectory(id: codexProfile.id)
        try Data("fixture".utf8).write(to: codexHome.appending(path: "auth.json"))
        try await store.addProfile(codexProfile)
        try await store.cacheWeeklyUsage(
            WeeklyUsage(remainingPercent: 80, resetsAt: Date().addingTimeInterval(86_400),
                        fiveHourRemainingPercent: 90, fiveHourResetsAt: Date().addingTimeInterval(3_600)),
            profileID: codexProfile.id
        )

        let agProfile = AccountProfile(
            id: UUID(), provider: .antigravity, displayName: "AG User",
            email: "user@example.test", accountID: "user@example.test", createdAt: Date()
        )
        let agHome = try await store.createProfileDirectory(id: agProfile.id)
        try Data(#"{"token":{"refresh_token":"r"},"id_token_email":"user@example.test"}"#.utf8)
            .write(to: agHome.appending(path: AntigravityCredential.tokenFileName))
        try await store.addProfile(agProfile)
        try await store.cacheWeeklyUsage(
            WeeklyUsage(
                remainingPercent: 25,
                resetsAt: Date().addingTimeInterval(172_800),
                fiveHourRemainingPercent: 67,
                fiveHourResetsAt: Date().addingTimeInterval(7_200),
                primaryGroupName: "Gemini",
                secondaryGroups: [
                    UsageGroup(
                        name: "Claude",
                        remainingPercent: 82,
                        resetsAt: Date().addingTimeInterval(86_400),
                        fiveHourRemainingPercent: 80,
                        fiveHourResetsAt: Date().addingTimeInterval(3_600)
                    ),
                ]
            ),
            profileID: agProfile.id
        )

        let model = AppModel(store: store, codex: LayoutClient(), switchService: LayoutSwitch())
        await model.start()
        #expect(model.codexAccounts.count == 1)
        #expect(model.antigravityAccounts.count == 1)

        let compact = NSHostingController(rootView: MenuBarPopover(model: model, updater: AppUpdater()))
            .sizeThatFits(in: NSSize(width: 400, height: 0))
        await model.setShowsFiveHourUsage(true)
        let expanded = NSHostingController(rootView: MenuBarPopover(model: model, updater: AppUpdater()))
            .sizeThatFits(in: NSSize(width: 400, height: 0))
        let manage = NSHostingController(rootView: ManageAccountsView(model: model, onBack: {}).frame(width: 400))
            .sizeThatFits(in: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))

        #expect(compact.width == 400 && expanded.width == 400 && manage.width == 400)
        #expect(expanded.height > compact.height)
    }

    @Test(arguments: [true, false])
    func antigravityRowsWithoutResetTimeSizeStablyInCompactAndExpandedModes(allMissingReset: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "popover-ag-no-reset-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "home"))

        let agProfile = AccountProfile(
            id: UUID(), provider: .antigravity, displayName: "AG Full",
            email: "full@example.test", accountID: "full@example.test", createdAt: Date()
        )
        let agHome = try await store.createProfileDirectory(id: agProfile.id)
        try Data(#"{"token":{"refresh_token":"r"},"id_token_email":"full@example.test"}"#.utf8)
            .write(to: agHome.appending(path: AntigravityCredential.tokenFileName))
        try await store.addProfile(agProfile)
        try await store.cacheWeeklyUsage(
            WeeklyUsage(
                remainingPercent: allMissingReset ? 100 : 42,
                resetsAt: allMissingReset ? nil : Date().addingTimeInterval(172_800),
                fiveHourRemainingPercent: allMissingReset ? 100 : 75,
                fiveHourResetsAt: allMissingReset ? nil : Date().addingTimeInterval(7_200),
                primaryGroupName: "Gemini",
                secondaryGroups: [
                    UsageGroup(
                        name: "Claude",
                        remainingPercent: 100,
                        resetsAt: nil,
                        fiveHourRemainingPercent: 100,
                        fiveHourResetsAt: nil
                    ),
                ]
            ),
            profileID: agProfile.id
        )

        let model = AppModel(store: store, codex: LayoutClient(), switchService: LayoutSwitch())
        await model.start()
        let compact = NSHostingController(rootView: MenuBarPopover(model: model, updater: AppUpdater()))
            .sizeThatFits(in: NSSize(width: 400, height: 0))
        await model.setShowsFiveHourUsage(true)
        let expanded = NSHostingController(rootView: MenuBarPopover(model: model, updater: AppUpdater()))
            .sizeThatFits(in: NSSize(width: 400, height: 0))

        #expect(compact.width == 400 && expanded.width == 400)
        #expect(compact.height > 0 && expanded.height > compact.height)
    }

    private func makeModel(root: URL, accountCount: Int) async throws -> AppModel {
        let store = AccountStore(baseURL: root.appending(path: "store"), activeHomeURL: root.appending(path: "home"))
        for index in 0..<accountCount {
            let profile = AccountProfile(id: UUID(), displayName: "Account \(index)",
                                         email: "account\(index)@example.test", accountID: "account-\(index)",
                                         createdAt: Date())
            let home = try await store.createProfileDirectory(id: profile.id)
            try Data("fixture".utf8).write(to: home.appending(path: "auth.json"))
            try await store.addProfile(profile)
            try await store.cacheWeeklyUsage(
                WeeklyUsage(remainingPercent: 72, resetsAt: Date().addingTimeInterval(86_400),
                            fiveHourRemainingPercent: 85, fiveHourResetsAt: Date().addingTimeInterval(3_600)),
                profileID: profile.id
            )
        }
        let model = AppModel(store: store, codex: LayoutClient(), switchService: LayoutSwitch())
        await model.start()
        #expect(model.accounts.count == accountCount)
        #expect(model.visibleError == nil)
        return model
    }
}

private struct LayoutClient: AccountClient {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.loginFailed("Layout test must not read an identity")
    }
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        throw CodexClientError.remoteError(code: nil, message: "Unexpected reset consumption in this fixture.")
    }
    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        throw CodexClientError.loginFailed("Layout test must not request usage")
    }
    func login(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.loginFailed("Layout test must not log in")
    }
}

private struct LayoutSwitch: SwitchServicing {
    func switchAccount(to targetID: UUID) async throws {
        throw CodexClientError.loginFailed("Layout test must not switch accounts")
    }
}
