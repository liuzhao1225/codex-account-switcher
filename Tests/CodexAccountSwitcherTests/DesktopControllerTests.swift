@testable import SwitcherCore
import Foundation
import Testing
@testable import CodexAccountSwitcher

struct DesktopControllerTests {
    @Test func quitWaiterHonorsDefaultTimeoutImmediateExitExpiryAndCancellation() async throws {
        #expect(DesktopQuitWaiter().timeout == .seconds(30))

        // Immediate exit when Desktop is already stopped.
        try await DesktopQuitWaiter(timeout: .zero).wait { false }

        // Reports timeout while Desktop continues running.
        await #expect(throws: DesktopControllerError.didNotExit) {
            try await DesktopQuitWaiter(timeout: .milliseconds(15), pollInterval: .milliseconds(5)).wait { true }
        }

        // Cancellation stops waiting immediately.
        let task = Task { try await DesktopQuitWaiter().wait { true } }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }
}
