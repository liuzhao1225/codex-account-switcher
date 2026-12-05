import Darwin
import Foundation
import Testing
@testable import SwitcherCore
@testable import CodexAccountSwitcher

struct AppServerDaemonTests {
    @Test func runsDaemonRestartWithTheGivenCodexHome() async throws {
        let fixture = try DaemonFixture(script: """
        printf '%s' "$*" > "$OUT/args"
        printf '%s' "$CODEX_HOME" > "$OUT/home"
        """)
        defer { fixture.remove() }
        let home = fixture.root.appendingPathComponent("custom-home")

        try await fixture.daemon().restart(codexHome: home)

        #expect(try String(contentsOf: fixture.root.appendingPathComponent("args"), encoding: .utf8) == "app-server daemon restart")
        #expect(try String(contentsOf: fixture.root.appendingPathComponent("home"), encoding: .utf8) == home.path)
    }

    @Test func nonZeroExitThrowsWithStderr() async throws {
        let fixture = try DaemonFixture(script: "echo 'daemon is stuck' >&2\nexit 3")
        defer { fixture.remove() }

        do {
            try await fixture.daemon().restart(codexHome: fixture.root)
            Issue.record("A non-zero exit should throw.")
        } catch let AppServerDaemonError.failed(status, stderr) {
            #expect(status == 3)
            #expect(stderr == "daemon is stuck")
        }
    }

    @Test func hangingRestartTimesOutAndKillsTheProcess() async throws {
        let fixture = try DaemonFixture(script: "echo $$ > \"$OUT/pid\"\nexec sleep 60")
        defer { fixture.remove() }

        do {
            try await fixture.daemon(timeout: .seconds(3)).restart(codexHome: fixture.root)
            Issue.record("A hanging restart should time out.")
        } catch AppServerDaemonError.timedOut {}

        let pid = try #require(Int32(String(contentsOf: fixture.root.appendingPathComponent("pid"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(Darwin.kill(pid, 0) == -1 && errno == ESRCH)
    }

    @Test func doesNotWaitForStderrHeldOpenByADescendant() async throws {
        let fixture = try DaemonFixture(script: "sleep 5 &\nexit 0")
        defer { fixture.remove() }
        let clock = ContinuousClock()
        let start = clock.now

        try await fixture.daemon().restart(codexHome: fixture.root)

        #expect(clock.now - start < .seconds(4))
    }
}

private struct DaemonFixture {
    let root: URL
    let executable: URL

    init(script: String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("app-server-daemon-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        executable = root.appendingPathComponent("codex")
        try Data("#!/bin/sh\nOUT=\(root.path)\n\(script)\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    func daemon(timeout: Duration = .seconds(20)) -> AppServerDaemon {
        AppServerDaemon(locator: CodexExecutableLocator(explicitURL: executable), timeout: timeout)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
