import Foundation
import SwitcherCore

enum AppServerDaemonError: LocalizedError, Sendable {
    case timedOut
    case failed(status: Int32, stderr: String)

    var errorDescription: String? {
        switch self {
        case .timedOut:
            "codex app-server daemon restart did not finish in time."
        case let .failed(status, stderr):
            stderr.isEmpty
                ? "codex app-server daemon restart exited with status \(status)."
                : "codex app-server daemon restart exited with status \(status): \(stderr)"
        }
    }
}

struct AppServerDaemon: Sendable {
    var locator = CodexExecutableLocator()
    var timeout: Duration = .seconds(20)

    func restart() async throws {
        // The daemon being restarted is the one under the user's default CODEX_HOME,
        // not whichever profile this app may have been launched with.
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "CODEX_HOME")
        var launch = try await locator.launchConfigurationAsync(environment: environment)
        launch.environment.removeValue(forKey: "CODEX_HOME")

        let process = Process()
        process.executableURL = launch.executable
        process.arguments = ["app-server", "daemon", "restart"]
        process.environment = launch.environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe

        // A restarted daemon can inherit this pipe and keep it open, so never wait for EOF.
        let stderr = BoundedOutput()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { stderr.append(data) }
        }
        defer { stderrPipe.fileHandleForReading.readabilityHandler = nil }

        let timedOut = TimeoutFlag()
        let watchdog = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            timedOut.set()
            if process.isRunning { process.terminate() }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        defer { watchdog.cancel() }

        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: CodexClientError.processLaunchFailed(error.localizedDescription))
            }
        }

        if timedOut.value { throw AppServerDaemonError.timedOut }
        guard status == 0 else { throw AppServerDaemonError.failed(status: status, stderr: stderr.text) }
    }
}

private final class BoundedOutput: @unchecked Sendable {
    private static let limit = 2048
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock(); defer { lock.unlock() }
        data = Data((data + chunk).suffix(Self.limit))
    }

    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}
