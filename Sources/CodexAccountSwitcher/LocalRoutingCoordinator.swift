import Foundation
import SwitcherCore

@MainActor
final class LocalRoutingCoordinator {
    var onAuthenticationFailure: ((RoutingTarget) -> Void)?
    private(set) var requiresManualRestart = false { didSet { onChange?() } }
    private(set) var modelIDs: [String] = []
    private(set) var currentUpstream: RoutingTarget?
    var onChange: (() -> Void)?
    private(set) var target: AccountProfile? { didSet { onChange?() } }
    private(set) var isBusy = false { didSet { onChange?() } }
    private let store: AccountStore
    private let server: LocalRoutingServer
    private let manualConfigurationClient: any ModelListFetching
    private let beforeUpdatingProfile: @Sendable (URL) async throws -> Void

    init(
        store: AccountStore, server: LocalRoutingServer = LocalRoutingServer(),
        manualConfigurationClient: any ModelListFetching = ModelListClient(),
        beforeUpdatingProfile: @escaping @Sendable (URL) async throws -> Void = { _ in }
    ) {
        self.store = store
        self.server = server
        self.manualConfigurationClient = manualConfigurationClient
        self.beforeUpdatingProfile = beforeUpdatingProfile
        server.setAuthenticationFailureHandler { [weak self] failedTarget in
            Task { @MainActor in
                guard let self, self.currentUpstream == failedTarget else { return }
                self.onAuthenticationFailure?(failedTarget)
            }
        }
    }

    private func upstream(_ id: UUID) async throws -> RoutingTarget {
        let credential = try await store.routingUpstreamCredential(id: id)
        return RoutingTarget(
            baseURL: credential.baseURL, key: credential.key, model: credential.model, format: credential.format)
    }

    func resume() async throws {
        guard let state = try await store.routingConfigurationState() else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            let savedUpstream = try await upstream(state.targetID)
            let models = try await manualConfigurationClient.fetchModels(
                domain: savedUpstream.baseURL.absoluteString, key: savedUpstream.key)
            try Task.checkCancellation()
            guard try await self.upstream(state.targetID) == savedUpstream else {
                throw ManualConfigurationError.staleConfiguration
            }
            _ = try RoutedModelCatalog.data(models: models)
            if state.suspended || state.modelIDs != models {
                requiresManualRestart = true
            }
            let upstream = RoutingTarget(baseURL: savedUpstream.baseURL, key: savedUpstream.key,
                model: models.first, format: savedUpstream.format, models: models)
            _ = try await server.start(token: state.token, target: upstream, port: state.port)
            try await store.installSavedRoutingConfiguration(models: models)
            modelIDs = models
            currentUpstream = upstream
            target = try await store.profile(id: state.targetID)
        } catch {
            let original = error
            await server.stop()
            do { try await store.restoreRoutingConfiguration(preserveMode: true) } catch {
                throw combined(original, error)
            }
            throw original
        }
    }

    func route(to id: UUID) async throws {
        guard !isBusy else { throw AccountStoreError.accountOperationInProgress }
        isBusy = true
        defer { isBusy = false }
        let savedUpstream = try await upstream(id)
        let models = try await manualConfigurationClient.fetchModels(
            domain: savedUpstream.baseURL.absoluteString, key: savedUpstream.key)
        try Task.checkCancellation()
        _ = try RoutedModelCatalog.data(models: models)
        let latest = try await self.upstream(id)
        guard latest == savedUpstream else { throw ManualConfigurationError.staleConfiguration }
        let upstream = RoutingTarget(baseURL: savedUpstream.baseURL, key: savedUpstream.key,
            model: models.first, format: savedUpstream.format, models: models)
        let profile = try await store.profile(id: id)
        if let previous = target {
            let previousModels = modelIDs
            let needsRestart = previousModels != models
                || (previous.upstreamAPIFormat ?? .responses) != (profile.upstreamAPIFormat ?? .responses)
            do {
                try await store.setRoutingTarget(id: id, defaultModel: upstream.model, models: models)
                try await server.updateTarget(upstream)
            } catch {
                let original = error
                do {
                    try await store.setRoutingTarget(id: previous.id,
                        defaultModel: currentUpstream?.model, models: previousModels)
                } catch { throw combined(original, error) }
                throw original
            }
            currentUpstream = upstream
            modelIDs = models
            target = profile
            if needsRestart { requiresManualRestart = true }
            return
        }
        if try await store.routingConfigurationState() != nil { try await store.restoreRoutingConfiguration() }
        _ = try await store.syncActiveCredential(beforeUpdatingProfile: beforeUpdatingProfile)
        do {
            let token = "switcher-local-" + UUID().uuidString + UUID().uuidString
            let port = try await server.start(token: token, target: upstream)
            try await store.beginRoutingConfiguration(targetID: id, port: port, token: token,
                                                      defaultModel: upstream.model, models: models)
            currentUpstream = upstream
            modelIDs = models
            target = profile
        } catch {
            await server.stop()
            throw error
        }
        requiresManualRestart = true
    }

    func stop() async throws {
        guard !isBusy else { throw AccountStoreError.accountOperationInProgress }
        isBusy = true
        defer { isBusy = false }
        guard target != nil else {
            try await store.restoreRoutingConfiguration()
            return
        }
        try await store.restoreRoutingConfiguration()
        await server.stop()
        currentUpstream = nil
        modelIDs = []
        target = nil
        requiresManualRestart = true
    }

    func stopAfterOfficialRecovery() async {
        await server.stop()
        currentUpstream = nil
        modelIDs = []
        target = nil
    }

    func suspendForTermination() async throws {
        guard !isBusy else { throw AccountStoreError.accountOperationInProgress }
        isBusy = true
        defer { isBusy = false }
        try await store.restoreRoutingConfiguration(preserveMode: true)
        await server.stop()
        currentUpstream = nil
        modelIDs = []
        target = nil
    }

    private func combined(_ original: any Error, _ recovery: any Error) -> NSError {
        NSError(
            domain: "CodexAccountSwitcher.Routing", code: 1,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "\(original.localizedDescription) Recovery failed: \(recovery.localizedDescription)"
            ])
    }
}
