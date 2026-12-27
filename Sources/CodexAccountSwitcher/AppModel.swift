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
                  antigravity: any AntigravityAccountClient = AntigravityClient()) {
        super.init(store: store, codex: codex, switchService: switchService,
                   subscriptionClient: subscriptionClient, antigravity: antigravity)
        onWillChange = { [weak self] in self?.objectWillChange.send() }
        onChange = { [weak self] in self?.onSettledChange?() }
        refreshLaunchAtLoginStatus()
    }

    static func live() -> AppModel {
        let store = AccountStore()
        let codex = CodexClient()
        var service = SwitchService(desktop: DesktopController(), store: store, codex: CredentialIdentity())
        service.afterCodexActivation = {
            guard UserDefaults.standard.bool(forKey: "autoSyncChats") else { return }
            do { _ = try await store.syncLocalChats() }
            catch {
                let message = error.localizedDescription
                await MainActor.run {
                    let alert = NSAlert()
                    alert.messageText = "Account switched. Chat sync failed."
                    alert.informativeText = message
                    alert.runModal()
                }
            }
        }
        return AppModel(
            store: store,
            codex: codex,
            switchService: service,
            subscriptionClient: LiveSubscriptionClient(),
            antigravity: AntigravityClient()
        )
    }

    @Published var autoSyncChats = UserDefaults.standard.bool(forKey: "autoSyncChats") {
        didSet { UserDefaults.standard.set(autoSyncChats, forKey: "autoSyncChats") }
    }

    func confirmChatSync(automatic: Bool = false, restore: Bool = false) {
        let alert = NSAlert()
        alert.messageText = text(restore ? "restore_chats" : automatic ? "auto_sync" : "sync_chats")
        alert.informativeText = text(restore ? "restore_detail" : "sync_detail")
        alert.addButton(withTitle: text("cancel"))
        alert.addButton(withTitle: alert.messageText)
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        if automatic {
            autoSyncChats = true
            return
        }
        Task {
            let result = NSAlert()
            do {
                let count = try await syncChats(using: DesktopController(), restore: restore)
                if restore { autoSyncChats = false }
                result.messageText = text("chat_count") + " " + String(count)
            } catch {
                result.messageText = error.localizedDescription
            }
            result.runModal()
        }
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
