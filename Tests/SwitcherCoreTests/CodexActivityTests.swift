import Foundation
import Testing
@testable import SwitcherCore

// Trimmed from `ps -axo pid=,ppid=,args=` on a Mac running the Codex desktop daemon, plugin
// brokers, MCP servers and shell wrappers; no interactive Codex session is running in it.
private let realPS = #"""
 2811 76619 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --require-browser-access
 4592 82211 lean-ctx -c source /Users/user/.claude/shell-snapshots/snapshot-bash-1796417342932-tn13wv.sh 2>/dev/null || true && export CODEX_COMPANION_SESSION_ID=X
 5444     1 Contents/Resources/ChatGPTHelper
30732 86370 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --require-browser-access
35962     1 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.claude/plugins/cache/openai-codex/codex/1.0.6/scripts/app-server-broker.mjs serve --endpoint unix:/var/
35982 35962 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex app-server
36374 35982 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl
36392 35982 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --require-browser-access
36417 35982 uv run --directory /Users/user/.codex/mcp-servers/paper-search-mcp -m paper_search_mcp.server
36422 35982 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
36538 36417 /Users/user/.codex/mcp-servers/paper-search-mcp/.venv/bin/python3 -m paper_search_mcp.server
36698 36422 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.codex/plugins/cache/claude-mem-local/claude-mem/13.12.4/scripts/mcp-server.cjs
38036     1 /Users/user/.codex/packages/app-server-daemon/releases/0.174.0-aarch64-apple-darwin/bin/codex app-server --listen unix:// --analytics-default-enabled --manage
38659 35982 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex-code-mode-host --listen grpc+stdio:
41684 72331 lean-ctx -c source /Users/user/.claude/shell-snapshots/snapshot-bash-1796467287061-k4x7sl.sh 2>/dev/null || true && export CODEX_COMPANION_SESSION_ID=X
47378     1 /Users/user/.codex/packages/app-server-daemon/releases/0.174.0-aarch64-apple-darwin/bin/codex app-server daemon pid-update-loop
49976 72331 lean-ctx -c source /Users/user/.claude/shell-snapshots/snapshot-bash-1796467287061-k4x7sl.sh 2>/dev/null || true && export CODEX_COMPANION_SESSION_ID=X
55139 82211 lean-ctx -c source /Users/user/.claude/shell-snapshots/snapshot-bash-1796417342932-tn13wv.sh 2>/dev/null || true && export CODEX_COMPANION_SESSION_ID=X
61226 86370 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --require-browser-access
76608     1 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.claude/plugins/cache/openai-codex/codex/1.0.6/scripts/app-server-broker.mjs serve --endpoint unix:/var/
76609     1 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.claude/plugins/cache/openai-codex/codex/1.0.6/scripts/app-server-broker.mjs serve --endpoint unix:/var/
76614 76608 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex app-server
76619 76609 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex app-server
76849 76619 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --require-browser-access
76866 76614 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl
76872 76614 uv run --directory /Users/user/.codex/mcp-servers/paper-search-mcp -m paper_search_mcp.server
76889 76614 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
76892 76614 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --require-browser-access
76919 76619 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl
76923 76619 uv run --directory /Users/user/.codex/mcp-servers/paper-search-mcp -m paper_search_mcp.server
76942 76619 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
76986 76923 /Users/user/.codex/mcp-servers/paper-search-mcp/.venv/bin/python3 -m paper_search_mcp.server
77008 76872 /Users/user/.codex/mcp-servers/paper-search-mcp/.venv/bin/python3 -m paper_search_mcp.server
77146 76889 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.codex/plugins/cache/claude-mem-local/claude-mem/13.12.4/scripts/mcp-server.cjs
77203 76942 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.codex/plugins/cache/claude-mem-local/claude-mem/13.12.4/scripts/mcp-server.cjs
78493 76614 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex-code-mode-host --listen grpc+stdio:
78587 76619 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex-code-mode-host --listen grpc+stdio:
78920 82211 lean-ctx -c source /Users/user/.claude/shell-snapshots/snapshot-bash-1796417342932-tn13wv.sh 2>/dev/null || true && export CODEX_COMPANION_SESSION_ID=X
81543 81342 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
82621 78872 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex app-server -c cli_auth_credentials_
82625 78872 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex app-server -c cli_auth_credentials_
86364     1 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.claude/plugins/cache/openai-codex/codex/1.0.6/scripts/app-server-broker.mjs serve --endpoint unix:/var/
86370 86364 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex app-server
86538 86370 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl
86539 86370 /Applications/ChatGPT.app/Contents/Resources/cua_node/bin/node_repl --require-browser-access
86566 86370 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
86580 86370 uv run --directory /Users/user/.codex/mcp-servers/paper-search-mcp -m paper_search_mcp.server
86767 86566 /opt/homebrew/Cellar/node/26.5.0/bin/node /Users/user/.codex/plugins/cache/claude-mem-local/claude-mem/13.12.4/scripts/mcp-server.cjs
86778 86580 /Users/user/.codex/mcp-servers/paper-search-mcp/.venv/bin/python3 -m paper_search_mcp.server
88230 86370 /opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex-code-mode-host --listen grpc+stdio:
72840 72331 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
15383 14740 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
48273 47607 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
82969 82211 node -e const f=require('fs'),p=require('path'),o=require('os'),c=require('child_process');const h=o.homedir();const C=process.env.CLAUDE_CONFIG_DIR||p.join(h
"""#

private let nativeCodex = "/opt/homebrew/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/bin/codex"

private let cliSessions = """
 90001 80001 \(nativeCodex)
 90002 80002 \(nativeCodex) exec "fix the bug in parser"
 90003 80003 \(nativeCodex) resume --last
 90004 80004 node /opt/homebrew/bin/codex exec "fix the bug"
 90005 90004 \(nativeCodex) exec "fix the bug"
 90006 80006 /opt/homebrew/bin/codex --model gpt-5 "do it"
 90020 1 lean-ctx -c codex exec foo
 90021 1 /bin/zsh -c codex resume
 90022 1 \(nativeCodex)-code-mode-host --listen grpc+stdio://
 90023 1 /opt/homebrew/bin/node /Users/user/plugins/codex/scripts/codex-companion.mjs task --write
"""

// Splits `pid ppid executable args…` rows (executable without spaces) into the two `ps` listings the parser takes.
private func busyPIDs(_ rows: String, ownPID: Int32 = 99_999) -> [Int32] {
    var comm: [String] = [], args: [String] = []
    for row in rows.split(whereSeparator: \.isNewline) {
        let fields = row.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        guard fields.count == 3 else { continue }
        comm.append("\(fields[0]) \(fields[1]) \(fields[2].split(separator: " ")[0])")
        args.append("\(fields[0]) \(fields[2])")
    }
    return CodexActivity.busyPIDs(
        commOutput: comm.joined(separator: "\n"), argsOutput: args.joined(separator: "\n"), ownPID: ownPID
    )
}

struct CodexActivityTests {
    @Test func busyParserFixture() {
        #expect(busyPIDs(realPS) == [])
    }

    @Test func busyParserCountsCliSessions() {
        // The node shim parent (90004) is skipped; only its native child (90005) counts.
        #expect(busyPIDs(realPS + "\n" + cliSessions) == [90001, 90002, 90003, 90005, 90006])
    }

    @Test func busyParserExcludesOwnTree() {
        let own = """
         70000 1 /Applications/CodexAccountSwitcher
         70001 70000 \(nativeCodex) app-server
         70002 70001 \(nativeCodex) exec "own grandchild"
         70003 70000 \(nativeCodex)
        """
        #expect(busyPIDs(own + "\n" + cliSessions, ownPID: 70_000) == [90001, 90002, 90003, 90005, 90006])
        #expect(busyPIDs(own) == [70002, 70003])
    }

    @Test func busyParserHandlesSpacesInExecutablePath() {
        let comm = """
         1 0 /Users/Jane Doe/.npm/bin/codex
         2 0 /Users/Jane Doe/.npm/bin/not-codex
         3 0 /Users/Jane Doe/.npm/bin/codex
         4 0 /Users/Jane Doe/codex/bin/node
        """
        let args = """
         1 /Users/Jane Doe/.npm/bin/codex exec fix
         2 /Users/Jane Doe/.npm/bin/not-codex exec fix
         3 /Users/Jane Doe/.npm/bin/codex app-server
         4 /Users/Jane Doe/codex/bin/node script.js exec
        """
        #expect(CodexActivity.busyPIDs(commOutput: comm, argsOutput: args, ownPID: 99_999) == [1])
    }

    @Test func busyParserHandlesRetitledAndPathLookupArgv() {
        let comm = " 1 0 /opt/homebrew/bin/codex\n 2 0 /opt/homebrew/bin/codex"
        let args = " 1 codex exec fix\n 2 codex mcp-server"
        #expect(CodexActivity.busyPIDs(commOutput: comm, argsOutput: args, ownPID: 99_999) == [1])
    }

    @Test func busyParserSkipsLeadingOptionsToFindSubcommand() {
        let rows = """
         1 0 /bin/codex -c k=v app-server
         2 0 /bin/codex -m gpt exec fix
         3 0 /bin/codex --config=k=v --model gpt-5 mcp-server
         4 0 /bin/codex --sandbox workspace-write -a never remote-control
         5 0 /bin/codex --full-auto "do it"
         6 0 /bin/codex -c k=v
         7 0 /bin/codex -p work resume --last
        """
        #expect(busyPIDs(rows) == [2, 5, 6, 7])
    }

    @Test func switchWarningShownWheneverSessionsRunning() {
        #expect(CodexActivity.switchWarningKeys(sessions: 2, restartsAppServer: false) == ["codex_busy_warning"])
        #expect(CodexActivity.switchWarningKeys(sessions: 1, restartsAppServer: true)
            == ["codex_busy_warning", "codex_busy_restart_wait"])
        #expect(CodexActivity.switchWarningKeys(sessions: 0, restartsAppServer: true) == [])
        #expect(CodexActivity.switchWarningKeys(sessions: nil, restartsAppServer: true) == ["codex_unknown_warning"])
    }

    @Test func busyParserSkipsMalformedLines() {
        #expect(CodexActivity.busyPIDs(commOutput: "\n garbage\n 12\n 12 1\n x y z\n", argsOutput: "12 a", ownPID: 1) == [])
    }
}

@MainActor
struct CodexActivityControllerTests {
    @Test func probeNilTreatedAsBusyForRestart() async throws {
        let fixture = try PostSwitchFixture(activityProbe: { nil })
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        await fixture.model.switchAccount(to: fixture.secondID)
        await fixture.model.waitForWeeklyUsageRefresh()

        #expect(fixture.model.activeAccountID == fixture.secondID)
        #expect(await fixture.restarts.count == 0)
        #expect(fixture.model.pendingAppServerRestart)
        #expect(fixture.model.activeCodexSessions == nil)
        #expect(fixture.model.visibleError == nil)
    }

    @Test func pendingRestartRunsWhenIdle() async throws {
        let probe = ProbeStub(1)
        let fixture = try PostSwitchFixture(activityProbe: { await probe.next() })
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)

        await fixture.model.switchAccount(to: fixture.secondID)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.restarts.count == 0)
        #expect(fixture.model.pendingAppServerRestart)
        #expect(fixture.model.activeCodexSessions == 1)

        await probe.set(0)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.restarts.count == 1)
        #expect(!fixture.model.pendingAppServerRestart)
        #expect(!fixture.model.isMutating)

        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.restarts.count == 1)
    }

    @Test func pendingRestartClearedWhenSettingOff() async throws {
        let probe = ProbeStub(1)
        let fixture = try PostSwitchFixture(activityProbe: { await probe.next() })
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)
        await fixture.model.switchAccount(to: fixture.secondID)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.pendingAppServerRestart)

        await fixture.model.setRestartsAppServerDaemonAfterSwitch(false)
        #expect(!fixture.model.pendingAppServerRestart)

        await probe.set(0)
        fixture.model.refreshWeeklyUsage()
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(await fixture.restarts.count == 0)
    }

    @Test func pendingRestartSkippedWhileMutating() async throws {
        let probe = ProbeStub(1)
        let fixture = try PostSwitchFixture(activityProbe: { await probe.next() })
        defer { fixture.clean() }
        try await fixture.start(restartEnabled: true)
        await fixture.model.switchAccount(to: fixture.secondID)
        await fixture.model.waitForWeeklyUsageRefresh()
        #expect(fixture.model.pendingAppServerRestart)

        // The second switch parks inside its own post-commit probe, so isMutating stays true.
        await probe.set(0)
        await probe.blockNext()
        let model = fixture.model
        let firstID = fixture.firstID
        let switching = Task { await model.switchAccount(to: firstID) }
        await probe.waitUntilBlocked()
        #expect(model.isMutating)

        await model.completeCodexActivityCheck()
        #expect(model.activeCodexSessions == 0)
        #expect(await fixture.restarts.count == 0)
        #expect(model.pendingAppServerRestart)

        await probe.release()
        await switching.value
        await model.waitForWeeklyUsageRefresh()
        // The switch's own idle restart ran once and cleared the pending flag.
        #expect(await fixture.restarts.count == 1)
        #expect(!model.pendingAppServerRestart)
    }
}

private actor ProbeStub {
    private var value: Int?
    private var blocking = false
    private var gate: CheckedContinuation<Void, Never>?

    init(_ value: Int?) { self.value = value }

    func set(_ value: Int?) { self.value = value }
    func blockNext() { blocking = true }

    func next() async -> Int? {
        if blocking {
            blocking = false
            await withCheckedContinuation { gate = $0 }
        }
        return value
    }

    func waitUntilBlocked() async {
        while gate == nil { await Task.yield() }
    }

    func release() {
        gate?.resume()
        gate = nil
    }
}
