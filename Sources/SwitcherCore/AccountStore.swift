import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(Windows)
import SwitcherPlatform
#endif

public protocol AccountStoring: Sendable {
    func loadRegistry() async throws -> AccountRegistry
    func profile(id: UUID) async throws -> AccountProfile
    func activeCredentialExists() async -> Bool
    func clearActiveCredential() async throws
    func activeCodexHome() async -> URL
    func saveCurrentCredential() async throws
    func activateTargetCredential(id: UUID) async throws
    func restoreActiveCredential(id: UUID) async throws
    func commitActiveAccountID(_ id: UUID) async throws
    func profileLoginHasRevertedWorkspace(id: UUID) async -> Bool
    func activeLoginConflictsWithSavedSignIn() async -> Bool
}

public actor AccountStore: AccountStoring {
    public let baseURL: URL
    public let activeHomeURL: URL

    private let fileManager: FileManager
    private let legacyBaseURL: URL?
    private let accountsURL: URL
    private let settingsURL: URL
    private let subscriptionCacheURL: URL
    private let usageCacheURL: URL
    private let profilesURL: URL
    private let legacyResetLogURL: URL
    private let activeAuthURL: URL
    public nonisolated let resetExpiryLogURL: URL
    private var directoriesPrepared = false
    private var profileHomeCache: [UUID: URL] = [:]
    private var profileAuthCache: [UUID: URL] = [:]
    private var cachedSettings: (bytes: Data, settings: AppSettings)?
    private var subscriptionCache: [SubscriptionCacheEntry]?
    private var registry: AccountRegistry?
    private var usageCache: UsageCache?

    public init(
        baseURL: URL? = nil,
        legacyBaseURL: URL? = nil,
        activeHomeURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        #if os(Windows)
        let applicationSupportURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALAPPDATA"]
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("AppData/Local").path)
        #else
        let applicationSupportURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        #endif
        let resolvedBase: URL
        if let baseURL {
            resolvedBase = baseURL
            self.legacyBaseURL = legacyBaseURL
        } else {
            resolvedBase = applicationSupportURL.appending(
                path: "Codex Account Switcher",
                directoryHint: .isDirectory
            )
            self.legacyBaseURL = applicationSupportURL.appending(
                path: "Codex Account Switcher Lite",
                directoryHint: .isDirectory
            )
        }
        let resolvedActive = activeHomeURL
            ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? fileManager.homeDirectoryForCurrentUser.appending(path: ".codex", directoryHint: .isDirectory)
        self.baseURL = resolvedBase
        self.activeHomeURL = resolvedActive
        self.accountsURL = resolvedBase.appending(path: "accounts.json")
        self.settingsURL = resolvedBase.appending(path: "settings.json")
        self.subscriptionCacheURL = resolvedBase.appending(path: "subscription-cache.json")
        self.usageCacheURL = resolvedBase.appending(path: "usage-cache.json")
        self.profilesURL = resolvedBase.appending(path: "accounts", directoryHint: .isDirectory)
        self.legacyResetLogURL = resolvedBase.appending(path: "reset-expiry-experiment.jsonl")
        self.resetExpiryLogURL = resolvedBase.appending(path: "auto-reset.jsonl")
        self.activeAuthURL = resolvedActive.appending(path: "auth.json")
    }

    func loadResetExpiryLog() throws -> [ResetExpiryEvent] {
        try prepareDirectories()
        guard fileManager.fileExists(atPath: resetExpiryLogURL.path) else { return [] }
        // Skip partial or damaged trailing lines rather than permanently bricking automation.
        return try readChecked(resetExpiryLogURL).split(separator: 0x0A).compactMap { line in
            try? Self.decoder.decode(ResetExpiryEvent.self, from: Data(line))
        }
    }

    func appendResetExpiryLog(_ events: [ResetExpiryEvent]) throws {
        guard !events.isEmpty else { return }
        try prepareDirectories()
        try checkPath(resetExpiryLogURL)
        guard fileManager.fileExists(atPath: resetExpiryLogURL.path) else {
            try secureAtomicWrite(resetLogBytes(events), to: resetExpiryLogURL)
            return
        }
        let attributes = try fileManager.attributesOfItem(atPath: resetExpiryLogURL.path)
        if let size = attributes[.size] as? NSNumber, size.intValue > 262_144 {
            let compacted = try AutoReset.compactedHistory(loadResetExpiryLog() + events)
            try secureAtomicWrite(resetLogBytes(compacted), to: resetExpiryLogURL)
            return
        }

        let bytes = try resetLogBytes(events)
        try restrictPermissions(resetExpiryLogURL, directory: false)
        let handle = try FileHandle(forWritingTo: resetExpiryLogURL)
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } catch {
            try? handle.close()
            throw error
        }
        try handle.close()
    }

    private func resetLogBytes(_ events: [ResetExpiryEvent]) throws -> Data {
        var bytes = Data()
        for event in events {
            bytes.append(try Self.resetLogEncoder.encode(event))
            bytes.append(0x0A)
        }
        return bytes
    }

    public func loadRegistry() throws -> AccountRegistry {
        try prepareDirectories()
        if let registry { return registry }
        guard fileManager.fileExists(atPath: accountsURL.path) else {
            registry = .empty
            return .empty
        }
        var loaded = try Self.decoder.decode(AccountRegistry.self, from: readChecked(accountsURL))
        var seenIDs = Set<UUID>(minimumCapacity: loaded.accounts.count)
        for profile in loaded.accounts where !seenIDs.insert(profile.id).inserted {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: [], debugDescription: "Duplicate account profile ID.")
            )
        }
        var changed = false
        for index in loaded.accounts.indices where loaded.accounts[index].accountID == nil {
            let profile = loaded.accounts[index]
            if let identity = try CredentialIdentity.read(from: profileHome(id: profile.id)) {
                if let expected = profile.email, let actual = identity.email,
                   expected.caseInsensitiveCompare(actual) != .orderedSame {
                    throw AccountStoreError.activeCredentialMismatch
                }
                loaded.accounts[index].accountID = identity.accountID
                changed = true
            }
        }
        if changed { try saveRegistry(loaded) }
        registry = loaded
        return loaded
    }

    public func loadSettings() throws -> AppSettings {
        try prepareDirectories()
        guard fileManager.fileExists(atPath: settingsURL.path) else { return .default }
        let bytes = try readChecked(settingsURL)
        if let cachedSettings, cachedSettings.bytes == bytes { return cachedSettings.settings }
        let settings = try Self.decoder.decode(AppSettings.self, from: bytes)
        cachedSettings = (bytes, settings)
        return settings
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try prepareDirectories()
        try writeJSON(settings, to: settingsURL)
    }

    public func updateSettings(_ mutate: @Sendable (inout AppSettings) -> Void) throws -> AppSettings {
        let current = try loadSettings()
        var updated = current
        mutate(&updated)
        if updated != current || !fileManager.fileExists(atPath: settingsURL.path) {
            try saveSettings(updated)
        }
        return updated
    }

    public func loadUsageCache() throws -> UsageCache {
        try prepareDirectories()
        if let usageCache { return usageCache }
        guard fileManager.fileExists(atPath: usageCacheURL.path) else {
            usageCache = .empty
            return .empty
        }
        let loaded = try Self.decoder.decode(UsageCache.self, from: readChecked(usageCacheURL))
        usageCache = loaded
        return loaded
    }

    public func cacheWeeklyUsage(_ usage: WeeklyUsage, profileID: UUID, fetchedAt: Date = Date()) throws {
        try cacheWeeklyUsage([UsageCacheEntry(profileID: profileID, usage: usage, fetchedAt: fetchedAt)])
    }

    public func cacheWeeklyUsage(_ entries: [UsageCacheEntry]) throws {
        guard !entries.isEmpty else { return }
        let registry = try loadRegistry()
        let accountIDs = Set(registry.accounts.map(\.id))
        let original = try loadUsageCache()
        var cache = original
        var indices: [UUID: Int] = [:]
        for index in cache.entries.indices where indices[cache.entries[index].profileID] == nil {
            indices[cache.entries[index].profileID] = index
        }
        for entry in entries where accountIDs.contains(entry.profileID) {
            if let index = indices[entry.profileID] {
                if cache.entries[index] != entry { cache.entries[index] = entry }
            } else {
                indices[entry.profileID] = cache.entries.count
                cache.entries.append(entry)
            }
        }
        if cache != original { try saveUsageCache(cache) }
    }

    public func removeCachedUsage(for profileIDs: Set<UUID>) throws {
        guard !profileIDs.isEmpty else { return }
        var cache = try loadUsageCache()
        let count = cache.entries.count
        cache.entries.removeAll(where: { profileIDs.contains($0.profileID) })
        if cache.entries.count != count { try saveUsageCache(cache) }
    }

    private struct SubscriptionCacheEntry: Codable, Equatable {
        let profileID: UUID
        let accountID: String
        let value: LiveSubscription
    }

    private func readSubscriptionCache() throws -> [SubscriptionCacheEntry] {
        if let subscriptionCache { return subscriptionCache }
        try prepareDirectories()
        let entries = fileManager.fileExists(atPath: subscriptionCacheURL.path)
            ? try Self.decoder.decode([SubscriptionCacheEntry].self, from: readChecked(subscriptionCacheURL))
            : []
        subscriptionCache = entries
        return entries
    }

    private func registeredSubscriptionAccounts() throws -> [UUID: String] {
        var accounts: [UUID: String] = [:]
        for profile in try loadRegistry().accounts { accounts[profile.id] = profile.accountID }
        return accounts
    }

    public func loadLiveSubscriptions() throws -> [UUID: LiveSubscription] {
        let accounts = try registeredSubscriptionAccounts()
        var result: [UUID: LiveSubscription] = [:]
        for entry in try readSubscriptionCache() where accounts[entry.profileID] == entry.accountID {
            result[entry.profileID] = entry.value
        }
        return result
    }

    public func cacheLiveSubscriptions(_ updates: [(profile: AccountProfile, value: LiveSubscription)]) throws {
        guard !updates.isEmpty else { return }
        let accounts = try registeredSubscriptionAccounts()
        var replacements: [UUID: SubscriptionCacheEntry] = [:]
        for (profile, value) in updates {
            guard let accountID = profile.accountID, !accountID.isEmpty, accounts[profile.id] == accountID else { continue }
            replacements[profile.id] = SubscriptionCacheEntry(profileID: profile.id, accountID: accountID, value: value)
        }
        guard !replacements.isEmpty else { return }

        // Only a decoding failure is recoverable here. Access and path errors still propagate.
        let previous: [SubscriptionCacheEntry]
        do { previous = try readSubscriptionCache() }
        catch is DecodingError { previous = [] }

        var entries: [SubscriptionCacheEntry] = []
        let updatedIDs = Set(replacements.keys)
        for entry in previous {
            if updatedIDs.contains(entry.profileID) {
                if let value = replacements.removeValue(forKey: entry.profileID) { entries.append(value) }
            } else if accounts[entry.profileID] == entry.accountID {
                entries.append(entry)
            }
        }
        for (profile, _) in updates {
            if let value = replacements.removeValue(forKey: profile.id) { entries.append(value) }
        }
        if entries != previous { try saveSubscriptionCache(entries) }
    }

    public func subscriptionCredential(profile: AccountProfile, isActive: Bool) throws -> Data {
        let (_, bytes) = try readVerifiedSubscriptionCredential(profile: profile, isActive: isActive)
        return bytes
    }

    func parsedSubscriptionCredential(profile: AccountProfile, isActive: Bool) throws -> ParsedCredential {
        let (parsed, _) = try readVerifiedSubscriptionCredential(profile: profile, isActive: isActive)
        return parsed
    }

    private func readVerifiedSubscriptionCredential(
        profile: AccountProfile,
        isActive: Bool
    ) throws -> (parsed: ParsedCredential, bytes: Data) {
        let path = isActive ? activeAuthURL : profileAuthURL(id: profile.id)
        let bytes = try readChecked(path, maxBytes: ParsedCredential.maximumCredentialBytes)
        let parsed = try ParsedCredential.decode(bytes)
        guard let identity = parsed.localIdentity, identity.matches(profile) else {
            throw AccountStoreError.activeCredentialMismatch
        }
        return (parsed, bytes)
    }

    public func permitsSubscriptionCredentialRenewal(profile: AccountProfile) throws -> Bool {
        _ = try parsedSubscriptionCredential(profile: profile, isActive: false)
        guard activeCredentialExists() else { return true }
        let path = activeHomeURL.appending(path: "auth.json")
        guard let current = try ParsedCredential.decode(
            readChecked(path, maxBytes: ParsedCredential.maximumCredentialBytes)
        ).localIdentity else { return false }
        if current.accountID == profile.accountID { return false }
        if let email = current.email, let expected = profile.email,
           email.caseInsensitiveCompare(expected) == .orderedSame { return false }
        return true
    }

    public func profile(id: UUID) throws -> AccountProfile {
        let registry = try loadRegistry()
        guard let profile = registry.accounts.first(where: { $0.id == id }) else {
            throw AccountStoreError.profileNotFound
        }
        return profile
    }

    public func profileHome(id: UUID) -> URL {
        if let cached = profileHomeCache[id] { return cached }
        let url = profilesURL.appending(path: id.uuidString, directoryHint: .isDirectory)
        profileHomeCache[id] = url
        return url
    }

    private func profileAuthURL(id: UUID) -> URL {
        if let cached = profileAuthCache[id] { return cached }
        let url = profileHome(id: id).appending(path: "auth.json")
        profileAuthCache[id] = url
        return url
    }

    func profileHomes(for ids: [UUID]) -> [UUID: URL] {
        var result: [UUID: URL] = [:]
        result.reserveCapacity(ids.count)
        for id in ids {
            result[id] = profileHome(id: id)
        }
        return result
    }

    enum PreparedSubscriptionCredential: Sendable {
        case parsed(ParsedCredential)
        case raw(Data)
        case failure(any Error)
    }

    func prepareSubscriptionCredentials(
        for profiles: [AccountProfile],
        activeAccountID: UUID?,
        useParsed: Bool
    ) -> (credentials: [UUID: PreparedSubscriptionCredential], snapshots: [UUID: SubscriptionSnapshot]) {
        var credentials: [UUID: PreparedSubscriptionCredential] = [:]
        credentials.reserveCapacity(profiles.count)
        var snapshots: [UUID: SubscriptionSnapshot] = [:]
        snapshots.reserveCapacity(profiles.count)
        for profile in profiles {
            let isActive = profile.id == activeAccountID
            do {
                let (parsed, bytes) = try readVerifiedSubscriptionCredential(
                    profile: profile,
                    isActive: isActive
                )
                credentials[profile.id] = useParsed ? .parsed(parsed) : .raw(bytes)
                if isActive {
                    let current = parsed.subscriptionSnapshot(
                        expectedAccountID: profile.accountID,
                        expectedEmail: profile.email
                    )
                    let saved = decodeSubscriptionSnapshot(at: profileAuthURL(id: profile.id), for: profile)
                    if let snapshot = Self.latestSubscriptionSnapshot(current: current, saved: saved) {
                        snapshots[profile.id] = snapshot
                    }
                } else if let snapshot = parsed.subscriptionSnapshot(
                    expectedAccountID: profile.accountID,
                    expectedEmail: profile.email
                ) {
                    snapshots[profile.id] = snapshot
                }
            } catch {
                credentials[profile.id] = .failure(error)
                if let snapshot = readSubscriptionSnapshot(profile: profile, isActive: isActive) {
                    snapshots[profile.id] = snapshot
                }
            }
        }
        return (credentials, snapshots)
    }

    func readSubscriptionSnapshots(
        for profiles: [AccountProfile],
        activeAccountID: UUID?
    ) -> [UUID: SubscriptionSnapshot] {
        var snapshots: [UUID: SubscriptionSnapshot] = [:]
        snapshots.reserveCapacity(profiles.count)
        let activeParsed: ParsedCredential? = activeAccountID == nil ? nil : try? ParsedCredential.decode(
            readChecked(activeAuthURL, maxBytes: ParsedCredential.maximumCredentialBytes)
        )
        for profile in profiles {
            let saved = decodeSubscriptionSnapshot(at: profileAuthURL(id: profile.id), for: profile)
            let current = profile.id == activeAccountID
                ? activeParsed?.subscriptionSnapshot(expectedAccountID: profile.accountID, expectedEmail: profile.email)
                : nil
            if let snapshot = Self.latestSubscriptionSnapshot(current: current, saved: saved) {
                snapshots[profile.id] = snapshot
            }
        }
        return snapshots
    }

    public func readSubscriptionSnapshot(profile: AccountProfile, isActive: Bool) -> SubscriptionSnapshot? {
        let saved = decodeSubscriptionSnapshot(at: profileAuthURL(id: profile.id), for: profile)
        guard isActive else { return saved }
        let current = decodeSubscriptionSnapshot(at: activeAuthURL, for: profile)
        return Self.latestSubscriptionSnapshot(current: current, saved: saved)
    }

    private func decodeSubscriptionSnapshot(at path: URL, for profile: AccountProfile) -> SubscriptionSnapshot? {
        guard let parsed = try? ParsedCredential.decode(
            readChecked(path, maxBytes: ParsedCredential.maximumCredentialBytes)
        ) else { return nil }
        return parsed.subscriptionSnapshot(
            expectedAccountID: profile.accountID,
            expectedEmail: profile.email
        )
    }

    private static func latestSubscriptionSnapshot(
        current: SubscriptionSnapshot?,
        saved: SubscriptionSnapshot?
    ) -> SubscriptionSnapshot? {
        switch (current, saved) {
        case let (current?, saved?):
            current.lastChecked >= saved.lastChecked ? current : saved
        case let (current?, nil):
            current
        case let (nil, saved?):
            saved
        case (nil, nil):
            nil
        }
    }

    public func activeCodexHome() -> URL { activeHomeURL }

    public func activeCredentialExists() -> Bool {
        fileManager.fileExists(atPath: activeAuthURL.path)
    }

    public func createProfileDirectory(id: UUID) throws -> URL {
        try prepareDirectories()
        let directory = profileHome(id: id)
        try checkPath(directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        try restrictPermissions(directory, directory: true)
        return directory
    }

    func seedActiveProfile(_ profile: AccountProfile) throws {
        let source = activeHomeURL.appending(path: "auth.json")
        guard fileManager.fileExists(atPath: source.path) else {
            throw AccountStoreError.activeCredentialMissing
        }
        try importProfile(profile, credential: readChecked(source))
    }

    private func importProfile(_ profile: AccountProfile, credential: Data) throws {
        let home = try createProfileDirectory(id: profile.id)
        try secureAtomicWrite(credential, to: home.appending(path: "auth.json"))

        var current = try loadRegistry()
        current.accounts.append(profile)
        current.activeAccountID = profile.id
        try saveRegistry(current)
    }

    public func addProfile(_ profile: AccountProfile) throws {
        let authURL = profileHome(id: profile.id).appending(path: "auth.json")
        guard fileManager.fileExists(atPath: authURL.path) else {
            throw AccountStoreError.targetCredentialMissing
        }
        try restrictPermissions(authURL, directory: false)
        var current = try loadRegistry()
        let identity = AccountIdentity(accountID: profile.accountID, email: profile.email)
        guard !current.accounts.contains(where: { identity.matches($0) }) else {
            throw AccountStoreError.duplicateAccount
        }
        current.accounts.append(profile)
        try saveRegistry(current)
    }

    public func discardUnregisteredProfile(id: UUID) throws {
        guard try !loadRegistry().accounts.contains(where: { $0.id == id }) else { return }
        let directory = profileHome(id: id)
        if fileManager.fileExists(atPath: directory.path) { try removeProfileDirectory(directory) }
        profileHomeCache.removeValue(forKey: id)
        profileAuthCache.removeValue(forKey: id)
    }

    private func registerActiveIdentity(
        _ identity: AccountIdentity,
        credential bytes: Data,
        parsed: ParsedCredential
    ) throws {
        let current = try loadRegistry()
        if let profile = current.accounts.first(where: { identity.matches($0) }) {
            let destination = profileHome(id: profile.id).appending(path: "auth.json")
            guard mayReplaceSavedLogin(at: destination, with: parsed) else {
                try detachActiveAccount(from: current)
                return
            }
            if try readChecked(destination) != bytes { try secureAtomicWrite(bytes, to: destination) }
            if current.activeAccountID != profile.id { try commitActiveAccountID(profile.id) }
        } else {
            let candidate = AccountProfile(id: UUID(), displayName: identity.suggestedDisplayName,
                email: identity.email, accountID: identity.accountID, createdAt: Date(), lastUsedAt: Date())
            try importProfile(candidate, credential: bytes)
        }
    }

    /// Codex is on a login that no saved account may own. Leave every saved login untouched.
    private func detachActiveAccount(from current: AccountRegistry) throws {
        guard current.activeAccountID != nil else { return }
        var updated = current
        updated.activeAccountID = nil
        try saveRegistry(updated)
    }

    /// A workspace-switched login may refresh only a saved copy of the same switched login.
    /// It must never replace a separate sign-in that carries the same workspace label.
    private func mayReplaceSavedLogin(at destination: URL, with incoming: ParsedCredential) -> Bool {
        guard incoming.isWorkspaceSwitchedCopy else { return true }
        guard let bytes = try? readChecked(destination, maxBytes: ParsedCredential.maximumCredentialBytes),
              let saved = try? ParsedCredential.decode(bytes) else { return false }
        return saved.isWorkspaceSwitchedCopy && saved.tokenAccountID == incoming.tokenAccountID
    }

    private func parsedLogin(at path: URL) -> ParsedCredential? {
        guard let bytes = try? readChecked(path, maxBytes: ParsedCredential.maximumCredentialBytes) else { return nil }
        return try? ParsedCredential.decode(bytes)
    }

    /// Saved accounts whose access token belongs to a different workspace than their label.
    public func revertedWorkspaceProfileIDs(for profiles: [AccountProfile]) -> Set<UUID> {
        var result = Set<UUID>()
        for profile in profiles where parsedLogin(at: profileAuthURL(id: profile.id))?.hasRevertedWorkspace == true {
            result.insert(profile.id)
        }
        return result
    }

    public func profileLoginHasRevertedWorkspace(id: UUID) -> Bool {
        parsedLogin(at: profileAuthURL(id: id))?.hasRevertedWorkspace == true
    }

    /// True when Codex is on a workspace-switched login whose workspace already belongs to a
    /// separate saved sign-in, so the login must stay unmanaged instead of overwriting it.
    public func activeLoginConflictsWithSavedSignIn() -> Bool {
        guard let parsed = parsedLogin(at: activeAuthURL), parsed.isWorkspaceSwitchedCopy,
              let identity = parsed.localIdentity,
              let profile = try? loadRegistry().accounts.first(where: { identity.matches($0) }) else { return false }
        return !mayReplaceSavedLogin(at: profileAuthURL(id: profile.id), with: parsed)
    }

    private func readActiveCredential() throws -> (bytes: Data, identity: AccountIdentity, parsed: ParsedCredential)? {
        guard activeCredentialExists() else { return nil }
        let bytes = try readChecked(activeAuthURL, maxBytes: ParsedCredential.maximumCredentialBytes)
        let parsed = try ParsedCredential.decode(bytes)
        guard let identity = parsed.localIdentity else {
            throw CodexClientError.identityUnavailable
        }
        return (bytes, identity, parsed)
    }

    private func clearActiveAccountIfMissing() throws -> AccountRegistry {
        var current = try loadRegistry()
        if current.activeAccountID != nil {
            current.activeAccountID = nil
            try saveRegistry(current)
        }
        return current
    }

    /// Stop the matching resident reader before replacing its credential. Recheck
    /// the live login after suspension so a newer Desktop login is never lost.
    public func syncActiveCredential(beforeUpdatingProfile: @Sendable (URL) async throws -> Void) async throws -> AccountRegistry {
        while true {
            let current = try loadRegistry()
            guard let (bytes, identity, parsed) = try readActiveCredential() else {
                return try clearActiveAccountIfMissing()
            }
            if let profile = current.accounts.first(where: { identity.matches($0) }) {
                let home = profileHome(id: profile.id)
                let destination = home.appending(path: "auth.json")
                if try readChecked(destination) != bytes, mayReplaceSavedLogin(at: destination, with: parsed) {
                    try await beforeUpdatingProfile(home)
                    try Task.checkCancellation()
                    guard activeCredentialExists(),
                          try readChecked(activeHomeURL.appending(path: "auth.json")) == bytes else { continue }
                    let latest = try loadRegistry()
                    guard latest.accounts.first(where: { identity.matches($0) })?.id == profile.id else { continue }
                }
            }
            try registerActiveIdentity(identity, credential: bytes, parsed: parsed)
            return try loadRegistry()
        }
    }

    public func removeAccount(id: UUID) throws {
        var current = try loadRegistry()
        guard current.activeAccountID != id else {
            throw AccountStoreError.cannotRemoveActiveAccount
        }
        guard current.accounts.contains(where: { $0.id == id }) else {
            throw AccountStoreError.profileNotFound
        }
        var cache = try loadUsageCache()
        if cache.entries.contains(where: { $0.profileID == id }) {
            cache.entries.removeAll(where: { $0.profileID == id })
            try saveUsageCache(cache)
        }
        if subscriptionCache != nil || fileManager.fileExists(atPath: subscriptionCacheURL.path) {
            do {
                let subscriptions = try readSubscriptionCache()
                let remaining = subscriptions.filter { $0.profileID != id }
                if remaining.count != subscriptions.count { try saveSubscriptionCache(remaining) }
            } catch is DecodingError {
                try saveSubscriptionCache([])
            }
        }
        let original = current
        current.accounts.removeAll(where: { $0.id == id })
        try saveRegistry(current)
        do {
            try removeProfileDirectory(profileHome(id: id))
            profileHomeCache.removeValue(forKey: id)
            profileAuthCache.removeValue(forKey: id)
        } catch {
            let removalError = error
            do {
                try saveRegistry(original)
            } catch {
                throw NSError(domain: "CodexAccountSwitcher.AccountStore", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(removalError.localizedDescription) Restoring the account list also failed: \(error.localizedDescription)",
                ])
            }
            throw removalError
        }
    }

    public func setAccountNote(id: UUID, note: String) throws -> AccountRegistry {
        var current = try loadRegistry()
        guard let index = current.accounts.firstIndex(where: { $0.id == id }) else {
            throw AccountStoreError.profileNotFound
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed.isEmpty ? nil : trimmed
        guard current.accounts[index].note != normalized else { return current }
        current.accounts[index].note = normalized
        try saveRegistry(current)
        return current
    }

    public func moveAccount(id: UUID, to targetID: UUID) throws -> AccountRegistry {
        var current = try loadRegistry()
        guard let source = current.accounts.firstIndex(where: { $0.id == id }),
              let destination = current.accounts.firstIndex(where: { $0.id == targetID }) else {
            throw AccountStoreError.profileNotFound
        }
        guard source != destination else { return current }
        let profile = current.accounts.remove(at: source)
        current.accounts.insert(profile, at: destination)
        try saveRegistry(current)
        return current
    }

    public func saveCurrentCredential() throws {
        let current = try loadRegistry()
        guard let activeID = current.activeAccountID else {
            throw AccountStoreError.activeProfileMissing
        }
        guard current.accounts.contains(where: { $0.id == activeID }) else {
            throw AccountStoreError.activeProfileMissing
        }
        let source = activeHomeURL.appending(path: "auth.json")
        guard fileManager.fileExists(atPath: source.path) else {
            throw AccountStoreError.activeCredentialMissing
        }
        let destination = profileHome(id: activeID).appending(path: "auth.json")
        let bytes = try readChecked(source)
        if let parsed = try? ParsedCredential.decode(bytes),
           !mayReplaceSavedLogin(at: destination, with: parsed) {
            throw AccountStoreError.workspaceSwitchedLogin
        }
        #if !os(Windows)
        // Atomic replacement also repairs links and overly broad permissions.
        var info = stat()
        if lstat(destination.path, &info) == 0, info.st_mode == (S_IFREG | S_IRUSR | S_IWUSR),
           info.st_nlink == 1, try readChecked(destination) == bytes { return }
        #endif
        try secureAtomicWrite(bytes, to: destination)
    }

    public func activateTargetCredential(id: UUID) throws {
        try installCredential(id: id)
    }

    public func clearActiveCredential() throws {
        let path = activeHomeURL.appending(path: "auth.json")
        try checkPath(path)
        try fileManager.removeItem(at: path)
    }

    public func restoreActiveCredential(id: UUID) throws {
        try installCredential(id: id)
    }

    private func installCredential(id: UUID) throws {
        _ = try profile(id: id)
        let source = profileHome(id: id).appending(path: "auth.json")
        guard fileManager.fileExists(atPath: source.path) else {
            throw AccountStoreError.targetCredentialMissing
        }

        try checkPath(activeHomeURL)
        try fileManager.createDirectory(at: activeHomeURL, withIntermediateDirectories: true)
        let destination = activeHomeURL.appending(path: "auth.json")
        try copyCredential(from: source, to: destination)
    }

    public func commitActiveAccountID(_ id: UUID) throws {
        var current = try loadRegistry()
        guard let index = current.accounts.firstIndex(where: { $0.id == id }) else {
            throw AccountStoreError.profileNotFound
        }
        current.activeAccountID = id
        current.accounts[index].lastUsedAt = Date()
        try saveRegistry(current)
    }

    private func saveRegistry(_ value: AccountRegistry) throws {
        try writeJSON(value, to: accountsURL)
        registry = value
    }

    private func saveUsageCache(_ value: UsageCache) throws {
        try secureAtomicWrite(Self.cacheEncoder.encode(value), to: usageCacheURL, durable: false)
        usageCache = value
    }

    private func saveSubscriptionCache(_ entries: [SubscriptionCacheEntry]) throws {
        try secureAtomicWrite(Self.cacheEncoder.encode(entries), to: subscriptionCacheURL, durable: false)
        subscriptionCache = entries
    }

    private func prepareDirectories() throws {
        guard !directoriesPrepared else { return }
        try checkPath(baseURL)
        try checkPath(profilesURL)
        if !fileManager.fileExists(atPath: baseURL.path),
           let legacyBaseURL,
           fileManager.fileExists(atPath: legacyBaseURL.path) {
            try checkPath(legacyBaseURL)
            try fileManager.moveItem(at: legacyBaseURL, to: baseURL)
        }
        try fileManager.createDirectory(at: baseURL, withIntermediateDirectories: true)
        try restrictPermissions(baseURL, directory: true)
        try fileManager.createDirectory(at: profilesURL, withIntermediateDirectories: true)
        try restrictPermissions(profilesURL, directory: true)
        if !fileManager.fileExists(atPath: resetExpiryLogURL.path),
           fileManager.fileExists(atPath: legacyResetLogURL.path) {
            try? checkPath(legacyResetLogURL)
            try? fileManager.moveItem(at: legacyResetLogURL, to: resetExpiryLogURL)
        }
        directoriesPrepared = true
    }

    private func copyCredential(from source: URL, to destination: URL) throws {
        let bytes = try readChecked(source)
        try secureAtomicWrite(bytes, to: destination)
    }

    private func checkPath(_ path: URL) throws {
        #if os(Windows)
        let error = switcher_check_path(path.path)
        guard error == 0 else { throw windowsError(error) }
        #endif
    }

    private func readChecked(_ path: URL, maxBytes: Int? = nil) throws -> Data {
        try checkPath(path)
        #if canImport(Darwin)
        let fd = Darwin.open(path.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw currentPOSIXError() }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { throw currentPOSIXError() }
        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFDIR { throw POSIXError(.EISDIR) }
        guard fileType == S_IFREG else { throw POSIXError(.EINVAL) }
        guard st.st_size >= 0 else { throw POSIXError(.EINVAL) }
        if let maxBytes, st.st_size > Int64(maxBytes) {
            throw AccountStoreError.activeCredentialMismatch
        }
        guard let initialSize = Int(exactly: st.st_size) else {
            throw AccountStoreError.activeCredentialMismatch
        }
        var data = Data(count: initialSize)
        var offset = 0
        if initialSize > 0 {
            try data.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                while offset < initialSize {
                    let n = Darwin.read(fd, base.advanced(by: offset), initialSize - offset)
                    if n > 0 {
                        offset += n
                    } else if n == 0 {
                        break
                    } else if errno != EINTR {
                        throw currentPOSIXError()
                    }
                }
            }
            if offset < initialSize {
                data.count = offset
                return data
            }
        }
        // Drain to EOF in case the regular file grew after fstat.
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 4096) { chunk in
            guard let base = chunk.baseAddress else { return }
            while true {
                let remaining = maxBytes.map { $0 - data.count + 1 } ?? chunk.count
                let request = min(chunk.count, max(1, remaining))
                let n = Darwin.read(fd, base, request)
                if n > 0 {
                    if let maxBytes, data.count + n > maxBytes {
                        throw AccountStoreError.activeCredentialMismatch
                    }
                    data.append(base, count: n)
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    throw currentPOSIXError()
                }
            }
        }
        return data
        #else
        if let maxBytes,
           let attrs = try? fileManager.attributesOfItem(atPath: path.path),
           let size = attrs[.size] as? NSNumber,
           size.int64Value > Int64(maxBytes) {
            throw AccountStoreError.activeCredentialMismatch
        }
        let data = try Data(contentsOf: path)
        if let maxBytes, data.count > maxBytes {
            throw AccountStoreError.activeCredentialMismatch
        }
        return data
        #endif
    }

    private func removeProfileDirectory(_ path: URL) throws {
        #if os(Windows)
        let error = switcher_remove_directory(path.path)
        guard error == 0 else { throw windowsError(error) }
        #else
        try fileManager.removeItem(at: path)
        #endif
    }

    private func secureAtomicWrite(_ bytes: Data, to destination: URL, durable: Bool = true) throws {
        #if os(Windows)
        let error = bytes.withUnsafeBytes { buffer in
            switcher_atomic_write(destination.path, buffer.baseAddress, buffer.count, durable ? 1 : 0)
        }
        guard error == 0 else { throw windowsError(error) }
        #else
        let temporary = destination
            .deletingLastPathComponent()
            .appending(path: "\(destination.lastPathComponent).switcher-\(UUID().uuidString).tmp")
        let descriptor = Darwin.open(
            temporary.path,
            O_WRONLY | O_CREAT | O_EXCL,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw currentPOSIXError() }

        do {
            try bytes.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var offset = 0
                while offset < rawBuffer.count {
                    let count = Darwin.write(
                        descriptor,
                        baseAddress.advanced(by: offset),
                        rawBuffer.count - offset
                    )
                    guard count > 0 else { throw currentPOSIXError() }
                    offset += count
                }
            }
            if durable && Darwin.fsync(descriptor) != 0 { throw currentPOSIXError() }
        } catch {
            _ = Darwin.close(descriptor)
            try? fileManager.removeItem(at: temporary)
            throw error
        }

        if Darwin.close(descriptor) != 0 || Darwin.rename(temporary.path, destination.path) != 0 {
            let error = currentPOSIXError()
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        #endif
    }

    private func restrictPermissions(_ path: URL, directory: Bool) throws {
        #if os(Windows)
        let error = switcher_restrict_path(path.path, directory ? 1 : 0)
        guard error == 0 else { throw windowsError(error) }
        #else
        try fileManager.setAttributes([.posixPermissions: directory ? 0o700 : 0o600], ofItemAtPath: path.path)
        #endif
    }

    #if os(Windows)
    private func windowsError(_ code: UInt32) -> NSError {
        NSError(domain: "CodexAccountSwitcher.Windows", code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "Windows could not access private account storage (error \(code)).",
        ])
    }
    #else
    private func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    #endif

    private func writeJSON<T: Encodable>(_ value: T, to destination: URL) throws {
        let bytes = try Self.encoder.encode(value)
        try secureAtomicWrite(bytes, to: destination)
    }

    private static func makeEncoder(_ formatting: JSONEncoder.OutputFormatting = []) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = ISO8601Timestamp.encodeDateStrategy
        encoder.outputFormatting = formatting
        return encoder
    }

    private static let encoder = makeEncoder([.prettyPrinted, .sortedKeys])
    private static let resetLogEncoder = makeEncoder([.sortedKeys])
    private static let cacheEncoder = makeEncoder()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = ISO8601Timestamp.decodeDateStrategy
        return decoder
    }()
}
