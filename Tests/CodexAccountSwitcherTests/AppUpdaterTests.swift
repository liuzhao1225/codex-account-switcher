@testable import SwitcherCore
import AppKit
import Foundation
import Sparkle
import Testing
@testable import CodexAccountSwitcher

@MainActor
struct AppUpdaterTests {
    @Test func successfulBackgroundCheckClearsPreviousNetworkError() throws {
        let (directory, bundle) = try makeTestBundle()
        defer { try? FileManager.default.removeItem(at: directory) }
        let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
        let engine = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: nil)
        let adapter = AppUpdater()

        adapter.updater(engine, didAbortWithError: URLError(.notConnectedToInternet))
        #expect(adapter.lastError != nil)
        adapter.updater(engine, didAbortWithError: NSError(
            domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue)
        ))
        #expect(adapter.lastError == nil)
        adapter.updater(engine, didAbortWithError: URLError(.timedOut))
        #expect(adapter.lastError != nil)
    }

    @Test func userInitiatedUpdatePresentationsBringWindowToFront() async throws {
        let (directory, bundle) = try makeTestBundle()
        defer { try? FileManager.default.removeItem(at: directory) }
        var presentCount = 0
        let driver = FrontmostStandardUserDriver(hostBundle: bundle, delegate: nil) {
            presentCount += 1
        }
        defer { driver.dismissUpdateInstallation() }

        driver.showUserInitiatedUpdateCheck(cancellation: {})
        #expect(presentCount == 1)
        #expect(NSApp.windows.contains { AppUpdater.isSparkleWindow($0) && $0.isVisible })
        #expect(!AppUpdater.isSparkleWindow(NSWindow()))

        driver.showUpdateInFocus()
        #expect(presentCount == 2)

        driver.showDownloadInitiated(cancellation: {})
        #expect(presentCount == 3)

        let readyChoice = Task { @MainActor in
            await driver.showReadyToInstallAndRelaunch()
        }
        for _ in 0..<20 where presentCount < 4 {
            await Task.yield()
            if presentCount < 4 {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(presentCount == 4)

        let installButton = try #require(
            NSApp.windows
                .filter { AppUpdater.isSparkleWindow($0) && $0.isVisible }
                .compactMap { findButton(in: $0.contentView, accessibilityID: "SUStatusInstallAndRelaunch") }
                .first
        )
        // performClick runs a nested AppKit event loop that can leave a CFRunLoopStop pending for the
        // Swift main executor's run loop; the test process then exits 0 without a summary.
        _ = installButton.target?.perform(installButton.action, with: installButton)

        let choice = await readyChoice.value
        #expect(choice == .install)
    }

    @Test func scheduledGentleReminderPolicyDoesNotStealFocus() throws {
        let adapter = AppUpdater()
        #expect(adapter.supportsGentleScheduledUpdateReminders)
        #expect(!adapter.standardUserDriverShouldHandleShowingScheduledUpdate(
            SUAppcastItem.empty(), andInImmediateFocus: true
        ))
        #expect(!adapter.standardUserDriverShouldHandleShowingScheduledUpdate(
            SUAppcastItem.empty(), andInImmediateFocus: false
        ))
        #expect(!FrontmostStandardUserDriver.shouldPresentUpdateFound(userInitiated: false))
        #expect(FrontmostStandardUserDriver.shouldPresentUpdateFound(userInitiated: true))
    }

    @Test func checkForUpdatesAndModalAlertFocusBehavior() throws {
        let (directory, bundle) = try makeTestBundle()
        defer { try? FileManager.default.removeItem(at: directory) }
        let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
        let engine = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: nil)
        var presentCount = 0
        let adapter = AppUpdater(presentUpdateWindow: { _ in
            presentCount += 1
        })

        adapter.accountOperationInProgress = true
        adapter.checkForUpdates()
        #expect(presentCount == 0)

        adapter.updater(
            engine,
            willDownloadUpdate: SUAppcastItem.empty(),
            with: NSMutableURLRequest(url: URL(string: "https://example.test/update.dmg")!)
        )
        #expect(adapter.isInstalling)

        adapter.checkForUpdates()
        #expect(presentCount == 1)

        adapter.standardUserDriverWillShowModalAlert()
        #expect(presentCount == 2)
    }

    private func makeTestBundle() throws -> (directory: URL, bundle: Bundle) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let info: [String: String] = [
            "CFBundleIdentifier": "com.liuzhao.switcher-updater-tests",
            "CFBundleVersion": "7", "CFBundleName": "Updater tests",
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: directory.appending(path: "Info.plist"))
        let bundle = try #require(Bundle(url: directory))
        return (directory, bundle)
    }

    private func findButton(in view: NSView?, accessibilityID: String) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton,
           button.accessibilityIdentifier() == accessibilityID || button.identifier?.rawValue == accessibilityID {
            return button
        }
        for subview in view.subviews {
            if let match = findButton(in: subview, accessibilityID: accessibilityID) {
                return match
            }
        }
        return nil
    }
}
