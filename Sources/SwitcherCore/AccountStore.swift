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
}

public actor AccountStore: AccountStoring {
    public let baseURL: URL
    public let activeHomeURL: URL

    private let fileManager: FileManager
    private let legacyBaseURL: URL?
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
        if let baseURL {
            self.baseURL = baseURL
            self.legacyBaseURL = legacyBaseURL
        } else {
            self.baseURL = applicationSupportURL.appending(
                path: "Codex Account Switcher",
                directoryHint: .isDirectory
            )
            self.legacyBaseURL = applicationSupportURL.appending(
                path: "Codex Account Switcher Lite",
                directoryHint: .isDirectory
            )
        }
        self.activeHomeURL = activeHomeURL
            ?? ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? fileManager.homeDirectoryForCurrentUser.appending(path: ".codex", directoryHint: .isDirectory)
    }

    private var accountsURL: URL { baseURL.appending(path: "accounts.json") }
    private var settingsURL: URL { baseURL.appending(path: "settings.json") }
    private var subscriptionCacheURL: URL { baseURL.appending(path: "subscription-cache.json") }
    private var usageCacheURL: URL { baseURL.appending(path: "usage-cache.json") }
    private var profilesURL: URL { baseURL.appending(path: "accounts", directoryHint: .isDirectory) }
    private var legacyResetLogURL: URL { baseURL.appending(path: "reset-expiry-experiment.jsonl") }
    public nonisolated var resetExpiryLogURL: URL { baseURL.appending(path: "auto-reset.jsonl") }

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
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]

        if fileManager.fileExists(atPath: resetExpiryLogURL.path),
           let size = (try? fileManager.attributesOfItem(atPath: resetExpiryLogURL.path)[.size] as? NSNumber)?.intValue,
           size > 262_144 {
            let existing = (try? loadResetExpiryLog()) ?? []
            let compacted = AutoReset.compactedHistory(existing + events)
            try writeResetLog(compacted, using: encoder)
            return
        }

        if !fileManager.fileExists(atPath: resetExpiryLogURL.path) {
            try secureAtomicWrite(Data(), to: resetExpiryLogURL)
        }
        try restrictPermissions(resetExpiryLogURL, directory: false)
        var bytes = Data()
        for event in events {
            bytes.append(try encoder.encode(event))
            bytes.append(0x0A)
        }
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

    private func writeResetLog(_ events: [ResetExpiryEvent], using encoder: JSONEncoder) throws {
        var bytes = Data()
        for event in events {
            bytes.append(try encoder.encode(event))
            bytes.append(0x0A)
        }
        try secureAtomicWrite(bytes, to: resetExpiryLogURL)
    }

    public func loadRegistry() throws -> AccountRegistry {
        try prepareDirectories()
        if let registry { return registry }
        guard fileManager.fileExists(atPath: accountsURL.path) else {
            registry = .empty
            return .empty
        }
        var loaded = try Self.decoder.decode(AccountRegistry.self, from: readChecked(accountsURL))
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
        return try Self.decoder.decode(AppSettings.self, from: readChecked(settingsURL))
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try prepareDirectories()
        try writeJSON(settings, to: settingsURL)
    }

    public func updateSettings(_ mutate: @Sendable (inout AppSettings) -> Void) throws -> AppSettings {
        var updated = try loadSettings()
        mutate(&updated)
        try saveSettings(updated)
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
        var cache = try loadUsageCache()
        var changed = false
        for entry in entries where accountIDs.contains(entry.profileID) {
            if let index = cache.entries.firstIndex(where: { $0.profileID == entry.profileID }) {
                cache.entries[index] = entry
            } else {
                cache.entries.append(entry)
            }
            changed = true
        }
        if changed { try saveUsageCache(cache) }
    }

    private struct SubscriptionCacheEntry: Codable {
        let profileID: UUID
        let accountID: String
        let value: LiveSubscription
    }

    private func readSubscriptionCache() throws -> [SubscriptionCacheEntry] {
        try prepareDirectories()
        guard fileManager.fileExists(atPath: subscriptionCacheURL.path) else { return [] }
        return try Self.decoder.decode([SubscriptionCacheEntry].self, from: readChecked(subscriptionCacheURL))
    }

    public func loadLiveSubscriptions() throws -> [UUID: LiveSubscription] {
        let registry = try loadRegistry()
        var result: [UUID: LiveSubscription] = [:]
        for entry in try readSubscriptionCache() {
            guard registry.accounts.contains(where: {
                $0.id == entry.profileID && $0.accountID == entry.accountID
            }) else { continue }
            result[entry.profileID] = entry.value
        }
        return result
    }

    public func cacheLiveSubscription(_ value: LiveSubscription, profile: AccountProfile) throws {
        let registry = try loadRegistry()
        guard let accountID = profile.accountID, !accountID.isEmpty,
              registry.accounts.contains(where: { $0.id == profile.id && $0.accountID == accountID }) else { return }
        // A corrupt derived cache must not prevent a fresh service result from
        // recovering it. The source credentials and registry are never changed.
        var entries = (try? readSubscriptionCache()) ?? []
        entries.removeAll { entry in
            entry.profileID == profile.id || !registry.accounts.contains(where: {
                $0.id == entry.profileID && $0.accountID == entry.accountID
            })
        }
        entries.append(SubscriptionCacheEntry(profileID: profile.id, accountID: accountID, value: value))
        try writeJSON(entries, to: subscriptionCacheURL)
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
        let home = try isActive && !routingConfigurationIsInstalled() ? activeHomeURL : profileHome(id: profile.id)
        let bytes = try readChecked(home.appending(path: "auth.json"))
        guard bytes.count <= ParsedCredential.maximumCredentialBytes else {
            throw AccountStoreError.activeCredentialMismatch
        }
        let parsed: ParsedCredential
        do {
            parsed = try ParsedCredential.decode(bytes)
        } catch {
            throw CodexClientError.identityUnavailable
        }
        guard let identity = parsed.localIdentity, identity.matches(profile) else {
            throw AccountStoreError.activeCredentialMismatch
        }
        return (parsed, bytes)
    }

    public func permitsSubscriptionCredentialRenewal(profile: AccountProfile) throws -> Bool {
        _ = try parsedSubscriptionCredential(profile: profile, isActive: false)
        guard activeCredentialExists() else { return true }
        guard let current = try CredentialIdentity.decode(readChecked(activeHomeURL.appending(path: "auth.json"))) else { return false }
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
        profilesURL.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    public func readSubscriptionSnapshot(profile: AccountProfile, isActive: Bool) -> SubscriptionSnapshot? {
        func read(_ path: URL) -> SubscriptionSnapshot? {
            guard let credential = try? readChecked(path) else { return nil }
            return SubscriptionSnapshotReader.read(
                credential: credential,
                expectedAccountID: profile.accountID,
                expectedEmail: profile.email
            )
        }

        let saved = read(profileHome(id: profile.id).appending(path: "auth.json"))
        guard isActive else { return saved }
        let current = read(activeHomeURL.appending(path: "auth.json"))
        guard let current else { return saved }
        guard let saved else { return current }
        return current.lastChecked >= saved.lastChecked ? current : saved
    }

    public func activeCodexHome() -> URL { activeHomeURL }

    public func activeCredentialExists() -> Bool {
        fileManager.fileExists(atPath: activeHomeURL.appending(path: "auth.json").path)
    }

    public func createProfileDirectory(id: UUID) throws -> URL {
        try prepareDirectories()
        let directory = profileHome(id: id)
        try checkPath(directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        try restrictPermissions(directory, directory: true)
        return directory
    }

    @available(*, deprecated, message: "Use syncActiveCredential or createProfileDirectory and addProfile instead")
    public func importCurrentProfile(_ profile: AccountProfile) throws {
        try seedActiveProfile(profile)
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

    public func addManualConfiguration(name: String, domain: String, key: String, modelID: String? = nil, upstreamAPIFormat: UpstreamAPIFormat? = nil) throws {
        let input = try ManualAPIConfiguration(name: name, domain: domain, key: key, modelID: modelID)
        let id = UUID()
        let profile = AccountProfile(id: id, displayName: input.name, email: nil,
            accountID: "api-key:\(id.uuidString)", createdAt: Date(), apiBaseURL: input.baseURL, modelID: input.modelID, upstreamAPIFormat: upstreamAPIFormat)
        let home = try createProfileDirectory(id: id)
        do {
            try secureAtomicWrite(input.credential(id: id), to: home.appending(path: "auth.json"))
            try addProfile(profile)
        } catch {
            let original = error
            do { try discardUnregisteredProfile(id: id) }
            catch {
                throw NSError(domain: "CodexAccountSwitcher.Configuration", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(original.localizedDescription) Cleanup failed: \(error.localizedDescription)",
                ])
            }
            throw original
        }
    }

    public func reapplyManualConfiguration(id: UUID) throws {
        guard try routingConfigurationState() == nil else { throw AccountStoreError.accountOperationInProgress }
        let profile = try profile(id: id)
        guard profile.isManualConfiguration, try loadRegistry().activeAccountID == id,
              let auth = try optionalRoutingFile(activeHomeURL.appending(path: "auth.json")),
              try CredentialIdentity.decode(auth)?.matches(profile) == true else { throw AccountStoreError.activeCredentialMismatch }
        let config = try optionalRoutingFile(activeHomeURL.appending(path: "config.toml")) ?? Data()
        let provider = "[model_providers.switcher_" + id.uuidString.replacingOccurrences(of: "-", with: "") + "]"
        guard !String(decoding: config, as: UTF8.self).contains(provider) else { throw ManualConfigurationError.unsupportedConfig }
        _ = try ManualAPIConfiguration.config(original: config, profile: profile)
        let url = baseURL.appending(path: "manual-config-state.json")
        let original = try optionalRoutingFile(url)
        if let original {
            try secureAtomicWrite(original, to: baseURL.appending(path: "manual-config-before-repair-\(UUID()).json"))
        }
        try writeJSON(ManualConfigState(original: config, installed: config), to: url)
        do { try installCredential(id: id) }
        catch {
            let failure = error
            if let original { try secureAtomicWrite(original, to: url) }
            else { try fileManager.removeItem(at: url) }
            throw failure
        }
    }

    public func manualConfigurationDetails(id: UUID) throws -> ManualConfigurationDetails {
        let profile = try profile(id: id)
        guard let domain = profile.apiBaseURL else { throw ManualConfigurationError.invalidInput }
        let bytes = try readChecked(profileHome(id: id).appending(path: "auth.json"))
        guard try CredentialIdentity.decode(bytes)?.matches(profile) == true,
              let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let key = object["OPENAI_API_KEY"] as? String else { throw AccountStoreError.activeCredentialMismatch }
        let input = try ManualAPIConfiguration(name: profile.displayName, domain: domain, key: key, modelID: profile.modelID)
        return ManualConfigurationDetails(profile: profile, key: input.key)
    }

    public func updateManualConfiguration(id: UUID, name: String, domain: String, key: String,
        modelID: String?, upstreamAPIFormat: UpstreamAPIFormat, note: String? = nil,
        expected: ManualConfigurationDetails? = nil) throws {
        let previous = try manualConfigurationDetails(id: id)
        if let expected, expected.profile != previous.profile || expected.key != previous.key {
            throw ManualConfigurationError.staleConfiguration
        }
        let input = try ManualAPIConfiguration(name: name, domain: domain, key: key, modelID: modelID)
        let original = previous.profile
        var current = try loadRegistry()
        guard let index = current.accounts.firstIndex(where: { $0.id == id }) else { throw AccountStoreError.profileNotFound }
        let isDirect = current.activeAccountID == id
        if isDirect && upstreamAPIFormat == .chatCompletions { throw ManualConfigurationError.activeDirectFormat }
        let updatedNote: String?
        if let note {
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            updatedNote = trimmed.isEmpty ? nil : trimmed
        } else { updatedNote = original.note }
        let updated = AccountProfile(id: original.id, displayName: input.name, email: original.email,
            accountID: original.accountID, createdAt: original.createdAt, lastUsedAt: original.lastUsedAt,
            note: updatedNote,
            apiBaseURL: input.baseURL, modelID: input.modelID, upstreamAPIFormat: upstreamAPIFormat)
        let credential = try input.credential(id: id)
        var routeState = try routingConfigurationState()
        let routingInstalled = try routingConfigurationIsInstalled()
        if routeState?.targetID == id, routeState?.upstreamFormat == nil {
            routeState?.upstreamFormat = original.upstreamAPIFormat ?? .responses
        }
        var writes: [(URL, Data)] = [(profileHome(id: id).appending(path: "auth.json"), credential)]
        if isDirect {
            let manualStateURL = baseURL.appending(path: "manual-config-state.json")
            let manualState: ManualConfigState
            do { manualState = try Self.decoder.decode(ManualConfigState.self, from: readChecked(manualStateURL)) }
            catch { throw ManualConfigurationError.unsupportedConfig }
            let directConfig = routingInstalled ? routeState?.originalConfig : try optionalRoutingFile(activeHomeURL.appending(path: "config.toml"))
            let directCredential = routingInstalled ? routeState?.originalCredential : try optionalRoutingFile(activeHomeURL.appending(path: "auth.json"))
            guard let directCredential,
                  try CredentialIdentity.decode(directCredential)?.matches(original) == true else { throw ManualConfigurationError.configChanged }
            let baseline = try manualState.restoringOriginal(in: directConfig)
            let config = try ManualAPIConfiguration.config(original: baseline, profile: updated)
            writes.append((manualStateURL, try Self.encoder.encode(ManualConfigState(original: baseline, installed: config))))
            if routingInstalled {
                routeState?.originalConfig = config
                routeState?.originalCredential = credential
            } else {
                writes.append((activeHomeURL.appending(path: "config.toml"), config))
                writes.append((activeHomeURL.appending(path: "auth.json"), credential))
            }
        }
        if let routeState { writes.append((routingStateURL, try Self.encoder.encode(routeState))) }
        current.accounts[index] = updated
        writes.append((accountsURL, try Self.encoder.encode(current)))
        let originals = try writes.map { (url, _) in (url, try optionalRoutingFile(url)) }
        do {
            for (url, data) in writes {
                if try optionalRoutingFile(url) != data { try secureAtomicWrite(data, to: url) }
            }
            registry = current
        } catch {
            let originalError = error
            var failures: [String] = []
            for (url, data) in originals {
                do {
                    if try optionalRoutingFile(url) == data { continue }
                    if let data { try secureAtomicWrite(data, to: url) }
                    else if fileManager.fileExists(atPath: url.path) { try checkPath(url); try fileManager.removeItem(at: url) }
                } catch { failures.append(error.localizedDescription) }
            }
            if !failures.isEmpty {
                throw NSError(domain: "CodexAccountSwitcher.Configuration", code: 3, userInfo: [
                    NSLocalizedDescriptionKey: "\(originalError.localizedDescription) Restoring the configuration failed: \(failures.joined(separator: "; "))",
                ])
            }
            throw originalError
        }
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
    }

    private func registerActiveIdentity(_ identity: AccountIdentity, credential bytes: Data) throws {
        let current = try loadRegistry()
        if identity.accountID?.hasPrefix("api-key:") == true,
           !current.accounts.contains(where: { $0.isManualConfiguration && identity.matches($0) }) {
            throw AccountStoreError.activeCredentialMismatch
        }
        if let profile = current.accounts.first(where: { identity.matches($0) }) {
            let destination = profileHome(id: profile.id).appending(path: "auth.json")
            if try readChecked(destination) != bytes { try secureAtomicWrite(bytes, to: destination) }
            if current.activeAccountID != profile.id { try commitActiveAccountID(profile.id) }
        } else {
            let candidate = AccountProfile(id: UUID(), displayName: identity.suggestedDisplayName,
                email: identity.email, accountID: identity.accountID, createdAt: Date(), lastUsedAt: Date())
            try importProfile(candidate, credential: bytes)
        }
    }

    private func readActiveCredential() throws -> (bytes: Data, identity: AccountIdentity)? {
        guard activeCredentialExists() else { return nil }
        let bytes = try readChecked(activeHomeURL.appending(path: "auth.json"))
        guard let identity = try CredentialIdentity.decode(bytes) else {
            throw CodexClientError.identityUnavailable
        }
        if let profile = try loadRegistry().accounts.first(where: { identity.matches($0) }), profile.isManualConfiguration {
            let stateURL = baseURL.appending(path: "manual-config-state.json")
            guard let stateBytes = try optionalRoutingFile(stateURL),
                  let state = try? Self.decoder.decode(ManualConfigState.self, from: stateBytes) else {
                throw ManualConfigurationError.configChanged
            }
            _ = try state.restoringOriginal(in: optionalRoutingFile(activeHomeURL.appending(path: "config.toml")))
        }
        return (bytes, identity)
    }

    private func clearActiveAccountIfMissing() throws -> AccountRegistry {
        var current = try loadRegistry()
        if current.activeAccountID != nil {
            current.activeAccountID = nil
            try saveRegistry(current)
        }
        return current
    }

    /// The live login determines the active profile. Identify and save the same credential bytes.
    public func syncActiveCredential() throws -> AccountRegistry {
        if try routingConfigurationIsInstalled() { return try loadRegistry() }
        guard let (bytes, identity) = try readActiveCredential() else {
            return try clearActiveAccountIfMissing()
        }
        try registerActiveIdentity(identity, credential: bytes)
        return try loadRegistry()
    }

    /// Stop the matching resident reader before replacing its credential. Recheck
    /// the live login after suspension so a newer Desktop login is never lost.
    public func syncActiveCredential(beforeUpdatingProfile: @Sendable (URL) async throws -> Void) async throws -> AccountRegistry {
        if try routingConfigurationIsInstalled() { return try loadRegistry() }
        while true {
            let current = try loadRegistry()
            guard let (bytes, identity) = try readActiveCredential() else {
                return try clearActiveAccountIfMissing()
            }
            if let profile = current.accounts.first(where: { identity.matches($0) }) {
                let home = profileHome(id: profile.id)
                if try readChecked(home.appending(path: "auth.json")) != bytes {
                    try await beforeUpdatingProfile(home)
                    try Task.checkCancellation()
                    guard activeCredentialExists(),
                          try readChecked(activeHomeURL.appending(path: "auth.json")) == bytes else { continue }
                    let latest = try loadRegistry()
                    guard latest.accounts.first(where: { identity.matches($0) })?.id == profile.id else { continue }
                }
            }
            try registerActiveIdentity(identity, credential: bytes)
            return try loadRegistry()
        }
    }

    public func removeAccount(id: UUID) throws {
        if try routingConfigurationState()?.targetID == id { throw AccountStoreError.cannotRemoveActiveAccount }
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
        if fileManager.fileExists(atPath: subscriptionCacheURL.path) {
            var subscriptions = (try? readSubscriptionCache()) ?? []
            subscriptions.removeAll(where: { $0.profileID == id })
            try writeJSON(subscriptions, to: subscriptionCacheURL)
        }
        let original = current
        current.accounts.removeAll(where: { $0.id == id })
        try saveRegistry(current)
        do {
            try removeProfileDirectory(profileHome(id: id))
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
        current.accounts[index].note = trimmed.isEmpty ? nil : trimmed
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
        if try routingConfigurationIsInstalled() { throw AccountStoreError.accountOperationInProgress }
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
        try copyCredential(from: source, to: profileHome(id: activeID).appending(path: "auth.json"))
    }

    public func activateTargetCredential(id: UUID) throws {
        try installCredential(id: id)
    }

    public func clearActiveCredential() throws {
        try installFiles(credential: nil, profile: nil)
    }

    public func restoreActiveCredential(id: UUID) throws {
        try installCredential(id: id)
    }

    private var officialRecoveryURL: URL { baseURL.appending(path: "official-account-recovery.json") }

    private func rememberOfficialAccount() throws {
        let current = try loadRegistry()
        guard let id = current.activeAccountID,
              let profile = current.accounts.first(where: { $0.id == id && !$0.isManualConfiguration }),
              let auth = try optionalRoutingFile(activeHomeURL.appending(path: "auth.json")),
              try CredentialIdentity.decode(auth)?.matches(profile) == true else { return }
        try writeJSON(OfficialAccountRecovery(profileID: id, credential: auth,
            config: try optionalRoutingFile(activeHomeURL.appending(path: "config.toml"))), to: officialRecoveryURL)
    }

    public func recoverOfficialAccount() throws -> AccountRegistry {
        var current = try loadRegistry()
        let recovery: OfficialAccountRecovery
        if let bytes = try optionalRoutingFile(officialRecoveryURL) {
            do { recovery = try Self.decoder.decode(OfficialAccountRecovery.self, from: bytes) }
            catch { throw AccountStoreError.activeCredentialMismatch }
        } else {
            guard let profile = current.accounts.filter({ !$0.isManualConfiguration }).max(by: {
                ($0.lastUsedAt ?? $0.createdAt) < ($1.lastUsedAt ?? $1.createdAt)
            }) else { throw CodexClientError.loginFailed("No saved Codex login is available. Add a browser login first.") }
            let manualURL = baseURL.appending(path: "manual-config-state.json")
            var config: Data? = nil
            if let bytes = try optionalRoutingFile(manualURL) {
                do { config = try Self.decoder.decode(ManualConfigState.self, from: bytes).original }
                catch { throw AccountStoreError.activeCredentialMismatch }
            } else if let state = try routingConfigurationState() { config = state.originalConfig }
            else { config = try optionalRoutingFile(activeHomeURL.appending(path: "config.toml")) }
            // An unknown custom-provider baseline is not a safe official-account fallback.
            guard !String(decoding: config ?? Data(), as: UTF8.self).contains("switcher_") else {
                throw ManualConfigurationError.unsupportedConfig
            }
            recovery = OfficialAccountRecovery(profileID: profile.id,
                credential: try readChecked(profileHome(id: profile.id).appending(path: "auth.json")), config: config)
        }
        guard let profile = current.accounts.first(where: { $0.id == recovery.profileID && !$0.isManualConfiguration }) else {
            throw AccountStoreError.profileNotFound
        }
        // Prefer the latest saved credential: subscription refresh may have renewed it.
        let saved: Data
        let candidate = try optionalRoutingFile(profileHome(id: profile.id).appending(path: "auth.json"))
        if let candidate, (try? CredentialIdentity.decode(candidate))?.matches(profile) == true { saved = candidate }
        else {
            guard try CredentialIdentity.decode(recovery.credential)?.matches(profile) == true else { throw AccountStoreError.activeCredentialMismatch }
            saved = recovery.credential
        }
        let urls = [activeHomeURL.appending(path: "auth.json"), activeHomeURL.appending(path: "config.toml"),
            baseURL.appending(path: "manual-config-state.json"), routingStateURL, accountsURL]
        let originals = try urls.map { try optionalRoutingFile($0) }
        // Keep the broken state privately for diagnosis instead of deleting it irreversibly.
        let backup = baseURL.appending(path: "recovery-backup-\(UUID())")
        try fileManager.createDirectory(at: backup, withIntermediateDirectories: false)
        try restrictPermissions(backup, directory: true)
        for (index, data) in originals.enumerated() {
            if let data { try secureAtomicWrite(data, to: backup.appending(path: "file-\(index)")) }
        }
        current.activeAccountID = profile.id
        let replacements: [Data?] = [saved, recovery.config, nil, nil, try Self.encoder.encode(current)]
        func write(_ data: Data?, to url: URL) throws {
            if let data { try secureAtomicWrite(data, to: url) }
            else if fileManager.fileExists(atPath: url.path) { try checkPath(url); try fileManager.removeItem(at: url) }
        }
        do {
            for (url, data) in zip(urls, replacements) { try write(data, to: url) }
            registry = current
        } catch {
            let failure = error
            var errors: [String] = []
            for (url, data) in zip(urls, originals) {
                do { if try optionalRoutingFile(url) != data { try write(data, to: url) } }
                catch { errors.append(error.localizedDescription) }
            }
            if !errors.isEmpty { throw NSError(domain: "SwitcherRecovery", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(failure.localizedDescription) Rollback failed: \(errors.joined(separator: "; "))"]) }
            throw failure
        }
        return current
    }

    private func installCredential(id: UUID) throws {
        let target = try profile(id: id)
        if target.isManualConfiguration { try rememberOfficialAccount() }
        let source = profileHome(id: id).appending(path: "auth.json")
        guard fileManager.fileExists(atPath: source.path) else {
            throw AccountStoreError.targetCredentialMissing
        }
        try installFiles(credential: readChecked(source), profile: target)
    }

    private func installFiles(credential: Data?, profile: AccountProfile?) throws {
        if try routingConfigurationIsInstalled() { throw AccountStoreError.accountOperationInProgress }
        try checkPath(activeHomeURL)
        try fileManager.createDirectory(at: activeHomeURL, withIntermediateDirectories: true)
        let authURL = activeHomeURL.appending(path: "auth.json")
        let configURL = activeHomeURL.appending(path: "config.toml")
        let stateURL = baseURL.appending(path: "manual-config-state.json")
        func readOptional(_ url: URL) throws -> Data? {
            try checkPath(url)
            return fileManager.fileExists(atPath: url.path) ? try readChecked(url) : nil
        }
        func writeOptional(_ bytes: Data?, to url: URL) throws {
            if let bytes { try secureAtomicWrite(bytes, to: url) }
            else if fileManager.fileExists(atPath: url.path) {
                try checkPath(url)
                try fileManager.removeItem(at: url)
            }
        }
        let oldState = try readOptional(stateURL)
        if oldState == nil, profile?.isManualConfiguration != true {
            try writeOptional(credential, to: authURL)
            return
        }
        let oldAuth = try readOptional(authURL)
        let oldConfig = try readOptional(configURL)
        let state = try oldState.map { try Self.decoder.decode(ManualConfigState.self, from: $0) }
        let baseline: Data?
        if let state { baseline = try state.restoringOriginal(in: oldConfig) }
        else { baseline = oldConfig }
        let newConfig: Data?
        let newState: Data?
        if let profile, profile.isManualConfiguration {
            let generated = try ManualAPIConfiguration.config(original: baseline, profile: profile)
            newConfig = generated
            newState = try Self.encoder.encode(ManualConfigState(original: baseline, installed: generated))
        } else {
            newConfig = baseline
            newState = nil
        }
        do {
            // Persist the restoration data before changing the active configuration.
            if let newState, newState != oldState { try writeOptional(newState, to: stateURL) }
            if newConfig != oldConfig { try writeOptional(newConfig, to: configURL) }
            try writeOptional(credential, to: authURL)
            if newState == nil, oldState != nil { try writeOptional(nil, to: stateURL) }
        } catch {
            let original = error
            var restorationErrors: [String] = []
            for (bytes, url) in [(oldConfig, configURL), (oldAuth, authURL), (oldState, stateURL)] {
                do { try writeOptional(bytes, to: url) }
                catch { restorationErrors.append(error.localizedDescription) }
            }
            if !restorationErrors.isEmpty {
                throw NSError(domain: "CodexAccountSwitcher.Configuration", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "\(original.localizedDescription) Restoration failed: \(restorationErrors.joined(separator: "; "))",
                ])
            }
            throw original
        }
    }

    public var routingModelCatalogURL: URL { baseURL.appending(path: "routing-model-catalog.json") }

    private var routingStateURL: URL { baseURL.appending(path: "routing-state.json") }

    public func routingConfigurationState() throws -> RoutingConfigurationState? {
        try prepareDirectories()
        guard fileManager.fileExists(atPath: routingStateURL.path) else { return nil }
        let bytes = try readChecked(routingStateURL)
        do { return try Self.decoder.decode(RoutingConfigurationState.self, from: bytes) }
        catch { throw AccountStoreError.activeCredentialMismatch }
    }

    public func routingUpstreamCredential(id: UUID) throws -> RoutingUpstreamCredential {
        let profile = try profile(id: id)
        guard let baseURL = profile.apiBaseURL else { throw ManualConfigurationError.invalidInput }
        let data = try readChecked(profileHome(id: id).appending(path: "auth.json"))
        guard try CredentialIdentity.decode(data)?.matches(profile) == true,
              let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = payload["OPENAI_API_KEY"] as? String else { throw AccountStoreError.activeCredentialMismatch }
        let input = try ManualAPIConfiguration(name: profile.displayName, domain: baseURL, key: key, modelID: profile.modelID)
        guard let url = URL(string: input.baseURL) else { throw ManualConfigurationError.invalidInput }
        return RoutingUpstreamCredential(baseURL: url, key: input.key, format: profile.upstreamAPIFormat ?? .responses,
                                         model: input.modelID)
    }

    public func beginRoutingConfiguration(targetID: UUID, port: UInt16, token: String,
                                          defaultModel: String? = nil, models: [String]? = nil) throws {
        if let models { _ = try RoutedModelCatalog.data(models: models) }
        try rememberOfficialAccount()
        guard try routingConfigurationState() == nil else { throw AccountStoreError.accountOperationInProgress }
        let upstream = try routingUpstreamCredential(id: targetID)
        guard port != 0, !token.isEmpty, token.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw ManualConfigurationError.invalidInput
        }
        var config = try optionalRoutingFile(activeHomeURL.appending(path: "config.toml"))
        var credential = try optionalRoutingFile(activeHomeURL.appending(path: "auth.json"))
        let baseline = try routingRestorationBaseline(config: config, credential: credential)
        config = baseline.config
        credential = baseline.credential
        let profile = AccountProfile(id: UUID(), displayName: "Local Routing", email: nil, accountID: nil,
            createdAt: Date(), apiBaseURL: "http://127.0.0.1:\(port)/v1", modelID: models?.first)
        let generated = try ManualAPIConfiguration.config(original: config, profile: profile,
            disablesWebSearch: upstream.format == .chatCompletions, clearsModel: true,
            modelCatalogPath: models == nil ? nil : routingModelCatalogURL.path) +
            Data("supports_websockets = false\n".utf8)
        let auth = try JSONSerialization.data(withJSONObject: ["auth_mode": "apikey", "OPENAI_API_KEY": token,
                                                              "switcher_routing": true], options: [.sortedKeys])
        let state = RoutingConfigurationState(providerID: profile.id, targetID: targetID,
            modelIDs: models, defaultModel: models?.first ?? defaultModel ?? upstream.model, upstreamFormat: upstream.format, port: port, token: token,
            originalCredential: credential, originalConfig: config, installedCredential: auth, installedConfig: generated)
        try replaceRoutingFiles(config: generated, credential: auth, state: state,
            registry: baseline.registry, clearsManualConfiguration: baseline.registry != nil)
    }

    private func routingRestorationBaseline(config initialConfig: Data?, credential initialCredential: Data?) throws
        -> (config: Data?, credential: Data?, registry: AccountRegistry?) {
        var config = initialConfig
        var credential = initialCredential
        var registry = try loadRegistry()
        let identity = try credential.flatMap(CredentialIdentity.decode)
        let migratingDirect = registry.accounts.contains { $0.isManualConfiguration && identity?.matches($0) == true }
        if migratingDirect {
            // Never retain an old manual direct connection as the router's exit fallback.
            let manualState = try Self.decoder.decode(ManualConfigState.self,
                from: readChecked(baseURL.appending(path: "manual-config-state.json")))
            config = try manualState.restoringOriginal(in: config)
            credential = nil
            registry.activeAccountID = nil
            if let bytes = try optionalRoutingFile(officialRecoveryURL) {
                let recovery = try Self.decoder.decode(OfficialAccountRecovery.self, from: bytes)
                if let official = registry.accounts.first(where: { $0.id == recovery.profileID && !$0.isManualConfiguration }) {
                    let saved = try optionalRoutingFile(profileHome(id: official.id).appending(path: "auth.json"))
                        ?? recovery.credential
                    guard try CredentialIdentity.decode(saved)?.matches(official) == true else {
                        throw AccountStoreError.activeCredentialMismatch
                    }
                    credential = saved
                    registry.activeAccountID = official.id
                }
            }
        }
        return (config, credential, migratingDirect ? registry : nil)
    }

    public func installSavedRoutingConfiguration(models: [String]? = nil) throws {
        guard var state = try routingConfigurationState() else { throw AccountStoreError.profileNotFound }
        if let models {
            _ = try RoutedModelCatalog.data(models: models)
            state.modelIDs = models
        }
        if state.suspended {
            // Changes made while Switcher was closed belong to the direct configuration.
            _ = try syncActiveCredential()
            state.originalConfig = try optionalRoutingFile(activeHomeURL.appending(path: "config.toml"))
            state.originalCredential = try optionalRoutingFile(activeHomeURL.appending(path: "auth.json"))
            state.suspended = false
        } else { try verifyKnownRoutingFiles(state) }
        let baseline = try routingRestorationBaseline(config: state.originalConfig, credential: state.originalCredential)
        state.originalConfig = baseline.config
        state.originalCredential = baseline.credential
        let upstream = try routingUpstreamCredential(id: state.targetID)
        state.defaultModel = state.modelIDs?.first ?? upstream.model ?? state.defaultModel
        state.upstreamFormat = upstream.format
        let local = AccountProfile(id: state.providerID, displayName: "Local Routing", email: nil, accountID: nil,
            createdAt: Date(), apiBaseURL: "http://127.0.0.1:\(state.port)/v1", modelID: state.modelIDs?.first)
        state.installedConfig = try ManualAPIConfiguration.config(original: state.originalConfig, profile: local,
            disablesWebSearch: upstream.format == .chatCompletions, clearsModel: true,
            modelCatalogPath: state.modelIDs == nil ? nil : routingModelCatalogURL.path)
            + Data("supports_websockets = false\n".utf8)
        try replaceRoutingFiles(config: state.installedConfig, credential: state.installedCredential, state: state,
            registry: baseline.registry, clearsManualConfiguration: baseline.registry != nil)
    }

    public func setRoutingTarget(id: UUID, defaultModel: String? = nil, models: [String]? = nil) throws {
        guard var state = try routingConfigurationState() else { throw AccountStoreError.profileNotFound }
        let upstream = try routingUpstreamCredential(id: id)
        guard try routingConfigurationIsInstalled() else { throw AccountStoreError.activeCredentialMismatch }
        let previousFormat = try state.upstreamFormat ?? profile(id: state.targetID).upstreamAPIFormat ?? .responses
        let catalogChanged = models != nil && state.modelIDs != models
        if let models {
            _ = try RoutedModelCatalog.data(models: models)
            state.modelIDs = models
        }
        state.targetID = id
        state.defaultModel = state.modelIDs?.first ?? defaultModel ?? upstream.model
        state.upstreamFormat = upstream.format
        if previousFormat != upstream.format || catalogChanged {
            let local = AccountProfile(id: state.providerID, displayName: "Local Routing", email: nil, accountID: nil,
                createdAt: Date(), apiBaseURL: "http://127.0.0.1:\(state.port)/v1", modelID: state.modelIDs?.first)
            state.installedConfig = try ManualAPIConfiguration.config(original: state.originalConfig, profile: local,
                disablesWebSearch: upstream.format == .chatCompletions, clearsModel: true,
                modelCatalogPath: state.modelIDs == nil ? nil : routingModelCatalogURL.path)
                + Data("supports_websockets = false\n".utf8)
            try replaceRoutingFiles(config: state.installedConfig, credential: state.installedCredential, state: state)
        } else { try writeJSON(state, to: routingStateURL) }
    }

    public func restoreRoutingConfiguration(preserveMode: Bool = false) throws {
        guard var state = try routingConfigurationState() else { return }
        if state.suspended {
            if !preserveMode { try checkPath(routingStateURL); try fileManager.removeItem(at: routingStateURL) }
            return
        }
        try verifyKnownRoutingFiles(state)
        state.suspended = preserveMode
        try replaceRoutingFiles(config: state.originalConfig, credential: state.originalCredential,
                                state: preserveMode ? state : nil)
    }

    private func routingConfigurationIsInstalled() throws -> Bool {
        guard let state = try routingConfigurationState(), !state.suspended else { return false }
        let config = try optionalRoutingFile(activeHomeURL.appending(path: "config.toml"))
        let credential = try optionalRoutingFile(activeHomeURL.appending(path: "auth.json"))
        if config == state.installedConfig && credential == state.installedCredential { return true }
        if config == state.originalConfig && credential == state.originalCredential { return false }
        throw ManualConfigurationError.configChanged
    }

    private func verifyKnownRoutingFiles(_ state: RoutingConfigurationState) throws {
        let config = try optionalRoutingFile(activeHomeURL.appending(path: "config.toml"))
        let credential = try optionalRoutingFile(activeHomeURL.appending(path: "auth.json"))
        guard (config == state.originalConfig || config == state.installedConfig),
              (credential == state.originalCredential || credential == state.installedCredential) else {
            throw ManualConfigurationError.configChanged
        }
    }

    private func optionalRoutingFile(_ url: URL) throws -> Data? {
        try checkPath(url)
        return fileManager.fileExists(atPath: url.path) ? try readChecked(url) : nil
    }

    private func replaceRoutingFiles(config: Data?, credential: Data?, state: RoutingConfigurationState?,
                                     registry: AccountRegistry? = nil, clearsManualConfiguration: Bool = false) throws {
        try checkPath(activeHomeURL)
        try fileManager.createDirectory(at: activeHomeURL, withIntermediateDirectories: true)
        let configURL = activeHomeURL.appending(path: "config.toml")
        let authURL = activeHomeURL.appending(path: "auth.json")
        let manualStateURL = baseURL.appending(path: "manual-config-state.json")
        let previous = try [(optionalRoutingFile(configURL), configURL),
                            (optionalRoutingFile(authURL), authURL), (optionalRoutingFile(routingStateURL), routingStateURL),
                            (optionalRoutingFile(routingModelCatalogURL), routingModelCatalogURL),
                            (optionalRoutingFile(accountsURL), accountsURL),
                            (optionalRoutingFile(manualStateURL), manualStateURL)]
        func write(_ data: Data?, to url: URL) throws {
            if let data { try secureAtomicWrite(data, to: url) }
            else if fileManager.fileExists(atPath: url.path) { try checkPath(url); try fileManager.removeItem(at: url) }
        }
        do {
            if let state, !state.suspended { try writeJSON(state, to: routingStateURL) }
            let catalog = try state.flatMap { state in
                try state.suspended ? nil : state.modelIDs.map { try RoutedModelCatalog.data(models: $0) }
            }
            try write(catalog, to: routingModelCatalogURL)
            try write(config, to: configURL)
            try write(credential, to: authURL)
            if let state, state.suspended { try writeJSON(state, to: routingStateURL) }
            if state == nil { try write(nil, to: routingStateURL) }
            if let registry { try writeJSON(registry, to: accountsURL) }
            if clearsManualConfiguration { try write(nil, to: manualStateURL) }
            if let registry { self.registry = registry }
        } catch {
            let original = error
            var failures: [String] = []
            for (data, url) in previous {
                do { try write(data, to: url) }
                catch { failures.append(error.localizedDescription) }
            }
            if !failures.isEmpty {
                throw NSError(domain: "CodexAccountSwitcher.Routing", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "\(original.localizedDescription) Restoring routing files failed: \(failures.joined(separator: "; "))",
                ])
            }
            throw original
        }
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
        try writeJSON(value, to: usageCacheURL)
        usageCache = value
    }

    private func prepareDirectories() throws {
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
            try checkPath(legacyResetLogURL)
            try? fileManager.moveItem(at: legacyResetLogURL, to: resetExpiryLogURL)
        }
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

    private func readChecked(_ path: URL) throws -> Data {
        try checkPath(path)
        return try Data(contentsOf: path)
    }

    private func removeProfileDirectory(_ path: URL) throws {
        #if os(Windows)
        let error = switcher_remove_directory(path.path)
        guard error == 0 else { throw windowsError(error) }
        #else
        try fileManager.removeItem(at: path)
        #endif
    }

    private func secureAtomicWrite(_ bytes: Data, to destination: URL) throws {
        #if os(Windows)
        let error = bytes.withUnsafeBytes { buffer in
            switcher_atomic_write(destination.path, buffer.baseAddress, buffer.count)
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
            guard Darwin.fsync(descriptor) == 0 else { throw currentPOSIXError() }
            guard Darwin.close(descriptor) == 0 else { throw currentPOSIXError() }
        } catch {
            _ = Darwin.close(descriptor)
            try? fileManager.removeItem(at: temporary)
            throw error
        }

        if Darwin.rename(temporary.path, destination.path) != 0 {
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

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
