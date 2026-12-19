import Foundation

public protocol AntigravityAccountClient: Sendable {
    func readIdentity(profileHome: URL) async throws -> AccountIdentity
    func readWeeklyUsage(profileHome: URL, expectedEmail: String?) async throws -> WeeklyUsage
    func login(profileHome: URL) async throws -> AccountIdentity
}

public final class AntigravityClient: AntigravityAccountClient {
    private let executableURL: URL?
    private let environment: [String: String]
    private let usageTimeout: Duration
    private let loginTimeout: Duration

    public init(
        executableURL: URL? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        usageTimeout: Duration = .seconds(30),
        loginTimeout: Duration = .seconds(300)
    ) {
        self.executableURL = executableURL
        self.environment = environment
        self.usageTimeout = usageTimeout
        self.loginTimeout = loginTimeout
    }

    public func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        let tokenURL = profileHome.appending(path: AntigravityCredential.tokenFileName)
        guard FileManager.default.fileExists(atPath: tokenURL.path) else {
            throw AntigravityClientError.invalidCredential
        }
        let bytes = try Data(contentsOf: tokenURL)
        return try AntigravityCredential.decode(bytes).identity
    }

    public func readWeeklyUsage(profileHome: URL, expectedEmail: String?) async throws -> WeeklyUsage {
        let tokenURL = profileHome.appending(path: AntigravityCredential.tokenFileName)
        guard FileManager.default.fileExists(atPath: tokenURL.path) else {
            throw AntigravityClientError.invalidCredential
        }
        let originalBytes = try Data(contentsOf: tokenURL)
        let credential = try AntigravityCredential.decode(originalBytes)
        if let expectedEmail, !expectedEmail.equalsIgnoringCase(credential.email) {
            throw AccountStoreError.activeCredentialMismatch
        }

        let executable = try resolveExecutable()
        let fileManager = FileManager.default
        let tempHome = fileManager.temporaryDirectory
            .appending(path: "switcher-agy-usage-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fileManager.removeItem(at: tempHome) }

        let tempTokenDir = tempHome
            .appending(path: ".gemini", directoryHint: .isDirectory)
            .appending(path: "antigravity-cli", directoryHint: .isDirectory)
        let tempTokenURL = tempTokenDir.appending(path: AntigravityCredential.tokenFileName)
        try fileManager.createDirectory(at: tempTokenDir, withIntermediateDirectories: true)
        try SecureFileWriter.writePrivate(originalBytes, to: tempTokenURL, durable: false)

        var childEnv = Self.sanitizedEnvironment(from: environment)
        childEnv["HOME"] = tempHome.path
        childEnv["USERPROFILE"] = tempHome.path
        childEnv["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
        childEnv["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        childEnv["AGY_UNIFIED_LOGIN"] = "0"

        let result = try await runOneShotProcess(
            executableURL: executable,
            arguments: ["usage", "--json"],
            workingDirectory: tempHome,
            environment: childEnv,
            timeout: usageTimeout
        )
        guard result.status == 0 else {
            let detail = Self.extractErrorDetail(stdout: result.stdout, stderr: result.stderr)
                ?? "Antigravity usage exited with status \(result.status)."
            throw AntigravityClientError.usageUnavailable(detail)
        }

        let usage = try Self.parseUsageJSON(result.stdout)

        // If `antigravity usage` refreshed the OAuth access token for the same account, persist it back.
        if let updatedBytes = try? Data(contentsOf: tempTokenURL),
           updatedBytes != originalBytes,
           let updatedCred = try? AntigravityCredential.decode(updatedBytes),
           updatedCred.email.equalsIgnoringCase(credential.email) {
            try? SecureFileWriter.writePrivate(updatedBytes, to: tokenURL)
        }

        return usage
    }

    public func login(profileHome: URL) async throws -> AccountIdentity {
        let executable = try resolveExecutable()
        let fileManager = FileManager.default
        let tempHome = fileManager.temporaryDirectory
            .appending(path: "switcher-agy-login-\(UUID().uuidString)", directoryHint: .isDirectory)
        try fileManager.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: tempHome) }

        var childEnv = Self.sanitizedEnvironment(from: environment)
        childEnv["HOME"] = tempHome.path
        childEnv["USERPROFILE"] = tempHome.path
        childEnv["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
        childEnv["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        // Use consumer OAuth loopback login (`accounts.google.com` -> `http://localhost:<port>/auth/callback`)
        // writing the standard `antigravity-oauth-token` slot compatible with CLI and ACP.
        childEnv["AGY_UNIFIED_LOGIN"] = "0"
        // Ensure local browser loopback login instead of remote SSH code-paste flow.
        childEnv.removeValue(forKey: "SSH_CONNECTION")
        childEnv.removeValue(forKey: "SSH_CLIENT")
        childEnv.removeValue(forKey: "SSH_TTY")
        #if !os(Windows)
        if childEnv["PATH"]?.trimmedFast().isEmpty ?? true {
            childEnv["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        #endif

        let result = try await runOneShotProcess(
            executableURL: executable,
            arguments: ["login"],
            workingDirectory: tempHome,
            environment: childEnv,
            timeout: loginTimeout
        )
        guard result.status == 0 else {
            let detail = Self.extractErrorDetail(stdout: result.stdout, stderr: result.stderr)
                ?? "Antigravity login exited with status \(result.status)."
            throw AntigravityClientError.loginFailed(detail)
        }

        let generatedTokenURL = tempHome
            .appending(path: ".gemini", directoryHint: .isDirectory)
            .appending(path: "antigravity-cli", directoryHint: .isDirectory)
            .appending(path: AntigravityCredential.tokenFileName)
        guard fileManager.fileExists(atPath: generatedTokenURL.path) else {
            throw AntigravityClientError.loginFailed("Antigravity did not produce a token file after sign-in.")
        }
        let tokenBytes = try Data(contentsOf: generatedTokenURL)
        let credential = try AntigravityCredential.decode(tokenBytes)

        let destinationURL = profileHome.appending(path: AntigravityCredential.tokenFileName)
        try SecureFileWriter.writePrivate(tokenBytes, to: destinationURL)

        return credential.identity
    }

    // MARK: - Usage JSON Parsing

    public static func parseUsageJSON(_ data: Data) throws -> WeeklyUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AntigravityClientError.malformedResponse
        }
        if let status = root["status"] as? String, !status.equalsIgnoringCase("SUCCESS") {
            let message = (root["error"] as? String)
                ?? (root["response"] as? String)
                ?? "Antigravity usage returned status \(status)."
            throw AntigravityClientError.usageUnavailable(message.trimmedFast())
        }
        guard let command = root["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let rawGroups = payload["groups"] as? [[String: Any]],
              !rawGroups.isEmpty
        else {
            throw AntigravityClientError.usageUnavailable("Antigravity did not return quota groups.")
        }

        var parsedGroups: [UsageGroup] = []
        parsedGroups.reserveCapacity(rawGroups.count)

        for group in rawGroups {
            guard let name = (group["name"] as? String)?.trimmedFast(), !name.isEmpty,
                  let buckets = group["buckets"] as? [[String: Any]]
            else { continue }

            var weeklyPercent: Int?
            var weeklyReset: Date?
            var fiveHourPercent: Int?
            var fiveHourReset: Date?

            for bucket in buckets {
                guard let fraction = Self.doubleValue(bucket["remaining_fraction"]) else { continue }
                let resetDate: Date?
                if let resetString = bucket["reset_time"] as? String, !resetString.trimmedFast().isEmpty {
                    guard let parsed = ISO8601Timestamp.parse(resetString) else { continue }
                    resetDate = parsed
                } else {
                    resetDate = nil
                }
                let percent = max(0, min(100, Int((fraction * 100.0).rounded())))
                let window = (bucket["window"] as? String)?.trimmedFast().lowercased() ?? ""
                let id = (bucket["id"] as? String)?.trimmedFast().lowercased() ?? ""
                if window == "weekly" || id.contains("weekly") {
                    weeklyPercent = percent
                    weeklyReset = resetDate
                } else if window == "5h" || id.contains("5h") {
                    fiveHourPercent = percent
                    fiveHourReset = resetDate
                }
            }

            if let weeklyPercent {
                parsedGroups.append(UsageGroup(
                    name: Self.shortGroupName(name),
                    remainingPercent: weeklyPercent,
                    resetsAt: weeklyReset,
                    fiveHourRemainingPercent: fiveHourPercent,
                    fiveHourResetsAt: fiveHourReset
                ))
            } else if let fiveHourPercent {
                parsedGroups.append(UsageGroup(
                    name: Self.shortGroupName(name),
                    remainingPercent: fiveHourPercent,
                    resetsAt: fiveHourReset,
                    fiveHourRemainingPercent: fiveHourPercent,
                    fiveHourResetsAt: fiveHourReset
                ))
            }
        }

        guard !parsedGroups.isEmpty else {
            throw AntigravityClientError.usageUnavailable("Antigravity did not return usable quota buckets.")
        }

        let primaryIndex = parsedGroups.firstIndex(where: { $0.name.lowercased().contains("gemini") }) ?? 0
        let primary = parsedGroups[primaryIndex]
        let secondary = parsedGroups.enumerated().compactMap { $0.offset == primaryIndex ? nil : $0.element }

        return WeeklyUsage(
            remainingPercent: primary.remainingPercent,
            resetsAt: primary.resetsAt,
            fiveHourRemainingPercent: primary.fiveHourRemainingPercent,
            fiveHourResetsAt: primary.fiveHourResetsAt,
            resetCreditsRemaining: nil,
            resetCredits: nil,
            primaryGroupName: primary.name,
            secondaryGroups: secondary.isEmpty ? nil : secondary
        )
    }

    private static func shortGroupName(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") { return "Claude" }
        return name
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let double = value as? Double { return double.isFinite ? double : nil }
        if let int = value as? Int { return Double(int) }
        if let number = value as? NSNumber { return number.doubleValue.isFinite ? number.doubleValue : nil }
        return nil
    }

    private static func extractErrorDetail(stdout: Data, stderr: Data) -> String? {
        if let obj = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] {
            if let err = (obj["error"] as? String)?.trimmedFast(), !err.isEmpty { return err }
            if let resp = (obj["response"] as? String)?.trimmedFast(), !resp.isEmpty { return resp }
        }
        let errText = String(decoding: stderr, as: UTF8.self).trimmedFast()
        if !errText.isEmpty { return errText }
        let outText = String(decoding: stdout, as: UTF8.self).trimmedFast()
        return outText.isEmpty ? nil : outText
    }

    // MARK: - Executable Resolution

    public func resolveExecutable() throws -> URL {
        if let executableURL {
            guard isExecutableFile(executableURL) else { throw AntigravityClientError.executableNotFound }
            return executableURL
        }
        return try Self.locateExecutable(environment: environment)
    }

    public static func locateExecutable(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) throws -> URL {
        if let override = environment["ANTIGRAVITY_EXECUTABLE"]?.trimmedFast(), !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            if Self.isExecutableFile(url, fileManager: fileManager) { return url }
        }

        let home = fileManager.homeDirectoryForCurrentUser
        #if os(Windows)
        let names = ["antigravity.exe", "agy.exe", "antigravity.cmd", "agy.cmd"]
        let pathSeparator: Character = ";"
        let extraDirs: [URL] = [
            home.appending(path: ".gemini/bin", directoryHint: .isDirectory),
            home.appending(path: ".local/bin", directoryHint: .isDirectory),
        ]
        #else
        let names = ["antigravity", "agy"]
        let pathSeparator: Character = ":"
        let extraDirs: [URL] = [
            URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true),
            URL(fileURLWithPath: "/usr/local/bin", isDirectory: true),
            home.appending(path: ".local/bin", directoryHint: .isDirectory),
            home.appending(path: ".gemini/bin", directoryHint: .isDirectory),
        ]
        #endif

        var searchDirs: [URL] = []
        if let pathValue = environment["PATH"] ?? environment["Path"] {
            for component in pathValue.split(separator: pathSeparator) {
                let text = String(component).trimmedFast()
                if !text.isEmpty { searchDirs.append(URL(fileURLWithPath: text, isDirectory: true)) }
            }
        }
        searchDirs.append(contentsOf: extraDirs)

        for dir in searchDirs {
            for name in names {
                let candidate = dir.appending(path: name)
                if Self.isExecutableFile(candidate, fileManager: fileManager) {
                    return candidate
                }
            }
        }

        // Reuse T3 Code's managed antigravity-acp runtime if present.
        if let managed = locateT3ManagedExecutable(home: home, fileManager: fileManager) {
            return managed
        }

        throw AntigravityClientError.executableNotFound
    }

    private static func locateT3ManagedExecutable(home: URL, fileManager: FileManager) -> URL? {
        #if os(Windows)
        let targets = ["win32-x64", "win32-arm64"]
        let binaryName = "antigravity.exe"
        #elseif arch(arm64)
        let targets = ["darwin-arm64", "darwin-x64"]
        let binaryName = "antigravity"
        #else
        let targets = ["darwin-x64", "darwin-arm64"]
        let binaryName = "antigravity"
        #endif

        let toolsRoot = home
            .appending(path: ".t3", directoryHint: .isDirectory)
            .appending(path: "tools", directoryHint: .isDirectory)
            .appending(path: "antigravity-acp", directoryHint: .isDirectory)

        for target in targets {
            let platformDir = toolsRoot.appending(path: target, directoryHint: .isDirectory)
            let activeURL = platformDir.appending(path: "active.json")
            if let data = try? Data(contentsOf: activeURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let releaseID = (obj["releaseId"] as? String)?.trimmedFast(),
               !releaseID.isEmpty {
                let candidate = platformDir
                    .appending(path: "versions", directoryHint: .isDirectory)
                    .appending(path: releaseID, directoryHint: .isDirectory)
                    .appending(path: binaryName)
                if isExecutableFile(candidate, fileManager: fileManager) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func isExecutableFile(_ url: URL) -> Bool {
        Self.isExecutableFile(url, fileManager: .default)
    }

    private static func isExecutableFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return false
        }
        #if os(Windows)
        return true
        #else
        return fileManager.isExecutableFile(atPath: url.path)
        #endif
    }

    private static func sanitizedEnvironment(from base: [String: String]) -> [String: String] {
        let strippedPrefixes = ["AGY_", "GEMINI_", "ANTIGRAVITY_", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS", "GOOGLE_CLOUD_"]
        let strippedExact: Set<String> = ["BROWSER", "ELECTRON_RUN_AS_NODE"]
        var result: [String: String] = [:]
        result.reserveCapacity(base.count + 4)
        for (key, value) in base {
            let upper = key.uppercased()
            if strippedExact.contains(upper) || strippedPrefixes.contains(where: { upper.hasPrefix($0) }) { continue }
            result[key] = value
        }
        return result
    }

    // MARK: - Process Runners

    private func runOneShotProcess(
        executableURL: URL,
        arguments: [String],
        workingDirectory: URL,
        environment: [String: String],
        timeout: Duration
    ) async throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            throw AntigravityClientError.processLaunchFailed(error.localizedDescription)
        }

        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading

        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: (Int32, Data, Data).self) { group in
                group.addTask {
                    async let outData: Data = Task.detached { outHandle.readDataToEndOfFile() }.value
                    async let errData: Data = Task.detached { errHandle.readDataToEndOfFile() }.value
                    let status: Int32 = await Task.detached {
                        process.waitUntilExit()
                        return process.terminationStatus
                    }.value
                    return (status, await outData, await errData)
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    if process.isRunning { process.terminate() }
                    throw AntigravityClientError.timeout
                }
                guard let first = try await group.next() else {
                    throw AntigravityClientError.timeout
                }
                group.cancelAll()
                return first
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }
}
