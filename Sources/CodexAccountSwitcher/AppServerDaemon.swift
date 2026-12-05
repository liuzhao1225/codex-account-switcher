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

    /// The deadline covers locating the binary as well as the restart itself.
    func restart(codexHome: URL) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await run(codexHome: codexHome) }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw AppServerDaemonError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func run(codexHome: URL) async throws {
        // The daemon lives under the active Codex home, which may differ from the one this app was launched with.
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = codexHome.path
        var launch = try await locator.launchConfigurationAsync(environment: environment)
        launch.environment["CODEX_HOME"] = codexHome.path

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
        let stderrHandle = stderrPipe.fileHandleForReading
        stderrHandle.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { stderr.append(data) }
        }
        defer { stderrHandle.readabilityHandler = nil }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: CodexClientError.processLaunchFailed(error.localizedDescription))
                    return
                }
                if Task.isCancelled { Self.kill(process) }
            }
        } onCancel: {
            Self.kill(process)
        }

        stderrHandle.readabilityHandler = nil
        Self.drainAvailable(stderrHandle, into: stderr)
        guard status == 0 else { throw AppServerDaemonError.failed(status: status, stderr: stderr.text) }
    }

    private static func kill(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        Task {
            try? await Task.sleep(for: .seconds(2))
            if process.isRunning { Darwin.kill(pid, SIGKILL) }
        }
    }

    private static func drainAvailable(_ handle: FileHandle, into output: BoundedOutput) {
        let descriptor = handle.fileDescriptor
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<8 {
            let count = read(descriptor, &buffer, buffer.count)
            if count <= 0 { break }
            output.append(Data(buffer[0..<count]))
        }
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
