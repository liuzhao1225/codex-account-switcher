import Foundation

/// Detects running interactive Codex sessions (TUI, `exec`, `resume`, ...) from process listings.
public enum CodexActivity {
    // Long-lived servers the Codex CLI spawns itself; they do not mean a user is mid-task.
    private static let serverSubcommands: Set<Substring> = ["app-server", "mcp-server", "remote-control"]
    // Global options whose value is the next token; every other leading `-x` / `--x[=v]` is one token.
    private static let valueOptions: Set<Substring> = [
        "-c", "--config", "-p", "--profile", "-m", "--model", "-C", "--cd",
        "-s", "--sandbox", "-a", "--ask-for-approval",
    ]

    /// PIDs of busy Codex processes, excluding `ownPID` and its descendants.
    ///
    /// `commOutput` is `ps -axo pid=,ppid=,comm=` and `argsOutput` is `ps -axo pid=,args=`; they are joined on pid
    /// because `args` is unquoted, so only `comm` gives the executable path when it contains spaces.
    /// Only the native `codex` binary matches, so `node …/bin/codex` shims and shell wrappers are not counted.
    public static func busyPIDs(commOutput: String, argsOutput: String, ownPID: Int32) -> [Int32] {
        var argsByPID: [Int32: Substring] = [:]
        for line in argsOutput.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            if fields.count == 2, let pid = Int32(fields[0]) { argsByPID[pid] = fields[1] }
        }

        var processes: [(pid: Int32, executable: Substring, arguments: [Substring])] = []
        var children: [Int32: [Int32]] = [:]
        for line in commOutput.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int32(fields[0]), let ppid = Int32(fields[1]),
                  let args = argsByPID[pid] else { continue }
            let executable = fields[2].trimmingCharacters(in: .whitespaces)
            processes.append((pid, Substring(executable), arguments(of: args, afterExecutable: executable)))
            children[ppid, default: []].append(pid)
        }

        var ownTree: Set<Int32> = [ownPID]
        var pending = [ownPID]
        while let parent = pending.popLast() {
            for child in children[parent] ?? [] where ownTree.insert(child).inserted {
                pending.append(child)
            }
        }

        return processes.filter { !ownTree.contains($0.pid) && isBusyCodex($0.executable, $0.arguments) }.map(\.pid)
    }

    // argv[0] is usually the `comm` path, but a process may be started via PATH lookup or retitle itself.
    private static func arguments(of args: Substring, afterExecutable executable: String) -> [Substring] {
        if args.hasPrefix(executable) {
            let rest = args.dropFirst(executable.count)
            if rest.isEmpty || rest.first?.isWhitespace == true { return rest.split(whereSeparator: \.isWhitespace) }
        }
        return Array(args.split(whereSeparator: \.isWhitespace).dropFirst())
    }

    private static func isBusyCodex(_ executable: Substring, _ arguments: [Substring]) -> Bool {
        guard executable.split(separator: "/").last == "codex" else { return false }
        var rest = arguments[...]
        while let token = rest.first, token.hasPrefix("-") {
            rest.removeFirst()
            if valueOptions.contains(token), !rest.isEmpty { rest.removeFirst() }
        }
        return rest.first.map { !serverSubcommands.contains($0) } ?? true
    }

    /// Localization keys for the switch-confirmation warning; empty when no session is running.
    public static func switchWarningKeys(sessions: Int?, restartsAppServer: Bool) -> [String] {
        guard let sessions else { return ["codex_unknown_warning"] }
        guard sessions > 0 else { return [] }
        return restartsAppServer ? ["codex_busy_warning", "codex_busy_restart_wait"] : ["codex_busy_warning"]
    }

    /// Number of busy Codex processes, or nil when unknown (unsupported platform, `ps` failed or timed out).
    /// Callers must treat nil as busy.
    public static func probe() async -> Int? {
        #if os(macOS)
        let outputs: (comm: String, args: String)? = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                guard let comm = runPS("pid=,ppid=,comm="), let args = runPS("pid=,args=") else {
                    return continuation.resume(returning: nil)
                }
                continuation.resume(returning: (comm, args))
            }
        }
        guard let outputs else { return nil }
        return busyPIDs(
            commOutput: outputs.comm, argsOutput: outputs.args, ownPID: ProcessInfo.processInfo.processIdentifier
        ).count
        #else
        return nil
        #endif
    }

    #if os(macOS)
    private static func runPS(_ format: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", format]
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
