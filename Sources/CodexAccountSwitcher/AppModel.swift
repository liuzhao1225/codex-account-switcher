import SwitcherCore
import Combine
import Foundation
import ServiceManagement
import AppKit
import UserNotifications

enum LaunchAtLoginState: Equatable {
    case disabled
    case enabled
    case requiresApproval
    case unavailable

    init(status: SMAppService.Status) {
        switch status {
        case .notRegistered:
            self = .disabled
        case .enabled:
            self = .enabled
        case .requiresApproval:
            self = .requiresApproval
        case .notFound:
            self = .unavailable
        @unknown default:
            self = .unavailable
        }
    }

    var isOn: Bool {
        self == .enabled || self == .requiresApproval
    }
}

@MainActor
final class AppModel: AccountController, @MainActor ObservableObject {
    @Published private(set) var launchAtLoginState: LaunchAtLoginState = .disabled
    @Published private(set) var recoveryNotice: String?
    private var routing: LocalRoutingCoordinator?
    @Published private var isEditingManualConfiguration = false { didSet { onSettledChange?() } }
    private var didCheckLegacyRoute = false
    private var routingPrepared = false
    private var routingPreparation: Task<Void, Never>?
    var routingTarget: AccountProfile? { routing?.target }
    var isRoutingBusy: Bool { isEditingManualConfiguration || (routing?.isBusy ?? false) }
    var displayedRemainingPercent: Int? { routingTarget == nil ? activeRemainingPercent : nil }
    var displayedActiveAccountID: UUID? { routingTarget?.id ?? activeAccountID }
    var onSettledChange: (@MainActor () -> Void)?

    override init(store: AccountStore, codex: any AccountClient, switchService: any SwitchServicing,
                  subscriptionClient: (any SubscriptionClient)? = nil) {
        super.init(store: store, codex: codex, switchService: switchService, subscriptionClient: subscriptionClient)
        onWillChange = { [weak self] in self?.objectWillChange.send() }
        onChange = { [weak self] in self?.onSettledChange?() }
        refreshLaunchAtLoginStatus()
    }

    convenience init(store: AccountStore, codex: any AccountClient, switchService: any SwitchServicing,
                     routing: LocalRoutingCoordinator) {
        self.init(store: store, codex: codex, switchService: switchService)
        self.routing = routing
    }

    static func live() -> AppModel {
        let store = AccountStore()
        let codex = CodexClient()
        let model = AppModel(
            store: store,
            codex: codex,
            switchService: SwitchService(desktop: DesktopController(), store: store, codex: CredentialIdentity(), restartDesktop: false),
            subscriptionClient: LiveSubscriptionClient()
        )
        let routing = LocalRoutingCoordinator(store: store, beforeUpdatingProfile: { home in
            try await codex.stopUsageSession(profileHome: home)
        })
        model.routing = routing
        model.onManualConfigurationFailure = { [weak model] in
            guard let model else { return false }
            do { try await model.performOfficialRecovery(); return true }
            catch { model.reportError(error); return false }
        }
        routing.onAuthenticationFailure = { [weak model] failedTarget in
            guard let model, !model.isMutating, !model.isRoutingBusy else { return }
            let failedID = model.routingTarget?.id
            Task {
                guard let failedID, model.routingTarget?.id == failedID, model.routing?.currentUpstream == failedTarget, !model.isMutating, !model.isRoutingBusy else { return }
                do { try await model.performOfficialRecovery() }
                catch { model.reportError(error) }
            }
        }
        routing.onChange = { [weak model] in
            if model?.routing?.requiresManualRestart == true {
                model?.recoveryNotice = model?.text("manual_restart_required")
            }
            model?.objectWillChange.send()
            model?.onSettledChange?()
        }
        return model
    }

    override func start() async {
        if !routingPrepared {
            routingPrepared = true
            routingPreparation = Task { [weak self] in
                guard let self else { return }
                do { try await routing?.resume() }
                catch {
                    reportError(error)
                    do { try await performOfficialRecovery() } catch { reportError(error) }
                }
            }
        }
        await routingPreparation?.value
        routingPreparation = nil
        await super.start()
        if !didCheckLegacyRoute, routing != nil {
            didCheckLegacyRoute = true
            if routingTarget == nil, let active = accounts.first(where: { $0.id == activeAccountID }),
               active.isManualConfiguration {
                await startRouting(to: active.id)
            }
        }
    }

    func startRouting(to id: UUID) async {
        guard !isMutating, !isAddingAccount, let routing else { return }
        do { try await routing.route(to: id); visibleError = nil }
        catch {
            reportError(error)
            if let failure = error as? LocalRoutingError, case .unavailable = failure {
                do { try await performOfficialRecovery() } catch { reportError(error) }
            }
        }
    }

    func stopRouting() async {
        guard !isMutating, !isAddingAccount else { return }
        do { try await routing?.stop(); visibleError = nil }
        catch { reportError(error) }
    }

    override func switchAccount(to id: UUID) async {
        guard !isRoutingBusy, !isMutating, !isAddingAccount else { return }
        if let account = accounts.first(where: { $0.id == id }), account.isManualConfiguration {
            guard routing != nil else { reportError(ManualConfigurationError.requiresRouting); return }
            await startRouting(to: id)
            return
        }
        if let routing, routing.target != nil {
            do { try await routing.stop() }
            catch { reportError(error); return }
        }
        await super.switchAccount(to: id)
        if activeAccountID == id { recoveryNotice = text("manual_restart_required") }
    }

    override func updateManualConfiguration(id: UUID, name: String, domain: String, key: String,
        modelID: String?, upstreamAPIFormat: UpstreamAPIFormat, note: String? = nil,
        expected: ManualConfigurationDetails? = nil) async throws {
        guard !isRoutingBusy, !isMutating, !isAddingAccount else { throw AccountStoreError.accountOperationInProgress }
        let previous = try await manualConfigurationDetails(id: id)
        _ = try ManualAPIConfiguration(name: name, domain: domain, key: key, modelID: modelID)
        if let expected, expected.profile != previous.profile || expected.key != previous.key {
            throw ManualConfigurationError.staleConfiguration
        }
        if activeAccountID == id && routingTarget == nil && upstreamAPIFormat == .chatCompletions {
            throw ManualConfigurationError.activeDirectFormat
        }
        isEditingManualConfiguration = true
        defer { isEditingManualConfiguration = false }
        let editsActiveDirect = activeAccountID == id && routingTarget == nil
        var saved = false
        do {
            try await super.updateManualConfiguration(id: id, name: name, domain: domain, key: key,
                modelID: modelID, upstreamAPIFormat: upstreamAPIFormat, note: note, expected: expected)
            saved = true
            if routingTarget?.id == id, let routing {
                try await routing.route(to: id)
            }
        } catch {
            let original = error
            do {
                if saved {
                    let profile = previous.profile
                    try await super.updateManualConfiguration(id: id, name: profile.displayName,
                        domain: profile.apiBaseURL ?? "", key: previous.key, modelID: profile.modelID,
                        upstreamAPIFormat: profile.upstreamAPIFormat ?? .responses, note: profile.note ?? "")
                    if routingTarget?.id == id { try await routing?.stop() }
                }
            } catch {
                throw NSError(domain: "CodexAccountSwitcher.Configuration", code: 4, userInfo: [
                    NSLocalizedDescriptionKey: "\(original.localizedDescription) Recovery failed: \(error.localizedDescription)",
                ])
            }
            throw original
        }
        if editsActiveDirect { recoveryNotice = text("manual_restart_required") }
    }

    func repairManualConfiguration(id: UUID) async {
        await startRouting(to: id)
    }

    func recoverCodexAccount() async {
        guard !isMutating, !isRoutingBusy, !isAddingAccount else { return }
        do { try await performOfficialRecovery() }
        catch { reportError(error) }
    }

    private func performOfficialRecovery() async throws {
        guard !isEditingManualConfiguration else { throw AccountStoreError.accountOperationInProgress }
        isEditingManualConfiguration = true
        defer { isEditingManualConfiguration = false }
        try await restoreOfficialAccount()
        await routing?.stopAfterOfficialRecovery()
        recoveryNotice = text("official_account_restored")
    }

    func prepareForTermination() async -> Bool {
        guard !isRoutingBusy, !isMutating else { return false }
        cancelAddingAccount()
        stopBackgroundUsageRefresh()
        await waitForWeeklyUsageRefresh()
        do { try await routing?.suspendForTermination(); return true }
        catch { reportError(error); return false }
    }

    func chooseLowUsageThreshold(_ threshold: Int?) async {
        do {
            if threshold != nil, settings.lowUsageThreshold == nil {
                guard Bundle.main.bundleIdentifier != nil else {
                    showNotificationError(key: "low_usage_app_bundle")
                    return
                }
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
                guard granted else {
                    showNotificationError(key: "low_usage_permission")
                    return
                }
            }
            try await setLowUsageThreshold(threshold)
        } catch {
            reportError(error)
        }
    }

    func postLowUsageNotification(title: String, message: String) {
        Task {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = message
            do {
                try await UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
                )
            } catch {
                reportError(error)
            }
        }
    }

    private func showNotificationError(key: String) {
        visibleError = OperationError(
            stage: nil,
            titleKey: "operation_failed",
            messageKey: key,
            message: text(key),
            underlyingDescription: nil
        )
    }

    var launchesAtLogin: Bool { launchAtLoginState.isOn }
    var launchAtLoginRequiresApproval: Bool { launchAtLoginState == .requiresApproval }
    var launchAtLoginUnavailable: Bool { launchAtLoginState == .unavailable }

    func refreshLaunchAtLoginStatus() {
        let next = LaunchAtLoginState(status: SMAppService.mainApp.status)
        if next != launchAtLoginState {
            launchAtLoginState = next
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            reportError(error)
        }
        refreshLaunchAtLoginStatus()
    }

    func openLoginItemsSettings() { SMAppService.openSystemSettingsLoginItems() }

    func revealResetExpiryLog() {
        if FileManager.default.fileExists(atPath: resetExpiryLogURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([resetExpiryLogURL])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([resetExpiryLogURL.deletingLastPathComponent()])
        }
    }
}
