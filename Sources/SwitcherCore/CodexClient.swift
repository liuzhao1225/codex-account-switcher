import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(AppKit)
import AppKit
#endif
#if os(Windows)
import SwitcherPlatform
#endif

public enum JSONValue: Decodable, Sendable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: JSONValue].self))
        }
    }

    public var objectValue: [String: JSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    public var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    public var doubleValue: Double? {
        guard case let .number(value) = self else { return nil }
        return value
    }

    public var intValue: Int? { doubleValue.flatMap(Int.init(exactly:)) }

    public var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    subscript(key: String) -> JSONValue? { objectValue?[key] }
}

private struct RPCRemoteError: Decodable, Sendable {
    let code: Int?
    let message: String
}

private struct RPCEnvelope: Decodable, Sendable {
    let id: Int?
    let method: String?
    let params: JSONValue?
    let result: JSONValue?
    let error: RPCRemoteError?
}

private final class LinePump: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [Data] = []
    private var waiters: [CheckedContinuation<Data?, Never>] = []
    private var isFinished = false
    private let maximumQueuedLines = 256

    init(handle: FileHandle) {
        handle.readabilityHandler = { [weak self] readable in
            guard let self else {
                readable.readabilityHandler = nil
                return
            }
            let data = readable.availableData
            guard !data.isEmpty else {
                // Must clear readabilityHandler on EOF to avoid Darwin EV_EOF spin loops.
                readable.readabilityHandler = nil
                self.finish()
                return
            }
            self.consume(data)
        }
    }

    private func consume(_ data: Data) {
        lock.lock()
        buffer.append(data)
        var parsedLines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = Data(buffer[..<newline])
            buffer.removeSubrange(...newline)
            if !line.isEmpty { parsedLines.append(line) }
        }
        lock.unlock()
        for line in parsedLines {
            deliver(line)
        }
    }

    func next() async -> Data? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if !lines.isEmpty {
                let line = lines.removeFirst()
                lock.unlock()
                continuation.resume(returning: line)
            } else if isFinished {
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    private func deliver(_ line: Data) {
        lock.lock()
        if !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            lock.unlock()
            waiter.resume(returning: line)
        } else {
            if lines.count >= maximumQueuedLines {
                lines.removeFirst(lines.count - maximumQueuedLines + 1)
            }
            lines.append(line)
            lock.unlock()
        }
    }

    func finish() {
        lock.lock()
        guard !isFinished else { lock.unlock(); return }
        isFinished = true
        if !buffer.isEmpty {
            lines.append(buffer)
            buffer.removeAll()
        }
        let pending = waiters
        waiters.removeAll()
        let deliveries = pending.map { _ in lines.isEmpty ? nil : lines.removeFirst() }
        lock.unlock()
        for (waiter, data) in zip(pending, deliveries) { waiter.resume(returning: data) }
    }
}

private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let tailLimit: Int?
    private var buffer = Data()
    private var isFinished = false
    private var waiters: [CheckedContinuation<Data, Never>] = []

    init(handle: FileHandle, tailLimit: Int? = nil) {
        self.handle = handle
        self.tailLimit = tailLimit
        handle.readabilityHandler = { [weak self] readable in
            guard let self else {
                readable.readabilityHandler = nil
                return
            }
            let chunk = readable.availableData
            guard !chunk.isEmpty else {
                readable.readabilityHandler = nil
                self.finish()
                return
            }
            self.lock.lock()
            self.buffer.append(chunk)
            if let tailLimit = self.tailLimit, self.buffer.count > tailLimit {
                self.buffer.removeFirst(self.buffer.count - tailLimit)
            }
            self.lock.unlock()
        }
    }

    func finish() {
        handle.readabilityHandler = nil
        lock.lock()
        guard !isFinished else { lock.unlock(); return }
        isFinished = true
        let snapshot = buffer
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume(returning: snapshot) }
    }

    func data() async -> Data {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isFinished {
                let snapshot = buffer
                lock.unlock()
                continuation.resume(returning: snapshot)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func trimmedUTF8() async -> String {
        String(decoding: await data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private actor JSONRPCSession {
    private static let isolatedArguments = [
        "app-server",
        "-c", "cli_auth_credentials_store=\"file\"",
        "-c", "features.plugins=false",
        "-c", "features.remote_plugin=false",
        "-c", "features.apps=false",
        "-c", "features.shell_snapshot=false",
    ]

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let errorOutput: FileHandle
    private let pump: LinePump
    private let stderrDrain: PipeDrain
    private let decoder = JSONDecoder()
    private var didTimeout = false
    private var pendingNotifications: [RPCEnvelope] = []
    private let stopState = SessionStopState()
    private var didStop = false

    init(executableURL: URL, profileHome: URL, environment inheritedEnvironment: [String: String],
         modelCatalog: URL? = nil) throws {
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = Self.isolatedArguments
        if let modelCatalog {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            let quotedPath = String(decoding: try encoder.encode(modelCatalog.path), as: UTF8.self)
            process.arguments?.append(contentsOf: ["-c", "model_catalog_json=\(quotedPath)"])
        }
        var environment = inheritedEnvironment
        environment["CODEX_HOME"] = profileHome.path
        process.environment = environment
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let pump = LinePump(handle: outputPipe.fileHandleForReading)
        let stderrDrain = PipeDrain(handle: errorPipe.fileHandleForReading, tailLimit: 4_096)
        self.process = process
        input = inputPipe.fileHandleForWriting
        output = outputPipe.fileHandleForReading
        errorOutput = errorPipe.fileHandleForReading
        self.pump = pump
        self.stderrDrain = stderrDrain

        #if canImport(Darwin)
        // Prevent SIGPIPE from terminating the host when a child exits before stdin writes complete.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif

        do {
            try process.run()
        } catch {
            output.readabilityHandler = nil
            errorOutput.readabilityHandler = nil
            throw CodexClientError.processLaunchFailed(error.localizedDescription)
        }
    }

    deinit {
        output.readabilityHandler = nil
        errorOutput.readabilityHandler = nil
        try? input.close()
        if process.isRunning { process.terminate() }
        pump.finish()
        stderrDrain.finish()
    }

    var isRunning: Bool { process.isRunning && !didStop }

    func initialize(timeout: Duration, clientVersion: String) async throws {
        try await send([
            "method": "initialize",
            "id": 0,
            "params": [
                "clientInfo": [
                    "name": "codex_account_switcher",
                    "title": "Codex Account Switcher",
                    "version": clientVersion,
                ],
            ],
        ], timeout: timeout)
        _ = try await response(id: 0, timeout: timeout)
        try await send(["method": "initialized", "params": [:]], timeout: timeout)
    }

    func request(
        method: String,
        id: Int,
        params: [String: Any] = [:],
        timeout: Duration
    ) async throws -> JSONValue {
        try Task.checkCancellation()
        try await send(["method": method, "id": id, "params": params], timeout: timeout)
        let envelope = try await response(id: id, timeout: timeout)
        guard let result = envelope.result else { throw CodexClientError.malformedResponse }
        return result
    }

    func notification(method: String, timeout: Duration) async throws -> JSONValue {
        let envelope = try await receive(
            where: { $0.method == method && $0.id == nil },
            timeout: timeout
        )
        return envelope.params ?? .object([:])
    }

    @discardableResult
    func stop() async -> Bool {
        didStop = true
        output.readabilityHandler = nil
        errorOutput.readabilityHandler = nil
        try? input.close()
        pump.finish()
        stderrDrain.finish()
        let process = process
        return await stopState.stop(isRunning: { process.isRunning }) {
            if process.isRunning { process.terminate() }
            for _ in 0..<100 {
                if !process.isRunning { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            #if canImport(Darwin) || canImport(Glibc)
            if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
            #endif
            for _ in 0..<50 {
                if !process.isRunning { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return !process.isRunning
        }
    }

    private func response(id: Int, timeout: Duration) async throws -> RPCEnvelope {
        try await receive(where: { $0.id == id }, timeout: timeout)
    }

    private func receive(
        where predicate: @escaping @Sendable (RPCEnvelope) -> Bool,
        timeout: Duration
    ) async throws -> RPCEnvelope {
        if let index = pendingNotifications.firstIndex(where: predicate) {
            return pendingNotifications.remove(at: index)
        }
        didTimeout = false
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.triggerTimeout()
            } catch {}
        }
        defer { timeoutTask.cancel() }

        while let line = await pump.next() {
            let message: RPCEnvelope
            do {
                message = try decoder.decode(RPCEnvelope.self, from: line)
            } catch {
                throw CodexClientError.malformedResponse
            }
            if predicate(message) {
                if let error = message.error {
                    throw CodexClientError.remoteError(code: error.code, message: error.message)
                }
                return message
            }
            if message.method == "account/login/completed", message.id == nil {
                pendingNotifications.append(message)
                if pendingNotifications.count > 16 { pendingNotifications.removeFirst() }
            }
        }
        throw await drainClosedConnectionError()
    }

    private func triggerTimeout() async {
        didTimeout = true
        await stop()
    }

    private func send(_ object: [String: Any], timeout: Duration) async throws {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw CodexClientError.malformedResponse
        }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        do {
            try input.write(contentsOf: data)
        } catch {
            throw await closedConnectionError(timeout: timeout)
        }
    }

    private func closedConnectionError(timeout: Duration) async -> CodexClientError {
        if didTimeout { return .timeout }
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.triggerTimeout()
            } catch {}
        }
        defer { timeoutTask.cancel() }
        return await drainClosedConnectionError()
    }

    private func drainClosedConnectionError() async -> CodexClientError {
        if didTimeout { return .timeout }
        let details = await stderrDrain.trimmedUTF8()
        if didTimeout { return .timeout }
        if !details.isEmpty { return .connectionClosedWithDetails(details) }
        return .connectionClosed
    }
}

public struct CodexExecutableLocator: Sendable {
    public let explicitURL: URL?
    private let desktopApplicationURLs: [URL]

    public init(explicitURL: URL? = nil, desktopApplicationURLs: [URL] = [
        URL(fileURLWithPath: "/Applications/Codex.app"),
        URL(fileURLWithPath: "/Applications/ChatGPT.app"),
    ]) {
        self.explicitURL = explicitURL
        self.desktopApplicationURLs = desktopApplicationURLs
    }

    public func locate(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        try locateCandidate(environment: environment).url
    }

    private func locateCandidate(
        environment: [String: String]
    ) throws -> (url: URL, alreadyVerifiedNative: Bool) {
        if let explicitURL, isExecutable(explicitURL.path) {
            return (explicitURL, false)
        }
        let command = environment["CODEX_CLI_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let executable = command.flatMap { $0.isEmpty ? nil : $0 } ?? "codex"
        #if os(Windows)
        if executable.contains("/") || executable.contains("\\") {
            guard URL(fileURLWithPath: executable).path == executable.replacingOccurrences(of: "\\", with: "/")
                    || (executable.count > 2 && executable[executable.index(after: executable.startIndex)] == ":") else {
                throw CodexClientError.executableNotFound
            }
            guard isExecutable(executable) else { throw CodexClientError.executableNotFound }
            return (URL(fileURLWithPath: executable), false)
        }
        for directory in (environment["Path"] ?? environment["PATH"] ?? "").split(separator: ";") {
            let dirURL = URL(fileURLWithPath: String(directory))
            let candidate = dirURL.appendingPathComponent(
                executable.lowercased().hasSuffix(".exe") ? executable : executable + ".exe")
            if isExecutable(candidate.path) { return (candidate, false) }
            // Support standard Windows global npm installations (`codex.cmd` -> `@openai/codex` native binary).
            if executable.caseInsensitiveCompare("codex") == .orderedSame {
                let npmScript = dirURL.appendingPathComponent("node_modules/@openai/codex/bin/codex.js")
                if FileManager.default.fileExists(atPath: dirURL.appendingPathComponent("codex.cmd").path),
                   let native = try? unwrapOfficialNPMLauncher(npmScript) {
                    return (native, true)
                }
            }
        }
        if let local = environment["LOCALAPPDATA"] {
            let bin = URL(fileURLWithPath: local).appendingPathComponent("OpenAI/Codex/bin")
            let versions = (try? FileManager.default.contentsOfDirectory(at: bin,
                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for version in versions.sorted(by: {
                let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left > right
            }) {
                let candidate = version.appendingPathComponent("codex.exe")
                if isExecutable(candidate.path) { return (candidate, false) }
            }
        }
        #else
        if executable.contains("/") {
            guard executable.hasPrefix("/"), isExecutable(executable) else {
                throw CodexClientError.processLaunchFailed("CODEX_CLI_PATH is not executable: \(executable)")
            }
            return (URL(fileURLWithPath: executable), false)
        }
        if let path = environment["PATH"]?
            .split(separator: ":")
            .filter({ $0.hasPrefix("/") })
            .map({ String($0) + "/" + executable })
            .first(where: isExecutable)
        {
            return (URL(fileURLWithPath: path), false)
        }
        #if os(macOS)
        if command == nil || command == "" {
            for applicationURL in desktopApplicationURLs {
                for relativePath in [
                    "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                    "Contents/Resources/codex",
                ] {
                    let bundledCLI = applicationURL.appendingPathComponent(relativePath)
                    if isExecutable(bundledCLI.path) { return (bundledCLI, false) }
                }
            }
        }
        #endif
        #endif
        throw CodexClientError.executableNotFound
    }

    @available(*, deprecated, renamed: "launchConfigurationAsync")
    public func launchConfiguration(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        requireDirectExecutable: Bool = false
    ) throws -> (executable: URL, environment: [String: String]) {
        var environment = environment
        #if !os(Windows)
        if explicitURL == nil {
            do {
                let resolved = try Self.readLoginShellEnvironmentSync(environment: environment)
                environment["PATH"] = resolved.path
                environment["CODEX_CLI_PATH"] = resolved.codexCLIPath
            } catch {
                environment = Self.fallbackEnvironment(environment)
            }
        }
        #endif
        return try finalizeLaunchConfiguration(environment: environment, requireDirectExecutable: requireDirectExecutable)
    }

    public func launchConfigurationAsync(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        requireDirectExecutable: Bool = false,
        shellTimeout: Duration = .seconds(5)
    ) async throws -> (executable: URL, environment: [String: String]) {
        var environment = environment
        #if !os(Windows)
        if explicitURL == nil {
            do {
                let resolved = try await Self.readLoginShellEnvironmentAsync(environment: environment, timeout: shellTimeout)
                environment["PATH"] = resolved.path
                environment["CODEX_CLI_PATH"] = resolved.codexCLIPath
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                environment = Self.fallbackEnvironment(environment)
            }
        }
        #endif
        return try finalizeLaunchConfiguration(environment: environment, requireDirectExecutable: requireDirectExecutable)
    }

    private func finalizeLaunchConfiguration(
        environment: [String: String],
        requireDirectExecutable: Bool
    ) throws -> (executable: URL, environment: [String: String]) {
        let located = try locateCandidate(environment: environment)
        if located.alreadyVerifiedNative {
            return (located.url, environment)
        }
        if let native = try unwrapOfficialLauncher(located.url) {
            return (native, environment)
        }
        return (requireDirectExecutable ? try checkedNativeExecutable(located.url) : located.url, environment)
    }

    #if !os(Windows)
    /// A slow or broken login-shell profile (e.g. a conda hook stalling under launchd) must not make
    /// every launch fail: use the inherited environment plus the install dirs a GUI app's minimal PATH lacks.
    private static func fallbackEnvironment(_ environment: [String: String]) -> [String: String] {
        var environment = environment
        var entries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in ["/opt/homebrew/bin", "/usr/local/bin"] where !entries.contains(dir) { entries.append(dir) }
        environment["PATH"] = entries.joined(separator: ":")
        return environment
    }

    private static func parseShellFields(_ bytes: Data, status: Int32) throws -> (path: String, codexCLIPath: String) {
        let fields = String(decoding: bytes, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false)
        guard status == 0, fields.count >= 4 else {
            throw CodexClientError.processLaunchFailed("Could not read the login shell's Codex path.")
        }
        return (String(fields[fields.count - 3]), String(fields[fields.count - 2]))
    }

    private static func readLoginShellEnvironmentSync(environment: [String: String]) throws -> (path: String, codexCLIPath: String) {
        let shell = Process()
        let output = Pipe()
        shell.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh")
        shell.arguments = ["-l", "-c", "printf '\\0%s\\0%s\\0' \"$PATH\" \"$CODEX_CLI_PATH\""]
        shell.environment = environment
        shell.standardOutput = output
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        shell.waitUntilExit()
        return try parseShellFields(bytes, status: shell.terminationStatus)
    }

    private static func readLoginShellEnvironmentAsync(
        environment: [String: String],
        timeout: Duration
    ) async throws -> (path: String, codexCLIPath: String) {
        try Task.checkCancellation()
        let shell = Process()
        let output = Pipe()
        let handle = output.fileHandleForReading
        shell.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh")
        shell.arguments = ["-l", "-c", "printf '\\0%s\\0%s\\0' \"$PATH\" \"$CODEX_CLI_PATH\""]
        shell.environment = environment
        shell.standardOutput = output
        shell.standardError = FileHandle.nullDevice

        let drain = PipeDrain(handle: handle)
        let state = ShellRunState()
        let timeoutTask = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            state.markTimedOut()
            drain.finish()
            Self.terminateProcessTreeAware(shell)
        }
        defer { timeoutTask.cancel() }

        return try await withTaskCancellationHandler {
            let status: Int32 = try await withCheckedThrowingContinuation { continuation in
                guard state.beginLaunch(continuation: continuation) else {
                    drain.finish()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                shell.terminationHandler = { finished in
                    state.complete(with: .success(finished.terminationStatus))
                }
                do {
                    try shell.run()
                } catch {
                    shell.terminationHandler = nil
                    drain.finish()
                    state.complete(with: .failure(CodexClientError.processLaunchFailed(error.localizedDescription)))
                }
            }
            if state.didTimeOut { throw CodexClientError.timeout }
            try Task.checkCancellation()
            let bytes = await drain.data()
            if state.didTimeOut { throw CodexClientError.timeout }
            try Task.checkCancellation()
            return try parseShellFields(bytes, status: status)
        } onCancel: {
            state.markCancelled()
            drain.finish()
            Task.detached { Self.terminateProcessTreeAware(shell) }
        }
    }

    private static func terminateProcessTreeAware(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = ContinuousClock.now + .milliseconds(100)
        while process.isRunning, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        if process.isRunning { _ = kill(process.processIdentifier, SIGKILL) }
    }
    #endif

    /// Unwraps official Codex wrapper scripts (`@openai/codex` `bin/codex.js` or Desktop's
    /// `Contents/Resources/codex-cli/bin/codex`) to their underlying native binary so process
    /// lifecycle management tracks the actual `codex` process directly.
    private func unwrapOfficialLauncher(_ executable: URL) throws -> URL? {
        let resolved = executable.resolvingSymlinksInPath().standardizedFileURL
        if resolved.lastPathComponent == "codex",
           resolved.deletingLastPathComponent().lastPathComponent == "bin",
           resolved.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "codex-cli" {
            let bundled = resolved
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("CodexCLI.app/Contents/MacOS/codex")
            if isExecutable(bundled.path) {
                return try checkedNativeExecutable(bundled)
            }
        }
        return try unwrapOfficialNPMLauncher(executable)
    }

    private func unwrapOfficialNPMLauncher(_ executable: URL) throws -> URL? {
        let resolved = executable.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.lastPathComponent == "codex.js",
              resolved.deletingLastPathComponent().lastPathComponent == "bin" else {
            return nil
        }
        let root = resolved.deletingLastPathComponent().deletingLastPathComponent()
        guard let data = try? Data(contentsOf: root.appendingPathComponent("package.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              manifest["name"] as? String == "@openai/codex",
              let bin = manifest["bin"] as? [String: Any],
              let entry = bin["codex"] as? String,
              root.appendingPathComponent(entry).resolvingSymlinksInPath().standardizedFileURL == resolved else {
            return nil
        }
        let (package, triple, name) = try npmPlatform()
        var vendor = root.appendingPathComponent("vendor")
        var directory = root.standardizedFileURL
        for _ in 0..<256 {
            if directory.lastPathComponent != "node_modules" {
                let dependency = directory.appendingPathComponent("node_modules/\(package)")
                if FileManager.default.fileExists(atPath: dependency.appendingPathComponent("package.json").path) {
                    vendor = dependency.appendingPathComponent("vendor")
                    break
                }
            }
            if directory.path == "/" { break }
            let parent = directory.deletingLastPathComponent().standardizedFileURL
            if parent.path == directory.path { break }
            directory = parent
        }
        for folder in ["bin", "codex"] {
            let native = vendor.appendingPathComponent("\(triple)/\(folder)/\(name)")
            if isExecutable(native.path) {
                return try checkedNativeExecutable(native.resolvingSymlinksInPath())
            }
        }
        throw CodexClientError.processLaunchFailed("The official Codex npm package is missing its native executable.")
    }

    private func checkedNativeExecutable(_ executable: URL) throws -> URL {
        let resolved = executable.resolvingSymlinksInPath()
        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }
        let prefix = Array(try handle.read(upToCount: 4) ?? Data())
        let machHeaders: [[UInt8]] = [
            [0xfe, 0xed, 0xfa, 0xce], [0xce, 0xfa, 0xed, 0xfe],
            [0xfe, 0xed, 0xfa, 0xcf], [0xcf, 0xfa, 0xed, 0xfe],
            [0xca, 0xfe, 0xba, 0xbe], [0xbe, 0xba, 0xfe, 0xca],
            [0xca, 0xfe, 0xba, 0xbf], [0xbf, 0xba, 0xfe, 0xca],
        ]
        let isNative = machHeaders.contains(prefix) || prefix == [0x7f, 0x45, 0x4c, 0x46]
            || prefix.starts(with: [0x4d, 0x5a])
        guard isNative else {
            throw CodexClientError.processLaunchFailed("Credential renewal requires a native Codex executable or its official npm launcher.")
        }
        return resolved
    }

    private func npmPlatform() throws -> (package: String, triple: String, name: String) {
        #if arch(arm64)
        let cpu = "arm64"
        let machine = "aarch64"
        #elseif arch(x86_64)
        let cpu = "x64"
        let machine = "x86_64"
        #else
        throw CodexClientError.processLaunchFailed("Unsupported Codex npm architecture.")
        #endif
        #if os(macOS)
        return ("@openai/codex-darwin-\(cpu)", "\(machine)-apple-darwin", "codex")
        #elseif os(Windows)
        return ("@openai/codex-win32-\(cpu)", "\(machine)-pc-windows-msvc", "codex.exe")
        #elseif os(Linux)
        return ("@openai/codex-linux-\(cpu)", "\(machine)-unknown-linux-musl", "codex")
        #else
        throw CodexClientError.processLaunchFailed("Unsupported Codex npm platform.")
        #endif
    }

    func isExecutable(_ path: String) -> Bool {
        #if os(Windows)
        var isDirectory: ObjCBool = false
        return path.lowercased().hasSuffix(".exe")
            && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        #else
        FileManager.default.isExecutableFile(atPath: path)
        #endif
    }
}

#if !os(Windows)
private final class ShellRunState: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Int32, any Error>?
    private var timedOut = false
    private var cancelled = false

    var didTimeOut: Bool {
        lock.lock()
        defer { lock.unlock() }
        return timedOut
    }

    func markTimedOut() {
        lock.lock()
        timedOut = true
        lock.unlock()
    }

    func markCancelled() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func beginLaunch(continuation: CheckedContinuation<Int32, any Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        self.continuation = continuation
        return true
    }

    func complete(with result: Result<Int32, any Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}
#endif

private actor LaunchConfigurationCache {
    private struct Entry {
        let executable: URL
        let environment: [String: String]
        let resolvedAt: ContinuousClock.Instant
    }

    private var cached: Entry?
    private let ttl: Duration = .seconds(300)

    func resolve(
        using locator: CodexExecutableLocator,
        environment: [String: String]? = nil,
        requireDirectExecutable: Bool
    ) async throws -> (executable: URL, environment: [String: String]) {
        if locator.explicitURL != nil {
            return try await locator.launchConfigurationAsync(
                environment: environment ?? ProcessInfo.processInfo.environment,
                requireDirectExecutable: requireDirectExecutable
            )
        }
        if !requireDirectExecutable,
           let cached,
           ContinuousClock.now - cached.resolvedAt < ttl,
           locator.isExecutable(cached.executable.path) {
            return (cached.executable, cached.environment)
        }
        let fresh = try await locator.launchConfigurationAsync(
            environment: environment ?? ProcessInfo.processInfo.environment,
            requireDirectExecutable: requireDirectExecutable
        )
        if !requireDirectExecutable {
            cached = Entry(executable: fresh.executable, environment: fresh.environment, resolvedAt: .now)
        }
        return fresh
    }
}

public enum ResetCreditOutcome: String, Codable, Sendable {
    case reset, nothingToReset, noCredit, alreadyRedeemed
}

public protocol AccountClient: CodexIdentityReading {
    func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage
    func stopUsageSessions() async throws
    func stopUsageSession(profileHome: URL) async throws
    func forgetUsageSession(profileHome: URL) async throws
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome
    func refreshIdentity(profileHome: URL) async throws -> AccountIdentity
    func login(profileHome: URL) async throws -> AccountIdentity
}

extension AccountClient {
    public func stopUsageSessions() async throws {}
    public func stopUsageSession(profileHome: URL) async throws { try await stopUsageSessions() }
    public func forgetUsageSession(profileHome: URL) async throws { try await stopUsageSession(profileHome: profileHome) }

    public func refreshIdentity(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.identityUnavailable
    }
}

public struct CodexClient: AccountClient {
    public let locator: CodexExecutableLocator
    public let requestTimeout: Duration
    public let clientVersion: String
    private let usageSessions: UsageSessions
    private let launchCache = LaunchConfigurationCache()
    private let baseEnvironment: [String: String]?
    private let openBrowser: @Sendable (URL) async throws -> Void

    public init(
        locator: CodexExecutableLocator = .init(),
        requestTimeout: Duration = .seconds(20),
        clientVersion: String = SwitcherVersion.current,
        usageSessionIdleTimeout: Duration = .seconds(90),
        openBrowser: @escaping @Sendable (URL) async throws -> Void = CodexClient.defaultOpenBrowser
    ) {
        self.usageSessions = UsageSessions(idleTimeout: usageSessionIdleTimeout)
        self.locator = locator
        self.requestTimeout = requestTimeout
        self.clientVersion = clientVersion
        self.baseEnvironment = nil
        self.openBrowser = openBrowser
    }

    init(
        locator: CodexExecutableLocator = .init(),
        requestTimeout: Duration = .seconds(20),
        clientVersion: String = SwitcherVersion.current,
        usageSessionIdleTimeout: Duration = .seconds(90),
        environment: [String: String],
        openBrowser: @escaping @Sendable (URL) async throws -> Void = CodexClient.defaultOpenBrowser
    ) {
        self.usageSessions = UsageSessions(idleTimeout: usageSessionIdleTimeout)
        self.locator = locator
        self.requestTimeout = requestTimeout
        self.clientVersion = clientVersion
        self.baseEnvironment = environment
        self.openBrowser = openBrowser
    }

    public static func isSafeSignInURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        return scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)
    }

    @Sendable
    public static func defaultOpenBrowser(_ url: URL) async throws {
        guard isSafeSignInURL(url) else {
            throw CodexClientError.loginFailed("Unsupported sign-in URL.")
        }
        #if canImport(AppKit)
        guard await MainActor.run(body: { NSWorkspace.shared.open(url) }) else {
            throw CodexClientError.loginFailed("The sign-in page could not be opened.")
        }
        #else
        throw CodexClientError.loginFailed("A native browser adapter is required.")
        #endif
    }

    public func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        let result = try await withSession(profileHome: profileHome, useProfileAuthenticationOnly: true) { session in
            try await session.request(
                method: "account/read",
                id: 1,
                params: ["refreshToken": false],
                timeout: requestTimeout
            )
        }
        return try parseIdentity(result, profileHome: profileHome)
    }

    public func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage {
        let worker = await usageSessions.worker(for: profileHome)
        let locator = locator
        let launchCache = launchCache
        let baseEnvironment = baseEnvironment
        let result = try await worker.read(
            resolveLaunch: {
                let launch = try await launchCache.resolve(
                    using: locator,
                    environment: baseEnvironment,
                    requireDirectExecutable: false
                )
                return (launch.executable, Self.profileEnvironment(launch.environment))
            },
            timeout: requestTimeout,
            clientVersion: clientVersion
        )
        let availableCount = result["rateLimitResetCredits"]?["availableCount"]?.intValue
        let credits: [BankedResetCredit]?
        switch result["rateLimitResetCredits"]?["credits"] {
        case let .array(rows):
            credits = try rows.map { row in
                guard let id = row["id"]?.stringValue, !id.isEmpty,
                      let status = row["status"]?.stringValue,
                      let resetType = row["resetType"]?.stringValue else {
                    throw CodexClientError.malformedResponse
                }
                let expiresAt: Date?
                switch row["expiresAt"] {
                case .none, .null: expiresAt = nil
                case let .number(seconds) where seconds.isFinite:
                    expiresAt = Date(timeIntervalSince1970: seconds)
                default: throw CodexClientError.malformedResponse
                }
                return BankedResetCredit(id: id, status: status, resetType: resetType, expiresAt: expiresAt)
            }
        case .none, .null: credits = nil
        default: throw CodexClientError.malformedResponse
        }
        return try WeeklyUsageNormalizer.normalize(
            parseWindows(result),
            resetCreditsRemaining: availableCount.flatMap { $0 >= 0 ? $0 : nil },
            resetCredits: credits
        )
    }

    public func refreshIdentity(profileHome: URL) async throws -> AccountIdentity {
        let worker = await usageSessions.worker(for: profileHome)
        let result = try await worker.withStoppedSession {
            try await withSession(profileHome: profileHome, requireDirectExecutable: true,
                                  useProfileAuthenticationOnly: true) { session in
                try await session.request(method: "account/read", id: 1,
                                          params: ["refreshToken": true], timeout: requestTimeout)
            }
        }
        return try parseIdentity(result, profileHome: profileHome)
    }

    public func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        let worker = await usageSessions.worker(for: profileHome)
        let result = try await worker.withStoppedSession {
            try await withSession(profileHome: profileHome, useProfileAuthenticationOnly: true) { session in
                try await session.request(
                    method: "account/rateLimitResetCredit/consume", id: 1,
                    params: ["creditId": creditID, "idempotencyKey": idempotencyKey],
                    timeout: requestTimeout
                )
            }
        }
        guard let value = result["outcome"]?.stringValue,
              let outcome = ResetCreditOutcome(rawValue: value) else {
            throw CodexClientError.malformedResponse
        }
        return outcome
    }

    public func login(profileHome: URL) async throws -> AccountIdentity {
        try await withSession(profileHome: profileHome) { session in
            let start = try await session.request(
                method: "account/login/start",
                id: 1,
                params: [
                    "type": "chatgpt",
                    "useHostedLoginSuccessPage": true,
                    "appBrand": "codex",
                ],
                timeout: requestTimeout
            )
            guard let authURLString = start["authUrl"]?.stringValue,
                  let authURL = URL(string: authURLString)
            else {
                throw CodexClientError.malformedResponse
            }
            try await openBrowser(authURL)

            let completion = try await session.notification(
                method: "account/login/completed",
                timeout: .seconds(600)
            )
            guard completion["success"]?.boolValue == true else {
                throw CodexClientError.loginFailed(
                    completion["error"]?.stringValue ?? "The sign-in did not complete."
                )
            }
            let identityValue = try await session.request(
                method: "account/read",
                id: 2,
                params: ["refreshToken": false],
                timeout: requestTimeout
            )
            return try parseIdentity(identityValue, profileHome: profileHome)
        }
    }

    public func stopUsageSessions() async throws {
        try await usageSessions.stop()
    }

    public func stopUsageSession(profileHome: URL) async throws {
        try await usageSessions.stop(for: profileHome)
    }

    public func forgetUsageSession(profileHome: URL) async throws {
        try await usageSessions.forget(for: profileHome)
    }

    var usageSessionCount: Int { get async { await usageSessions.count } }

    private func withSession<T: Sendable>(
        profileHome: URL,
        requireDirectExecutable: Bool = false,
        useProfileAuthenticationOnly: Bool = false,
        operation: (JSONRPCSession) async throws -> T
    ) async throws -> T {
        let launch = try await launchCache.resolve(
            using: locator,
            environment: baseEnvironment,
            requireDirectExecutable: requireDirectExecutable
        )
        let environment = useProfileAuthenticationOnly
            ? Self.profileEnvironment(launch.environment)
            : launch.environment
        let session = try JSONRPCSession(executableURL: launch.executable, profileHome: profileHome,
                                         environment: environment)
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await session.initialize(timeout: requestTimeout, clientVersion: clientVersion)
                let result = try await operation(session)
                guard await session.stop() else { throw CodexClientError.timeout }
                try Task.checkCancellation()
                return result
            } catch {
                await session.stop()
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            Task { await session.stop() }
        }
    }

    static func profileEnvironment(_ environment: [String: String]) -> [String: String] {
        // Isolate saved-profile RPCs from inherited credential or endpoint overrides.
        let overrides: Set<String> = [
            "CODEX_API_KEY",
            "CODEX_ACCESS_TOKEN",
            "OPENAI_API_KEY",
            "OPENAI_BASE_URL",
            "OPENAI_FEDERATION_RULE_ID",
            "OPENAI_IDENTITY_TOKEN_FILE",
            "CODEX_SQLITE_HOME",
            "CODEX_REFRESH_TOKEN_URL_OVERRIDE",
            "CODEX_REVOKE_TOKEN_URL_OVERRIDE",
        ]
        return environment.filter { !overrides.contains($0.key.uppercased()) }
    }

    private func parseIdentity(_ value: JSONValue, profileHome: URL) throws -> AccountIdentity {
        guard let account = value["account"]?.objectValue else {
            throw CodexClientError.identityUnavailable
        }
        var accountID = account["accountId"]?.stringValue
            ?? account["accountID"]?.stringValue
            ?? account["chatgptAccountId"]?.stringValue
            ?? account["id"]?.stringValue
        let email = account["email"]?.stringValue
        if accountID == nil, let credential = try CredentialIdentity.read(from: profileHome) {
            if let email, let credentialEmail = credential.email,
               email.caseInsensitiveCompare(credentialEmail) != .orderedSame {
                throw CodexClientError.identityUnavailable
            }
            accountID = credential.accountID
        }
        guard accountID != nil || email != nil else {
            throw CodexClientError.identityUnavailable
        }
        return AccountIdentity(accountID: accountID, email: email)
    }

    private func parseWindows(_ value: JSONValue) -> [RateLimitWindow] {
        guard let bucket = value["rateLimitsByLimitId"]?["codex"] ?? value["rateLimits"] else {
            return []
        }
        return [bucket["primary"], bucket["secondary"]].compactMap(parseWindow)
    }

    private func parseWindow(_ value: JSONValue?) -> RateLimitWindow? {
        guard let value,
              let used = value["usedPercent"]?.doubleValue,
              let duration = value["windowDurationMins"]?.intValue
                ?? value["durationMinutes"]?.intValue,
              let reset = value["resetsAt"]?.doubleValue
        else {
            return nil
        }
        return RateLimitWindow(
            usedPercent: used,
            windowDurationMins: duration,
            resetsAt: reset
        )
    }
}

// One serialized quota channel per profile with genuine idle expiration between 5-minute polls.
private actor UsageSessions {
    private struct ExecutableFingerprint: Hashable, Sendable {
        let url: URL
        let modified: Date?
        let size: UInt64?

        init(url: URL) {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            self.url = resolved
            let values = try? FileManager.default.attributesOfItem(atPath: resolved.path)
            modified = values?[.modificationDate] as? Date
            size = (values?[.size] as? NSNumber)?.uint64Value
        }
    }

    private var workers: [URL: UsageSession] = [:]
    private var rejectedCatalogExecutables: Set<ExecutableFingerprint> = []
    private let idleTimeout: Duration

    init(idleTimeout: Duration) { self.idleTimeout = idleTimeout }

    func worker(for home: URL) -> UsageSession {
        let key = home.standardizedFileURL
        if let worker = workers[key] { return worker }
        let worker = UsageSession(
            home: key,
            idleTimeout: idleTimeout,
            shouldUseModelCatalog: { [weak self] executable in
                await self?.shouldUseModelCatalog(for: executable) ?? true
            },
            markModelCatalogRejected: { [weak self] executable in
                await self?.markModelCatalogRejected(for: executable)
            }
        )
        workers[key] = worker
        return worker
    }

    private func shouldUseModelCatalog(for executable: URL) -> Bool {
        !rejectedCatalogExecutables.contains(ExecutableFingerprint(url: executable))
    }

    private func markModelCatalogRejected(for executable: URL) {
        rejectedCatalogExecutables.insert(ExecutableFingerprint(url: executable))
    }

    var count: Int { workers.count }

    func stop(for home: URL) async throws {
        try await workers[home.standardizedFileURL]?.stop()
    }

    func forget(for home: URL) async throws {
        let key = home.standardizedFileURL
        guard let worker = workers[key] else { return }
        try await worker.retire()
        if workers[key] === worker { workers.removeValue(forKey: key) }
    }

    func stop() async throws {
        let snapshot = Array(workers.values)
        var firstError: (any Error)?
        await withTaskGroup(of: (any Error)?.self) { group in
            for worker in snapshot {
                group.addTask {
                    do { try await worker.stop(); return nil }
                    catch { return error }
                }
            }
            for await error in group { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }
}

private actor UsageSession {
    private static let modelCatalogFilename = "switcher-quota-model-catalog.json"

    // App-server requires one model in a local catalog. Quota sessions never run inference.
    // Includes legacy required ModelInfo fields (`base_instructions`,
    // `supports_reasoning_summaries`, `supports_parallel_tool_calls`) for Codex CLI 0.107.0–0.147.0;
    // newer Codex CLIs ignore unknown ModelInfo fields.
    private static let modelCatalog = Data("""
        {"models":[{
            "slug":"switcher-quota-only",
            "display_name":"Quota only",
            "base_instructions":"",
            "supported_reasoning_levels":[],
            "shell_type":"disabled",
            "visibility":"hide",
            "supported_in_api":false,
            "priority":0,
            "supports_reasoning_summaries":false,
            "support_verbosity":false,
            "truncation_policy":{"mode":"tokens","limit":1},
            "supports_parallel_tool_calls":false,
            "experimental_supported_tools":[]
        }]}
        """.utf8)

    private let home: URL
    private let idleTimeout: Duration
    private let shouldUseModelCatalog: @Sendable (URL) async -> Bool
    private let markModelCatalogRejected: @Sendable (URL) async -> Void
    private var session: JSONRPCSession?
    private var credential: Data?
    private var executable: URL?
    private var tail: Task<Void, Never>?
    private var idleTask: Task<Void, Never>?
    private var generation = 0
    private var nextID = 1
    private var retired = false

    init(
        home: URL,
        idleTimeout: Duration,
        shouldUseModelCatalog: @escaping @Sendable (URL) async -> Bool,
        markModelCatalogRejected: @escaping @Sendable (URL) async -> Void
    ) {
        self.home = home
        self.idleTimeout = idleTimeout
        self.shouldUseModelCatalog = shouldUseModelCatalog
        self.markModelCatalogRejected = markModelCatalogRejected
    }

    func read(
        resolveLaunch: @escaping @Sendable () async throws -> (executable: URL, environment: [String: String]),
        timeout: Duration,
        clientVersion: String
    ) async throws -> JSONValue {
        let previous = tail
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await self.performRead(resolveLaunch: resolveLaunch, timeout: timeout, clientVersion: clientVersion)
        }
        tail = Task { _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    func stop() async throws {
        let previous = tail
        let task = Task {
            await previous?.value
            try await self.close()
        }
        tail = Task { _ = await task.result }
        try await task.value
    }

    func withStoppedSession<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            guard !self.retired else { throw CodexClientError.connectionClosed }
            try await self.close()
            return try await operation()
        }
        tail = Task { _ = await task.result }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func retire() async throws {
        let previous = tail
        let task = Task {
            await previous?.value
            try await self.close()
            self.retired = true
        }
        tail = Task { _ = await task.result }
        try await task.value
    }

    private func cleanup(after error: any Error) async throws -> Never {
        try await SessionFailure.finish(error, cancelled: Task.isCancelled || error is CancellationError) {
            try await self.close()
        }
    }

    private func close() async throws {
        idleTask?.cancel()
        idleTask = nil
        generation += 1
        if let session {
            guard await session.stop() else { throw CodexClientError.timeout }
        }
        session = nil
        credential = nil
        executable = nil
    }

    private func performRead(
        resolveLaunch: @Sendable () async throws -> (executable: URL, environment: [String: String]),
        timeout: Duration,
        clientVersion: String
    ) async throws -> JSONValue {
        guard !retired else { throw CodexClientError.connectionClosed }
        idleTask?.cancel()
        let currentCredential: Data?
        do {
            currentCredential = try readCredential()
        } catch {
            try await close()
            throw error
        }
        // Only tear down or resolve launch configuration when opening/replacing a session.
        if let existing = session {
            let running = await existing.isRunning
            let binaryStillExists = executable.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            if credential != currentCredential || !running || !binaryStillExists {
                try await close()
            }
        }
        if session == nil {
            let launch = try await resolveLaunch()
            let useModelCatalog = await shouldUseModelCatalog(launch.executable)
            do {
                try await openSession(
                    launch: launch,
                    currentCredential: currentCredential,
                    useModelCatalog: useModelCatalog,
                    timeout: timeout,
                    clientVersion: clientVersion
                )
            } catch {
                guard useModelCatalog,
                      !Task.isCancelled,
                      !(error is CancellationError),
                      Self.isModelCatalogRejection(error)
                else {
                    try await cleanup(after: error)
                }
                try await close()
                try Task.checkCancellation()
                let retryCredential = try readCredential()
                do {
                    try await openSession(
                        launch: launch,
                        currentCredential: retryCredential,
                        useModelCatalog: false,
                        timeout: timeout,
                        clientVersion: clientVersion
                    )
                    await markModelCatalogRejected(launch.executable)
                } catch {
                    try await cleanup(after: error)
                }
            }
        }
        guard let session else { throw CodexClientError.connectionClosed }
        let id = nextID
        nextID += 1
        do {
            let value = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await session.request(method: "account/rateLimits/read", id: id, timeout: timeout)
            } onCancel: { Task { await session.stop() } }
            generation += 1
            let token = generation
            let idleTimeout = idleTimeout
            idleTask = Task { [weak self] in
                do { try await Task.sleep(for: idleTimeout) } catch { return }
                await self?.expire(generation: token)
            }
            return value
        } catch {
            try await cleanup(after: error)
        }
    }

    private func openSession(
        launch: (executable: URL, environment: [String: String]),
        currentCredential: Data?,
        useModelCatalog: Bool,
        timeout: Duration,
        clientVersion: String
    ) async throws {
        let catalog = useModelCatalog ? try writeModelCatalogIfNeeded() : nil
        let opened = try JSONRPCSession(
            executableURL: launch.executable,
            profileHome: home,
            environment: launch.environment,
            modelCatalog: catalog
        )
        session = opened
        executable = launch.executable
        credential = currentCredential
        try await withTaskCancellationHandler {
            try await opened.initialize(timeout: timeout, clientVersion: clientVersion)
        } onCancel: { Task { await opened.stop() } }
    }

    private func writeModelCatalogIfNeeded() throws -> URL {
        let catalog = home.appendingPathComponent(Self.modelCatalogFilename)
        if (try? Data(contentsOf: catalog)) != Self.modelCatalog {
            #if os(Windows)
            let writeError = Self.modelCatalog.withUnsafeBytes { buffer in
                switcher_atomic_write(catalog.path, buffer.baseAddress, buffer.count)
            }
            guard writeError == 0 else {
                throw NSError(domain: "CodexAccountSwitcher.Windows", code: Int(writeError), userInfo: [
                    NSLocalizedDescriptionKey: "Windows could not write quota model catalog (error \(writeError)).",
                ])
            }
            #else
            try Self.modelCatalog.write(to: catalog, options: .atomic)
            #endif
        }
        return catalog
    }

    private static func isModelCatalogRejection(_ error: any Error) -> Bool {
        guard case let CodexClientError.connectionClosedWithDetails(details) = error else {
            return false
        }
        if details.localizedCaseInsensitiveContains(modelCatalogFilename) {
            return true
        }
        guard details.localizedCaseInsensitiveContains("model_catalog_json") else {
            return false
        }
        return details.localizedCaseInsensitiveContains("failed to parse")
            || details.localizedCaseInsensitiveContains("must contain at least one model")
            || details.localizedCaseInsensitiveContains("unknown field")
    }

    private func readCredential() throws -> Data? {
        let url = home.appendingPathComponent("auth.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    private func expire(generation token: Int) async {
        let previous = tail
        let task = Task {
            await previous?.value
            if self.generation == token { try await self.close() }
        }
        tail = Task { _ = await task.result }
        _ = await task.result
    }
}

actor SessionStopState {
    private var task: Task<Bool, Never>?
    private var generation = 0

    func stop(isRunning: @escaping @Sendable () -> Bool,
              terminate: @escaping @Sendable () async -> Bool) async -> Bool {
        if !isRunning() { return true }
        let current: Task<Bool, Never>
        let token: Int
        if let task { current = task; token = generation }
        else {
            generation += 1
            token = generation
            current = Task.detached { await terminate() }
            task = current
        }
        let exited = await current.value || !isRunning()
        if !exited, generation == token { task = nil }
        return exited
    }
}

enum SessionFailure {
    static func finish(_ failure: any Error, cancelled: Bool,
                       cleanup: @Sendable () async throws -> Void) async throws -> Never {
        do { try await cleanup() }
        catch { if cancelled { throw CancellationError() }; throw error }
        if cancelled { throw CancellationError() }
        throw failure
    }
}
