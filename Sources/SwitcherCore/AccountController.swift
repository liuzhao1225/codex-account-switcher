import Foundation

private enum UsageRefreshResult: Sendable {
    case success(UUID, WeeklyUsage)
    case failure(UUID, String)
}

@MainActor
open class AccountController {
    public var onWillChange: (@MainActor () -> Void)?
    public var onChange: (@MainActor () -> Void)?
    public var onLowUsage: (@MainActor (_ title: String, _ message: String) -> Void)?

    private var batchDepth = 0
    private var didSendWillChangeInBatch = false
    private var hasChangedInBatch = false

    public private(set) var accounts: [AccountProfile] = [] {
        willSet { if newValue != accounts { prepareForMutation() } }
        didSet { if accounts != oldValue { finishMutation() } }
    }
    public private(set) var activeAccountID: UUID? {
        willSet { if newValue != activeAccountID { prepareForMutation() } }
        didSet { if activeAccountID != oldValue { finishMutation() } }
    }
    public private(set) var activeAntigravityAccountID: UUID? {
        willSet { if newValue != activeAntigravityAccountID { prepareForMutation() } }
        didSet { if activeAntigravityAccountID != oldValue { finishMutation() } }
    }
    public private(set) var addingProvider: AccountProvider? {
        willSet { if newValue != addingProvider { prepareForMutation() } }
        didSet { if addingProvider != oldValue { finishMutation() } }
    }
    public private(set) var usageStates: [UUID: UsageViewState] = [:] {
        willSet { if newValue != usageStates { prepareForMutation() } }
        didSet { if usageStates != oldValue { finishMutation() } }
    }
    public private(set) var subscriptionStates: [UUID: LiveSubscriptionState] = [:] {
        willSet { if newValue != subscriptionStates { prepareForMutation() } }
        didSet { if subscriptionStates != oldValue { finishMutation() } }
    }
    public private(set) var subscriptionSnapshots: [UUID: SubscriptionSnapshot] = [:] {
        willSet { if newValue != subscriptionSnapshots { prepareForMutation() } }
        didSet { if subscriptionSnapshots != oldValue { finishMutation() } }
    }
    public private(set) var settings: AppSettings = .default {
        willSet { if newValue != settings { prepareForMutation() } }
        didSet { if settings != oldValue { finishMutation() } }
    }
    public private(set) var isMutating = false {
        willSet { if newValue != isMutating { prepareForMutation() } }
        didSet { if isMutating != oldValue { finishMutation() } }
    }
    public private(set) var isAddingAccount = false {
        willSet { if newValue != isAddingAccount { prepareForMutation() } }
        didSet { if isAddingAccount != oldValue { finishMutation() } }
    }
    public var visibleError: OperationError? {
        willSet { if newValue != visibleError { prepareForMutation() } }
        didSet { if visibleError != oldValue { finishMutation() } }
    }
    public private(set) var activeIdentityConfirmed = true {
        willSet { if newValue != activeIdentityConfirmed { prepareForMutation() } }
        didSet { if activeIdentityConfirmed != oldValue { finishMutation() } }
    }
    /// Saved accounts whose access token belongs to a different workspace than their label.
    /// They are not polled, renewed or activated until the workspace is chosen again in Codex.
    public private(set) var revertedWorkspaceAccountIDs: Set<UUID> = [] {
        willSet { if newValue != revertedWorkspaceAccountIDs { prepareForMutation() } }
        didSet { if revertedWorkspaceAccountIDs != oldValue { finishMutation() } }
    }
    public private(set) var antigravityActiveIdentityConfirmed = true {
        willSet { if newValue != antigravityActiveIdentityConfirmed { prepareForMutation() } }
        didSet { if antigravityActiveIdentityConfirmed != oldValue { finishMutation() } }
    }

    private let store: AccountStore
    private let codex: any AccountClient
    private let antigravity: any AntigravityAccountClient
    private let subscriptionClient: (any SubscriptionClient)?
    private let switchService: any SwitchServicing
    private var subscriptionAuthAttempts: [UUID: Date] = [:]
    private var hasStarted = false
    private var startTask: Task<Void, Never>?
    private var usageRefreshTask: Task<Void, Never>?
    private var subscriptionRefreshTask: Task<Void, Never>?
    private var usageTeardownTask: Task<Void, Never>?
    private var backgroundPollTask: Task<Void, Never>?
    private var backgroundPollGeneration = UUID()
    private var isBackgroundUsageRefreshEnabled = false
    private var addAccountTask: Task<Void, Never>?
    private var settingsSaveTail: Task<Void, Never>?
    private var autoReset: AutoReset?
    private var resetExpiryTask: Task<Void, Never>?
    private var hasPendingResetCheck = false

    public var resetExpiryLogURL: URL { store.resetExpiryLogURL }

    public init(
        store: AccountStore,
        codex: any AccountClient,
        switchService: any SwitchServicing,
        subscriptionClient: (any SubscriptionClient)? = nil,
        antigravity: any AntigravityAccountClient = AntigravityClient()
    ) {
        self.store = store
        self.codex = codex
        self.switchService = switchService
        self.subscriptionClient = subscriptionClient
        self.antigravity = antigravity
    }

    public var codexAccounts: [AccountProfile] {
        accounts.filter { $0.provider == .codex }
    }

    public var antigravityAccounts: [AccountProfile] {
        accounts.filter { $0.provider == .antigravity }
    }

    public func activeAccountID(for provider: AccountProvider) -> UUID? {
        switch provider {
        case .codex: activeAccountID
        case .antigravity: activeAntigravityAccountID
        }
    }

    public func isActive(_ account: AccountProfile) -> Bool {
        activeAccountID(for: account.provider) == account.id
    }

    private func prepareForMutation() {
        if batchDepth == 0 {
            onWillChange?()
        } else if !didSendWillChangeInBatch {
            didSendWillChangeInBatch = true
            onWillChange?()
        }
    }

    private func finishMutation() {
        if batchDepth == 0 {
            onChange?()
        } else {
            hasChangedInBatch = true
        }
    }

    private func withBatchedUpdates<T>(_ body: () throws -> T) rethrows -> T {
        batchDepth += 1
        defer {
            batchDepth -= 1
            if batchDepth == 0 {
                let changed = hasChangedInBatch
                didSendWillChangeInBatch = false
                hasChangedInBatch = false
                if changed { onChange?() }
            }
        }
        return try body()
    }

    public func text(_ key: String) -> String {
        L10n.string(key, language: settings.language)
    }

    public func format(_ key: String, _ argument: String) -> String {
        String(format: text(key), argument)
    }

    public var activeRemainingPercent: Int? {
        activeQuotaReading?.percent
    }

    public var activeUsageWindow: StatusBarUsageWindow? {
        activeQuotaReading?.window
    }

    private var activeQuotaReading: (window: StatusBarUsageWindow, percent: Int)? {
        if let activeAccountID, let usage = usageStates[activeAccountID]?.displayedUsage {
            return quotaReading(for: usage)
        }
        if let activeAntigravityAccountID, let usage = usageStates[activeAntigravityAccountID]?.displayedUsage {
            return quotaReading(for: usage)
        }
        return nil
    }

    private func quotaReading(for usage: WeeklyUsage) -> (window: StatusBarUsageWindow, percent: Int) {
        if settings.statusBarUsageWindow == .fiveHour, let percent = usage.fiveHourRemainingPercent {
            return (.fiveHour, percent)
        }
        return (.weekly, usage.remainingPercent)
    }

    private func notifyIfLowUsage(for account: AccountProfile, previous: WeeklyUsage?) {
        guard !Task.isCancelled, isActive(account),
              let threshold = settings.lowUsageThreshold,
              let previous, let current = usageStates[account.id]?.displayedUsage else { return }
        let now = quotaReading(for: current)
        let previousPercent: Int? = switch now.window {
        case .fiveHour: previous.fiveHourRemainingPercent
        case .weekly: previous.remainingPercent
        }
        guard let previousPercent, previousPercent > threshold, now.percent <= threshold else { return }

        let window = text(now.window == .fiveHour ? "five_hour" : "weekly")
        let titleKey = account.provider == .antigravity ? "low_usage_antigravity_title" : "low_usage_title"
        onLowUsage?(
            text(titleKey),
            String(format: text("low_usage_message"), account.preferredTitle, "\(now.percent)%", window)
        )
    }

    public func start() async {
        if let startTask {
            await startTask.value
            return
        }
        guard !hasStarted else { return }
        hasStarted = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performStart()
        }
        startTask = task
        await task.value
        startTask = nil
    }

    private func performStart() async {
        isMutating = true
        defer { isMutating = false }
        do {
            let loadedSettings = try await store.loadSettings()
            let loadedRegistry = try await store.loadRegistry()
            withBatchedUpdates {
                settings = loadedSettings
                apply(loadedRegistry)
            }
            try await syncActiveIdentity()
            await refreshSubscriptionSnapshots()
            do {
                let cache = try await store.loadUsageCache()
                let cachedSubs = subscriptionClient != nil ? try await store.loadLiveSubscriptions() : [:]
                withBatchedUpdates {
                    apply(cache)
                    for (id, value) in cachedSubs {
                        subscriptionStates[id] = .cached(value)
                    }
                }
            } catch {
                reportError(error)
            }
            if settings.autoResetEnabled {
                try await beginAutoReset(event: "resumed")
            }
        } catch {
            reportError(error)
        }
    }

    public func refreshWeeklyUsage() {
        guard !isMutating, usageRefreshTask == nil else { return }
        hasPendingResetCheck = false
        let teardown = usageTeardownTask
        usageRefreshTask = Task { [weak self] in
            guard let self else { return }
            await teardown?.value
            guard !Task.isCancelled else { self.usageRefreshTask = nil; return }
            await self.cancelLiveSubscriptionRefresh()
            await self.performWeeklyUsageRefresh()
            self.usageRefreshTask = nil
            self.completeRefreshCycle()
        }
    }

    public func waitForWeeklyUsageRefresh() async {
        await usageRefreshTask?.value
        await subscriptionRefreshTask?.value
        await usageTeardownTask?.value
    }

    private func refreshSubscriptionSnapshots() async {
        subscriptionSnapshots = await store.readSubscriptionSnapshots(
            for: accounts,
            activeAccountID: activeAccountID
        )
    }

    public func startBackgroundUsageRefresh(every interval: Duration = .seconds(300)) async {
        let generation = UUID()
        backgroundPollGeneration = generation
        isBackgroundUsageRefreshEnabled = true
        backgroundPollTask?.cancel()
        backgroundPollTask = nil
        await start()
        guard !Task.isCancelled, isBackgroundUsageRefreshEnabled, backgroundPollGeneration == generation else { return }
        refreshWeeklyUsage()
        backgroundPollTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self,
                      self.isBackgroundUsageRefreshEnabled,
                      self.backgroundPollGeneration == generation else { return }
                self.refreshWeeklyUsage()
            }
        }
    }

    public func stopBackgroundUsageRefresh() {
        isBackgroundUsageRefreshEnabled = false
        backgroundPollGeneration = UUID()
        hasPendingResetCheck = false
        backgroundPollTask?.cancel()
        backgroundPollTask = nil
        resetExpiryTask?.cancel()
        resetExpiryTask = nil
        subscriptionRefreshTask?.cancel()
        let usage = usageRefreshTask
        let subscription = subscriptionRefreshTask
        let previous = usageTeardownTask
        usage?.cancel()
        usageTeardownTask = Task { [weak self, codex] in
            await previous?.value
            await subscription?.value
            await usage?.value
            do { try await codex.stopUsageSessions() }
            catch { self?.reportError(error) }
        }
    }

    private func performWeeklyUsageRefresh() async {
        guard !Task.isCancelled else { return }
        do {
            try await syncActiveIdentity()
        } catch {
            reportError(error)
            for account in codexAccounts {
                await observeResetExpiry(profile: account, usage: nil, error: error.localizedDescription)
            }
            return
        }
        guard !Task.isCancelled else { return }
        if subscriptionClient == nil {
            await refreshSubscriptionSnapshots()
        }
        let currentAccounts = accounts
        let homes = await store.profileHomes(for: currentAccounts.map(\.id))
        // Polling a reverted login would report another workspace's usage, and renewing it
        // could rotate the refresh token it shares with a different saved account.
        let revertedIDs = await store.revertedWorkspaceProfileIDs(for: codexAccounts)
        if revertedIDs != revertedWorkspaceAccountIDs { revertedWorkspaceAccountIDs = revertedIDs }
        if !revertedIDs.isEmpty {
            let message = AccountStoreError.workspaceRevertedProfile.localizedDescription
            var updated = usageStates
            for id in revertedIDs { updated[id] = .unavailable(message) }
            usageStates = updated
            do { try await store.removeCachedUsage(for: revertedIDs) }
            catch { reportError(error) }
            // Record due reset checkpoints as unread, or they stay due and re-trigger refreshes.
            for account in currentAccounts where revertedIDs.contains(account.id) {
                _ = await observeResetExpiry(profile: account, usage: nil, error: message)
            }
        }
        var cacheEntries: [UsageCacheEntry] = []
        cacheEntries.reserveCapacity(currentAccounts.count)
        // Accounts holding one refresh token are read one at a time, sharing a renewal before
        // the next read, so two of them never renew the same token at once.
        let polled = currentAccounts.filter { $0.provider == .codex && !revertedIDs.contains($0.id) }
        let groups = await store.refreshTokenGroups(for: polled)
        await withTaskGroup(of: [UsageRefreshResult].self) { group in
            for account in currentAccounts where account.provider == .antigravity {
                guard let home = homes[account.id] else { continue }
                let expectedEmail = account.email
                group.addTask { [antigravity] in
                    do {
                        try Task.checkCancellation()
                        let usage = try await antigravity.readWeeklyUsage(profileHome: home, expectedEmail: expectedEmail)
                        return [.success(account.id, usage)]
                    } catch {
                        return [.failure(account.id, error.localizedDescription)]
                    }
                }
            }
            for members in groups {
                let reads = members.compactMap { id -> (id: UUID, home: URL, accountID: String?)? in
                    guard let home = homes[id], let account = polled.first(where: { $0.id == id }) else { return nil }
                    return (id, home, account.accountID)
                }
                guard !reads.isEmpty else { continue }
                group.addTask { [codex, store] in
                    var results: [UsageRefreshResult] = []
                    for (index, read) in reads.enumerated() {
                        if index > 0 {
                            try? await store.shareRenewedRefreshTokens(beforeUpdatingProfile: { home in
                                try await codex.stopUsageSession(profileHome: home)
                            })
                        }
                        do {
                            try Task.checkCancellation()
                            results.append(.success(
                                read.id,
                                try await codex.readWeeklyUsage(profileHome: read.home, expectedAccountID: read.accountID)
                            ))
                        } catch {
                            results.append(.failure(read.id, error.localizedDescription))
                        }
                    }
                    return results
                }
            }
            for await batch in group {
                for result in batch where !Task.isCancelled {
                    switch result {
                    case let .success(id, usage):
                        guard let account = accounts.first(where: { $0.id == id }) else { continue }
                        let previous = usageStates[id]?.displayedUsage
                        usageStates[id] = .loaded(usage)
                        let finalUsage: WeeklyUsage
                        if account.provider == .codex {
                            finalUsage = await observeResetExpiry(profile: account, usage: usage, error: nil) ?? usage
                        } else {
                            finalUsage = usage
                        }
                        cacheEntries.append(UsageCacheEntry(profileID: id, usage: finalUsage, fetchedAt: Date()))
                        notifyIfLowUsage(for: account, previous: previous)
                    case let .failure(id, message):
                        guard let account = accounts.first(where: { $0.id == id }) else { continue }
                        if account.provider == .codex {
                            _ = await observeResetExpiry(profile: account, usage: nil, error: message)
                        }
                        if let cached = usageStates[id]?.displayedUsage {
                            usageStates[id] = .stale(cached, message)
                        } else {
                            usageStates[id] = .unavailable(message)
                        }
                    }
                }
            }
        }
        // Usage reads and reset-credit calls may have renewed logins.
        await shareRenewedRefreshTokens()
        if !Task.isCancelled, !cacheEntries.isEmpty {
            do { try await store.cacheWeeklyUsage(cacheEntries) }
            catch { reportError(error) }
        }
        guard !Task.isCancelled, let subscriptionClient else { return }
        subscriptionRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshLiveSubscriptions(using: subscriptionClient)
            self.subscriptionRefreshTask = nil
        }
    }

    private enum SubscriptionFetchOutcome: Sendable {
        case loaded(AccountProfile, LiveSubscription)
        case unauthenticated(AccountProfile)
        case cancelled
        case failed(AccountProfile, any Error)
    }

    private func refreshLiveSubscriptions(using client: any SubscriptionClient) async {
        // Renewing a reverted login would force a refresh of a shared token.
        let currentAccounts = codexAccounts.filter { !revertedWorkspaceAccountIDs.contains($0.id) }
        guard !currentAccounts.isEmpty, !Task.isCancelled else { return }
        let useParsed = client is LiveSubscriptionClient
        let (prepared, snapshots) = await store.prepareSubscriptionCredentials(
            for: currentAccounts,
            activeAccountID: activeAccountID,
            useParsed: useParsed
        )
        guard !Task.isCancelled else { return }
        let liveIDs = Set(accounts.map(\.id))
        var mergedSnapshots = subscriptionSnapshots.filter { liveIDs.contains($0.key) }
        for account in currentAccounts where liveIDs.contains(account.id) {
            mergedSnapshots[account.id] = snapshots[account.id]
        }
        subscriptionSnapshots = mergedSnapshots

        var initialOutcomes: [SubscriptionFetchOutcome] = []
        initialOutcomes.reserveCapacity(currentAccounts.count)
        await withTaskGroup(of: SubscriptionFetchOutcome.self) { group in
            for account in currentAccounts {
                let credential = prepared[account.id]
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        let value = try await Self.fetchSubscription(
                            account: account,
                            credential: credential,
                            using: client
                        )
                        try Task.checkCancellation()
                        return .loaded(account, value)
                    } catch is CancellationError {
                        return .cancelled
                    } catch LiveSubscriptionError.unauthenticated {
                        return .unauthenticated(account)
                    } catch {
                        return Task.isCancelled ? .cancelled : .failed(account, error)
                    }
                }
            }
            for await outcome in group {
                if case .cancelled = outcome { continue }
                initialOutcomes.append(outcome)
            }
        }
        guard !Task.isCancelled else { return }

        var finalOutcomes: [SubscriptionFetchOutcome] = []
        finalOutcomes.reserveCapacity(initialOutcomes.count)
        var renewedSnapshots: [UUID: SubscriptionSnapshot?] = [:]
        for outcome in initialOutcomes {
            guard !Task.isCancelled else { return }
            switch outcome {
            case let .unauthenticated(account):
                do {
                    let renewed = try await renewInactiveSubscription(account, using: client)
                    renewedSnapshots[account.id] = await store.readSubscriptionSnapshot(
                        profile: account,
                        isActive: activeAccountID == account.id
                    )
                    finalOutcomes.append(.loaded(account, renewed))
                } catch is CancellationError {
                    return
                } catch {
                    finalOutcomes.append(.failed(account, error))
                }
            default:
                finalOutcomes.append(outcome)
            }
        }
        guard !Task.isCancelled else { return }

        let validAccountIDs = Dictionary(accounts.map { ($0.id, $0.accountID) }, uniquingKeysWith: { first, _ in first })
        var updatedStates = subscriptionStates
        var cacheUpdates: [(profile: AccountProfile, value: LiveSubscription)] = []
        cacheUpdates.reserveCapacity(finalOutcomes.count)
        let fallbackMessage = text("subscription_refresh_failed")

        for outcome in finalOutcomes {
            switch outcome {
            case let .loaded(account, value):
                guard let currentAccountID = validAccountIDs[account.id],
                      currentAccountID == account.accountID else { continue }
                updatedStates[account.id] = .loaded(value)
                cacheUpdates.append((profile: account, value: value))
            case let .failed(account, error):
                guard validAccountIDs.keys.contains(account.id) else { continue }
                let message = error is LiveSubscriptionError ? error.localizedDescription : fallbackMessage
                if let value = updatedStates[account.id]?.displayedSubscription {
                    updatedStates[account.id] = .stale(value, message)
                } else {
                    updatedStates[account.id] = .unavailable(message)
                }
            case .unauthenticated, .cancelled:
                break
            }
        }
        withBatchedUpdates {
            if !renewedSnapshots.isEmpty {
                var updatedSnapshots = subscriptionSnapshots.filter { validAccountIDs.keys.contains($0.key) }
                for (id, snapshot) in renewedSnapshots where validAccountIDs.keys.contains(id) {
                    updatedSnapshots[id] = snapshot
                }
                subscriptionSnapshots = updatedSnapshots
            }
            subscriptionStates = updatedStates
        }
        if !cacheUpdates.isEmpty {
            do { try await store.cacheLiveSubscriptions(cacheUpdates) }
            catch { reportError(error) }
        }
    }

    private static func fetchSubscription(
        account: AccountProfile,
        credential: AccountStore.PreparedSubscriptionCredential?,
        using client: any SubscriptionClient
    ) async throws -> LiveSubscription {
        switch credential {
        case let .parsed(parsed):
            guard let liveClient = client as? LiveSubscriptionClient else {
                throw LiveSubscriptionError.invalidCredential
            }
            return try await liveClient.readSubscription(
                parsed: parsed,
                expectedAccountID: account.accountID,
                expectedEmail: account.email
            )
        case let .raw(bytes):
            return try await client.readSubscription(
                credential: bytes,
                expectedAccountID: account.accountID,
                expectedEmail: account.email
            )
        case let .failure(error):
            throw error
        case nil:
            throw LiveSubscriptionError.invalidCredential
        }
    }

    private func renewInactiveSubscription(
        _ account: AccountProfile,
        using client: any SubscriptionClient
    ) async throws -> LiveSubscription {
        guard account.id != activeAccountID,
              subscriptionAuthAttempts[account.id].map({ Date().timeIntervalSince($0) >= 6 * 3_600 }) ?? true else {
            throw LiveSubscriptionError.unauthenticated
        }
        try Task.checkCancellation()
        guard try await store.permitsSubscriptionCredentialRenewal(profile: account) else {
            throw LiveSubscriptionError.unauthenticated
        }
        subscriptionAuthAttempts[account.id] = Date()
        do {
            let home = await store.profileHome(id: account.id)
            let renewal: Result<AccountIdentity, any Error>
            do { renewal = .success(try await codex.refreshIdentity(profileHome: home)) }
            catch { renewal = .failure(error) }
            // The renewal rotated the refresh token this account may share with others, even when
            // its identity check fails, so share it before the next account is renewed.
            await shareRenewedRefreshTokens()
            let identity = try renewal.get()
            guard identity.matches(account) else { throw LiveSubscriptionError.invalidCredential }
            try Task.checkCancellation()
            let value: LiveSubscription
            if let liveClient = client as? LiveSubscriptionClient {
                let parsed = try await store.parsedSubscriptionCredential(profile: account, isActive: false)
                value = try await liveClient.readSubscription(
                    parsed: parsed,
                    expectedAccountID: account.accountID,
                    expectedEmail: account.email
                )
            } else {
                let credential = try await store.subscriptionCredential(profile: account, isActive: false)
                value = try await client.readSubscription(
                    credential: credential,
                    expectedAccountID: account.accountID,
                    expectedEmail: account.email
                )
            }
            subscriptionAuthAttempts.removeValue(forKey: account.id)
            return value
        } catch is CancellationError { throw CancellationError() }
        catch LiveSubscriptionError.invalidCredential { throw LiveSubscriptionError.invalidCredential }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw LiveSubscriptionError.unauthenticated
        }
    }

    #if os(macOS)
    public func syncChats(using desktop: any DesktopControlling, restore: Bool) async throws -> Int {
        guard !isMutating, !isAddingAccount else { throw CancellationError() }
        isMutating = true
        defer { isMutating = false }
        try await cancelUsageRefresh()
        try await syncActiveCodexIdentity()
        try await desktop.closeDesktop()
        let count: Int
        do {
            count = try await store.syncLocalChats(restore: restore)
        } catch {
            try await desktop.reopenDesktop()
            throw error
        }
        try await desktop.reopenDesktop()
        return count
    }
    #endif

    public func switchAccount(to id: UUID) async {
        guard !isMutating, !isAddingAccount else { return }
        isMutating = true
        defer { isMutating = false; refreshWeeklyUsage() }
        let targetProvider = accounts.first(where: { $0.id == id })?.provider ?? .codex
        do {
            try await cancelUsageRefresh()
            switch targetProvider {
            case .codex:
                try await syncActiveCodexIdentity()
            case .antigravity:
                try await syncActiveAntigravityIdentity()
            }
            guard let target = accounts.first(where: { $0.id == id }), !isActive(target) else { return }
            try await switchService.switchAccount(to: id)
            let registry = try await store.loadRegistry()
            withBatchedUpdates {
                apply(registry)
                if target.provider == .antigravity {
                    antigravityActiveIdentityConfirmed = true
                } else {
                    activeIdentityConfirmed = true
                }
            }
            if target.provider == .codex {
                await refreshSubscriptionSnapshots()
            }
        } catch let error as OperationError {
            if error.stage == .reopenDesktop {
                do {
                    let registry = try await store.loadRegistry()
                    withBatchedUpdates {
                        apply(registry)
                        activeIdentityConfirmed = true
                    }
                } catch {
                    reportError(error)
                    return
                }
                visibleError = OperationError(
                    stage: .reopenDesktop,
                    titleKey: "switched_reopen_title",
                    messageKey: "switched_reopen_message",
                    message: text("switched_reopen_message"),
                    underlyingDescription: error.underlyingDescription
                )
            } else {
                withBatchedUpdates {
                    if error.stage == .saveCurrentCredential {
                        if targetProvider == .antigravity {
                            antigravityActiveIdentityConfirmed = false
                        } else {
                            activeIdentityConfirmed = false
                        }
                    }
                    visibleError = error
                }
            }
        } catch {
            reportError(error)
        }
    }

    public func addAccount(provider: AccountProvider = .codex) {
        guard !isMutating, !isAddingAccount else { return }
        withBatchedUpdates {
            visibleError = nil
            isAddingAccount = true
            addingProvider = provider
        }
        addAccountTask = Task { [weak self] in
            guard let self else { return }
            await self.performAddAccount(provider: provider)
            self.withBatchedUpdates {
                self.isAddingAccount = false
                self.addingProvider = nil
            }
            self.addAccountTask = nil
        }
    }

    public func cancelAddingAccount() {
        addAccountTask?.cancel()
    }

    private func performAddAccount(provider: AccountProvider) async {
        let id = UUID()
        do {
            let home = try await store.createProfileDirectory(id: id)
            try Task.checkCancellation()
            let identity: AccountIdentity
            switch provider {
            case .codex:
                identity = try await codex.login(profileHome: home)
            case .antigravity:
                identity = try await antigravity.login(profileHome: home)
            }
            try Task.checkCancellation()
            let profile = AccountProfile(
                id: id,
                provider: provider,
                displayName: identity.suggestedDisplayName,
                email: identity.email,
                accountID: identity.accountID,
                createdAt: Date(),
                lastUsedAt: nil
            )
            try await store.addProfile(profile)
            let registry = try await store.loadRegistry()
            withBatchedUpdates { apply(registry) }
            if provider == .codex {
                await refreshSubscriptionSnapshots()
            } else {
                refreshWeeklyUsage()
            }
        } catch {
            let loginError = error
            do {
                try await store.discardUnregisteredProfile(id: id)
            } catch {
                reportError(NSError(domain: "CodexAccountSwitcher.Login", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(loginError.localizedDescription) Removing the incomplete profile also failed: \(error.localizedDescription)",
                ]))
                return
            }
            if !(loginError is CancellationError) { reportError(loginError) }
        }
    }

    public func registerCurrentAccount() async {
        guard !isMutating, !isAddingAccount else { return }
        isMutating = true
        defer { isMutating = false; refreshWeeklyUsage() }
        do {
            try await cancelUsageRefresh()
            let hasCodex = await store.activeCredentialExists()
            let hasAntigravity = await store.activeAntigravityCredentialExists()
            guard hasCodex || hasAntigravity else { throw AccountStoreError.activeCredentialMissing }
            try await syncActiveCodexIdentity()
            try await syncActiveAntigravityIdentity()
            await refreshSubscriptionSnapshots()
            if activeAccountID == nil, await store.activeLoginConflictsWithSavedSignIn() {
                throw AccountStoreError.workspaceSwitchedLogin
            }
            visibleError = nil
        } catch { reportError(error) }
    }

    public func removeAccount(id: UUID) async {
        guard !isMutating, !isAddingAccount else { return }
        isMutating = true
        defer { isMutating = false; refreshWeeklyUsage() }
        do {
            try await cancelUsageRefresh()
            try await syncActiveIdentity()
            let targetProvider = accounts.first(where: { $0.id == id })?.provider ?? .codex
            let home = await store.profileHome(id: id)
            try await store.removeAccount(id: id)
            if targetProvider == .codex {
                try await codex.forgetUsageSession(profileHome: home)
            }
            let registry = try await store.loadRegistry()
            withBatchedUpdates {
                apply(registry)
            }
        } catch {
            reportError(error)
        }
    }

    public func setAccountNote(id: UUID, note: String) async throws {
        guard !isMutating, !isAddingAccount else { throw AccountStoreError.accountOperationInProgress }
        isMutating = true
        defer { isMutating = false; completePendingResetCheckIfNeeded() }
        let registry = try await store.setAccountNote(id: id, note: note)
        withBatchedUpdates {
            apply(registry)
            visibleError = nil
        }
    }

    public func moveAccount(id: UUID, to targetID: UUID) async {
        guard !isMutating, !isAddingAccount else { return }
        isMutating = true
        defer { isMutating = false; completePendingResetCheckIfNeeded() }
        do {
            let registry = try await store.moveAccount(id: id, to: targetID)
            withBatchedUpdates {
                apply(registry)
                visibleError = nil
            }
        } catch {
            reportError(error)
        }
    }

    public func setLanguage(_ language: AppLanguage) async {
        await enqueueSettingsUpdate { $0.language = language }
    }

    public func setShowsMenuBarPercentage(_ enabled: Bool) async {
        await enqueueSettingsUpdate { $0.showsMenuBarPercentage = enabled }
    }

    public func setShowsFiveHourUsage(_ enabled: Bool) async {
        await enqueueSettingsUpdate { $0.showsFiveHourUsage = enabled }
    }

    public func setStatusBarUsageWindow(_ window: StatusBarUsageWindow) async {
        await enqueueSettingsUpdate { $0.statusBarUsageWindow = window }
    }

    public func setPopoverAccountRows(_ rows: PopoverAccountRows) async {
        await enqueueSettingsUpdate { $0.popoverAccountRows = rows }
    }

    public func setLowUsageThreshold(_ threshold: Int?) async throws {
        if let threshold, !AppSettings.lowUsageThresholdRange.contains(threshold) {
            throw AccountStoreError.invalidUsageThreshold
        }
        try await enqueueThrowingSettingsUpdate { $0.lowUsageThreshold = threshold }
    }

    public func setAutoResetEnabled(_ enabled: Bool) async {
        await enqueueSettingsUpdate({ $0.autoResetEnabled = enabled }) { [weak self] updated in
            guard let self else { return }
            self.resetExpiryTask?.cancel()
            self.resetExpiryTask = nil
            self.hasPendingResetCheck = false
            self.autoReset = nil
            if updated.autoResetEnabled {
                try await self.beginAutoReset(event: "enabled")
                self.refreshWeeklyUsage()
            } else {
                try await self.store.appendResetExpiryLog([ResetExpiryEvent(timestamp: Date(), event: "disabled")])
            }
        }
    }

    private func enqueueSettingsUpdate(
        _ mutate: @escaping @Sendable (inout AppSettings) -> Void,
        afterSave: (@MainActor (AppSettings) async throws -> Void)? = nil
    ) async {
        do {
            try await enqueueThrowingSettingsUpdate(mutate, afterSave: afterSave)
        } catch {
            reportError(error)
        }
    }

    private func enqueueThrowingSettingsUpdate(
        _ mutate: @escaping @Sendable (inout AppSettings) -> Void,
        afterSave: (@MainActor (AppSettings) async throws -> Void)? = nil
    ) async throws {
        let previous = settingsSaveTail
        let task = Task<Void, any Error> { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            let updated = try await self.store.updateSettings(mutate)
            self.settings = updated
            try await afterSave?(updated)
        }
        settingsSaveTail = Task<Void, Never> {
            _ = try? await task.value
        }
        try await task.value
    }

    private func beginAutoReset(event: String) async throws {
        let history = try await store.loadResetExpiryLog()
        guard settings.autoResetEnabled else { return }
        try await store.appendResetExpiryLog([ResetExpiryEvent(timestamp: Date(), event: event)])
        guard settings.autoResetEnabled else { return }
        autoReset = AutoReset(history: history)
    }

    @discardableResult
    private func observeResetExpiry(profile: AccountProfile, usage: WeeklyUsage?, error: String? = nil) async -> WeeklyUsage? {
        guard settings.autoResetEnabled else { return usage }
        if autoReset == nil {
            autoReset = AutoReset(history: (try? await store.loadResetExpiryLog()) ?? [])
        }
        guard var tracker = autoReset else { return usage }
        let events = tracker.observe(profile: profile, usage: usage, error: error, at: Date())
        autoReset = tracker
        var latestUsage = usage
        do {
            try await store.appendResetExpiryLog(events)
            for checkpoint in events where checkpoint.decision == "attempt" {
                guard settings.autoResetEnabled, autoReset?.generation == tracker.generation,
                      !Task.isCancelled else { return latestUsage }
                guard let creditID = checkpoint.creditID, let expiry = checkpoint.expiresAt,
                      expiry > Date(),
                      latestUsage?.resetCredits?.contains(where: { $0.id == creditID && $0.status == "available" }) == true
                else { continue }
                let key = UUID().uuidString
                let attempt = ResetExpiryEvent(resetAttempted: true, timestamp: Date(), event: "reset_attempt",
                    profileID: profile.id, account: profile.displayName, usage: latestUsage,
                    creditID: creditID, expiresAt: expiry, checkpointMinutes: checkpoint.checkpointMinutes,
                    scheduledAt: checkpoint.scheduledAt, idempotencyKey: key)
                // Persist intent before network mutation so interrupted attempts are never replayed.
                try await store.appendResetExpiryLog([attempt])
                autoReset?.recordAttempt(attempt)
                var result = ResetExpiryEvent(resetAttempted: true, timestamp: Date(), event: "reset_result",
                    profileID: profile.id, account: profile.displayName, creditID: creditID,
                    expiresAt: expiry, checkpointMinutes: checkpoint.checkpointMinutes, idempotencyKey: key)
                let home = await store.profileHome(id: profile.id)
                do {
                    try Task.checkCancellation()
                    guard settings.autoResetEnabled, autoReset?.generation == tracker.generation else { return latestUsage }
                    result.outcome = try await codex.consumeResetCredit(profileHome: home, creditID: creditID, idempotencyKey: key)
                } catch {
                    result.timestamp = Date()
                    result.error = error.localizedDescription
                    try? await store.appendResetExpiryLog([result])
                    reportError(AutoResetError(message: "\(profile.displayName) · \(creditID): \(error.localizedDescription)"))
                    continue
                }
                result.timestamp = Date()
                try await store.appendResetExpiryLog([result])
                autoReset?.recordAttempt(result)
                guard result.outcome != .nothingToReset else { continue }
                var readback: WeeklyUsage?
                do {
                    let refreshed = try await codex.readWeeklyUsage(
                        profileHome: home,
                        expectedAccountID: profile.accountID
                    )
                    readback = refreshed
                    if result.outcome == .reset {
                        guard let credits = refreshed.resetCredits,
                              !credits.contains(where: { $0.id == creditID && $0.status == "available" }) else {
                            throw AutoResetError(message: "\(profile.displayName) · \(creditID): reset returned success, but the usage read did not confirm credit consumption.")
                        }
                    }
                    try await store.appendResetExpiryLog([ResetExpiryEvent(timestamp: Date(), event: "reset_verified",
                        profileID: profile.id, account: profile.displayName, usage: refreshed,
                        creditID: creditID, expiresAt: expiry, idempotencyKey: key, outcome: result.outcome)])
                    latestUsage = refreshed
                    autoReset?.updateUsage(refreshed, profileID: profile.id)
                    usageStates[profile.id] = .loaded(refreshed)
                    try await store.cacheWeeklyUsage(refreshed, profileID: profile.id)
                } catch {
                    let message = error.localizedDescription
                    try? await store.appendResetExpiryLog([ResetExpiryEvent(timestamp: Date(), event: "reset_verification_failed",
                        profileID: profile.id, account: profile.displayName, usage: readback, error: message,
                        creditID: creditID, expiresAt: expiry, idempotencyKey: key, outcome: result.outcome)])
                    reportError(error)
                    if error as? CodexClientError == .identityUnavailable {
                        return latestUsage
                    }
                }
            }
        } catch {
            reportError(error)
        }
        return latestUsage
    }

    /// Reverted accounts are not polled, so their reset checkpoints must not wake the poller.
    private var resetCheckpointAccountIDs: Set<UUID> {
        Set(codexAccounts.map(\.id)).subtracting(revertedWorkspaceAccountIDs)
    }

    private func completeRefreshCycle() {
        let pendingReset = hasPendingResetCheck
        hasPendingResetCheck = false
        guard isBackgroundUsageRefreshEnabled, settings.autoResetEnabled else { return }
        if pendingReset,
           let next = autoReset?.nextCheckpoint(accountIDs: resetCheckpointAccountIDs),
           next <= Date() {
            refreshWeeklyUsage()
            return
        }
        scheduleResetExpiryCheck()
    }

    private func completePendingResetCheckIfNeeded() {
        guard hasPendingResetCheck else { return }
        completeRefreshCycle()
    }

    private func scheduleResetExpiryCheck() {
        resetExpiryTask?.cancel()
        resetExpiryTask = nil
        guard isBackgroundUsageRefreshEnabled, settings.autoResetEnabled,
              let date = autoReset?.nextCheckpoint(accountIDs: resetCheckpointAccountIDs) else { return }
        let delay = max(0, date.timeIntervalSinceNow)
        resetExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            self.resetExpiryTask = nil
            guard self.isBackgroundUsageRefreshEnabled, self.settings.autoResetEnabled else { return }
            if self.isMutating || self.usageRefreshTask != nil {
                self.hasPendingResetCheck = true
            } else {
                self.refreshWeeklyUsage()
            }
        }
    }

    public func dismissError() {
        visibleError = nil
    }

    private func cancelUsageRefresh() async throws {
        usageRefreshTask?.cancel()
        await cancelLiveSubscriptionRefresh()
        await usageRefreshTask?.value
        try await codex.stopUsageSessions()
    }

    private func cancelLiveSubscriptionRefresh() async {
        subscriptionRefreshTask?.cancel()
        await subscriptionRefreshTask?.value
    }

    private func apply(_ registry: AccountRegistry) {
        let validIDs = Set(registry.accounts.map(\.id))
        accounts = registry.accounts
        activeAccountID = registry.activeAccountID
        activeAntigravityAccountID = registry.activeAntigravityAccountID
        usageStates = usageStates.filter { validIDs.contains($0.key) }
        subscriptionStates = subscriptionStates.filter { validIDs.contains($0.key) }
        subscriptionSnapshots = subscriptionSnapshots.filter { validIDs.contains($0.key) }
        revertedWorkspaceAccountIDs = revertedWorkspaceAccountIDs.intersection(validIDs)
    }

    private func apply(_ cache: UsageCache) {
        let validAccountIDs = Set(accounts.map(\.id))
        var updated = usageStates
        for entry in cache.entries where validAccountIDs.contains(entry.profileID) {
            updated[entry.profileID] = .loaded(entry.usage)
        }
        usageStates = updated
    }

    private func syncActiveIdentity() async throws {
        try await syncActiveCodexIdentity()
        do {
            try await syncActiveAntigravityIdentity()
        } catch {
            reportError(error)
        }
    }

    private func syncActiveCodexIdentity() async throws {
        do {
            let registry = try await store.syncActiveCredential(beforeUpdatingProfile: { [codex] home in
                try await codex.stopUsageSession(profileHome: home)
            })
            withBatchedUpdates {
                apply(registry)
                let hasCodexAccounts = registry.accounts.contains { $0.provider == .codex }
                activeIdentityConfirmed = activeAccountID != nil || !hasCodexAccounts
            }
        } catch {
            withBatchedUpdates {
                activeAccountID = nil
                activeIdentityConfirmed = false
            }
            throw error
        }
        // A token Codex Desktop renewed reaches the saved logins that share its sign-in.
        await shareRenewedRefreshTokens()
    }

    /// Hand a refresh token that one copy of a sign-in renewed to the copies still holding the
    /// old one, stopping their usage readers first. A failure leaves the change to the next pass.
    private func shareRenewedRefreshTokens() async {
        do {
            try await store.shareRenewedRefreshTokens(beforeUpdatingProfile: { [codex] home in
                try await codex.stopUsageSession(profileHome: home)
            })
        } catch {
            reportError(error)
        }
    }

    private func syncActiveAntigravityIdentity() async throws {
        do {
            let agRegistry = try await store.syncActiveAntigravityCredential()
            withBatchedUpdates {
                apply(agRegistry)
                let hasAgAccounts = agRegistry.accounts.contains { $0.provider == .antigravity }
                antigravityActiveIdentityConfirmed = activeAntigravityAccountID != nil || !hasAgAccounts
            }
        } catch {
            withBatchedUpdates {
                activeAntigravityAccountID = nil
                antigravityActiveIdentityConfirmed = false
            }
            throw error
        }
    }

    public func reportError(_ error: any Error) {
        visibleError = OperationError(
            stage: nil,
            titleKey: "operation_failed",
            messageKey: nil,
            message: error.localizedDescription,
            underlyingDescription: String(describing: error)
        )
    }
}

private struct AutoResetError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
