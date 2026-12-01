import AppKit
import Combine
import Sparkle

@MainActor
final class FrontmostStandardUserDriver: SPUStandardUserDriver {
    private let onPresentWindow: @MainActor () -> Void

    init(
        hostBundle: Bundle,
        delegate: (any SPUStandardUserDriverDelegate)?,
        onPresentWindow: @escaping @MainActor () -> Void
    ) {
        self.onPresentWindow = onPresentWindow
        super.init(hostBundle: hostBundle, delegate: delegate)
    }

    static func shouldPresentUpdateFound(userInitiated: Bool) -> Bool {
        userInitiated
    }

    func focusActiveWindowWithoutCallback() {
        super.showUpdateInFocus()
    }

    override func show(
        _ request: SPUUpdatePermissionRequest,
        reply: @escaping (SUUpdatePermissionResponse) -> Void
    ) {
        super.show(request, reply: reply)
        onPresentWindow()
    }

    override func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        super.showUserInitiatedUpdateCheck(cancellation: cancellation)
        onPresentWindow()
    }

    override func showUpdateFound(
        with appcastItem: SUAppcastItem,
        state: SPUUserUpdateState,
        reply: @escaping (SPUUserUpdateChoice) -> Void
    ) {
        super.showUpdateFound(with: appcastItem, state: state, reply: reply)
        if Self.shouldPresentUpdateFound(userInitiated: state.userInitiated) {
            onPresentWindow()
        }
    }

    override func showUpdateInFocus() {
        super.showUpdateInFocus()
        onPresentWindow()
    }

    override func showDownloadInitiated(cancellation: @escaping () -> Void) {
        super.showDownloadInitiated(cancellation: cancellation)
        onPresentWindow()
    }

    @objc(showReadyToInstallAndRelaunch:)
    override func showReadyToInstallAndRelaunch() async -> SPUUserUpdateChoice {
        let focusTask = Task { @MainActor [weak self] in
            self?.focusActiveWindowWithoutCallback()
            self?.onPresentWindow()
        }
        defer { focusTask.cancel() }
        return await super.showReadyToInstallAndRelaunch()
    }
}

/// Owns only Switcher's update lifecycle; account credentials and Codex stay outside it.
@MainActor
final class AppUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    @Published private(set) var availableVersion: String?
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var isInstalling = false
    @Published private(set) var lastError: String?
    var automaticallyChecks: Bool { updater?.automaticallyChecksForUpdates ?? true }

    var accountOperationInProgress = false {
        didSet {
            if !accountOperationInProgress, let pendingRelaunch {
                self.pendingRelaunch = nil
                pendingRelaunch()
            }
        }
    }

    private var updater: SPUUpdater?
    private var userDriver: FrontmostStandardUserDriver?
    private var observations: [NSKeyValueObservation] = []
    private var pendingRelaunch: (() -> Void)?
    private let presentUpdateWindow: @MainActor (_ focusDriver: @MainActor () -> Void) -> Void
    private let scheduleDeferredFocus: Bool

    init(presentUpdateWindow: (@MainActor (_ focusDriver: @MainActor () -> Void) -> Void)? = nil) {
        if let presentUpdateWindow {
            self.presentUpdateWindow = presentUpdateWindow
            self.scheduleDeferredFocus = false
        } else {
            self.presentUpdateWindow = Self.bringUpdateWindowsToFront(focusDriver:)
            self.scheduleDeferredFocus = true
        }
        super.init()
    }

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development"
    }

    func start() {
        guard updater == nil else { return }
        let driver = FrontmostStandardUserDriver(hostBundle: .main, delegate: self) { [weak self] in
            self?.presentSparkleWindow()
        }
        let updater = SPUUpdater(
            hostBundle: .main,
            applicationBundle: .main,
            userDriver: driver,
            delegate: self
        )
        self.userDriver = driver
        self.updater = updater
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
                MainActor.assumeIsolated { self?.canCheckForUpdates = updater.canCheckForUpdates }
            },
        ]
        do {
            try updater.start()
        } catch {
            lastError = error.localizedDescription
        }
    }

    func checkForUpdates() {
        guard !accountOperationInProgress || isInstalling else { return }
        if !isInstalling {
            lastError = nil
        }
        if scheduleDeferredFocus {
            Self.dismissMenuBarPopoverIfOpen()
        }
        // Sparkle also brings back a pending gentle reminder or active status window through this action.
        updater?.checkForUpdates()
        presentSparkleWindow()
    }

    func setAutomaticallyChecks(_ enabled: Bool) {
        objectWillChange.send()
        updater?.automaticallyChecksForUpdates = enabled
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        availableVersion = update.displayVersionString
        lastError = nil
    }

    func standardUserDriverWillShowModalAlert() {
        presentUpdateWindow({})
    }

    func standardUserDriverWillFinishUpdateSession() {
        availableVersion = nil
        isInstalling = false
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        isInstalling = true
    }

    func updater(
        _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        guard accountOperationInProgress else { return false }
        pendingRelaunch = installHandler
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        isInstalling = false
        let error = error as NSError
        lastError = error.domain == SUSparkleErrorDomain && error.code == SUError.noUpdateError.rawValue
            ? nil : error.localizedDescription
    }

    private func presentSparkleWindow() {
        presentUpdateWindow { [weak self] in
            self?.userDriver?.focusActiveWindowWithoutCallback()
        }
        guard scheduleDeferredFocus else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, Self.hasActiveSparkleWindow else { return }
            self.presentUpdateWindow { [weak self] in
                self?.userDriver?.focusActiveWindowWithoutCallback()
            }
        }
    }

    static func isSparkleWindow(_ window: NSWindow) -> Bool {
        guard let controller = window.windowController else { return false }
        return Bundle(for: type(of: controller)) == Bundle(for: SPUUpdater.self)
    }

    static func dismissMenuBarPopoverIfOpen() {
        guard let app = NSApp,
              app.modalWindow == nil,
              let keyWindow = app.keyWindow,
              !isSparkleWindow(keyWindow),
              keyWindow.level != .statusBar else { return }
        keyWindow.close()
    }

    static func activateApplicationForUpdateUI() {
        guard let app = NSApp else { return }
        // Sparkle's own SPUStandardUserDriver.m notes that -[NSApp activate] can be inconsistent
        // from background/menu-bar apps through macOS 14-26, so invoke both activation paths.
        app.activate(ignoringOtherApps: true)
        app.activate()
    }

    static func bringUpdateWindowsToFront(focusDriver: @MainActor () -> Void) {
        dismissMenuBarPopoverIfOpen()
        focusDriver()
        activateApplicationForUpdateUI()
        guard let app = NSApp else { return }
        for window in app.windows where isSparkleWindow(window) && (window.isVisible || window.isMiniaturized) {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        }
    }

    private static var hasActiveSparkleWindow: Bool {
        NSApp?.windows.contains { isSparkleWindow($0) && ($0.isVisible || $0.isMiniaturized) } ?? false
    }
}
