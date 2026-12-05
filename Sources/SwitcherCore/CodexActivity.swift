import Foundation

/// Detects running interactive Codex sessions (TUI, `exec`, `resume`, ...) from a process listing.
public enum CodexActivity {
    /// An extra "this command line is a busy Codex session" matcher, for wrappers the built-in rule ignores.
    public struct Rule: Sendable, Equatable {
        public var basename: String
        public var firstArgSuffix: String
        public var secondArg: String?

        public init(basename: String, firstArgSuffix: String = "", secondArg: String? = nil) {
            self.basename = basename
            self.firstArgSuffix = firstArgSuffix
            self.secondArg = secondArg
        }

        fileprivate func matches(_ argv: [Substring]) -> Bool {
            guard argv.count > 1, Self.basename(of: argv[0]) == basename, argv[1].hasSuffix(firstArgSuffix) else {
                return false
            }
            guard let secondArg else { return true }
            return argv.count > 2 && argv[2] == secondArg
        }

        fileprivate static func basename(of path: Substring) -> Substring {
            path.split(separator: "/").last ?? path
        }
    }

    // Long-lived servers the Codex CLI spawns itself; they do not mean a user is mid-task.
    private static let serverSubcommands: Set<Substring> = ["app-server", "mcp-server", "remote-control"]

    /// PIDs of busy Codex processes in `ps -axo pid=,ppid=,args=` output, excluding `ownPID` and its descendants.
    /// Only the native `codex` binary matches, so `node …/bin/codex` shims and shell wrappers are not double-counted.
    public static func busyPIDs(psOutput: String, ownPID: Int32, extraRules: [Rule] = []) -> [Int32] {
        var rows: [(pid: Int32, argv: [Substring])] = []
        var children: [Int32: [Int32]] = [:]
        for line in psOutput.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int32(fields[0]), let ppid = Int32(fields[1]) else { continue }
            rows.append((pid, fields[2].split(maxSplits: 3, whereSeparator: \.isWhitespace)))
            children[ppid, default: []].append(pid)
        }

        var ownTree: Set<Int32> = [ownPID]
        var pending = [ownPID]
        while let parent = pending.popLast() {
            for child in children[parent] ?? [] where ownTree.insert(child).inserted {
                pending.append(child)
            }
        }

        return rows.filter { row in
            !ownTree.contains(row.pid) && (isBusyCodex(row.argv) || extraRules.contains { $0.matches(row.argv) })
        }.map(\.pid)
    }

    private static func isBusyCodex(_ argv: [Substring]) -> Bool {
        guard let executable = argv.first, Rule.basename(of: executable) == "codex" else { return false }
        return argv.dropFirst().first.map { !serverSubcommands.contains($0) } ?? true
    }

    /// Localization keys for the switch-confirmation warning; empty when no session is known to be running.
    public static func switchWarningKeys(sessions: Int?, restartsAppServer: Bool) -> [String] {
        guard let sessions, sessions > 0 else { return [] }
        return restartsAppServer ? ["codex_busy_warning", "codex_busy_restart_wait"] : ["codex_busy_warning"]
    }

    /// Number of busy Codex processes, or nil when unknown (unsupported platform, `ps` failed or timed out).
    /// Callers must treat nil as busy.
    public static func probe() async -> Int? {
        #if os(macOS)
        let output: String? = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: runPS()) }
        }
        guard let output else { return nil }
        return busyPIDs(psOutput: output, ownPID: ProcessInfo.processInfo.processIdentifier).count
        #else
        return nil
        #endif
    }

    #if os(macOS)
    private static func runPS() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,ppid=,args="]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return nil }

        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5, execute: watchdog)
        defer { watchdog.cancel() }

        // Drain before waiting: the listing is larger than the pipe buffer.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
    #endif
}
