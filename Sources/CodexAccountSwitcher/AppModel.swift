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
    var onSettledChange: (@MainActor () -> Void)?

    override init(store: AccountStore, codex: any AccountClient, switchService: any SwitchServicing,
                  subscriptionClient: (any SubscriptionClient)? = nil,
                  appServerRestarter: (@Sendable (URL) async throws -> Void)? = nil,
                  activityProbe: @escaping @Sendable () async -> Int? = { 0 },
                  desktopRunningProbe: @escaping @Sendable () async -> Bool = { false },
                  now: @escaping @Sendable () -> Date = { Date() }) {
        super.init(store: store, codex: codex, switchService: switchService,
                   subscriptionClient: subscriptionClient, appServerRestarter: appServerRestarter,
                   activityProbe: activityProbe, desktopRunningProbe: desktopRunningProbe, now: now)
        onWillChange = { [weak self] in self?.objectWillChange.send() }
        onChange = { [weak self] in self?.onSettledChange?() }
        refreshLaunchAtLoginStatus()
    }

    static func live() -> AppModel {
        let store = AccountStore()
        let codex = CodexClient()
        let desktop = DesktopController()
        return AppModel(
            store: store,
            codex: codex,
            switchService: SwitchService(desktop: desktop, store: store, codex: CredentialIdentity()),
            subscriptionClient: LiveSubscriptionClient(),
            appServerRestarter: { try await AppServerDaemon().restart(codexHome: $0) },
            activityProbe: { await CodexActivity.probe() },
            desktopRunningProbe: { desktop.isDesktopRunning }
        )
    }

    func chooseLowUsageThreshold(_ threshold: Int?) async {
        do {
            if threshold != nil, settings.lowUsageThreshold == nil {
                guard try await requestNotificationAuthorization() else { return }
            }
            try await setLowUsageThreshold(threshold)
        } catch {
            reportError(error)
        }
    }

    func chooseAutoSwitchThreshold(_ threshold: Int?) async {
        do {
            if threshold != nil, settings.autoSwitchThreshold == nil, Bundle.main.bundleIdentifier != nil {
                // Notifications only inform about a switch; denied or failed authorization must not block enabling it.
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            }
            try await setAutoSwitchThreshold(threshold)
        } catch {
            reportError(error)
        }
    }

    func chooseAutoSwitchWeeklyThreshold(_ threshold: Int?) async {
        do {
            try await setAutoSwitchWeeklyThreshold(threshold)
        } catch {
            reportError(error)
        }
    }

    private func requestNotificationAuthorization() async throws -> Bool {
        guard Bundle.main.bundleIdentifier != nil else {
            showNotificationError(key: "low_usage_app_bundle")
            return false
        }
        guard try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) else {
            showNotificationError(key: "low_usage_permission")
            return false
        }
        return true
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
