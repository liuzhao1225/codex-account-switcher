import Foundation
import Testing
@testable import SwitcherCore

/// Codex Desktop on Windows ships its own CLI inside a versioned Store package folder. Usage reads
/// must use it rather than an older `codex` on PATH, which lacks banked reset credits.
struct CodexDesktopCLITests {
    @Test func packageRootsAreOrderedNewestFirst() {
        let base = "C:\\Program Files\\WindowsApps\\"
        let roots = [
            base + "OpenAI.Codex_26.1209.5187.0_x64__2p2nqsd0c76g0",
            base + "OpenAI.Codex_26.1213.120.0_x64__2p2nqsd0c76g0",
            base + "OpenAI.Codex_9.0.0.0_x64__2p2nqsd0c76g0",
        ]
        #expect(CodexDesktopPackage.version(ofPackageRoot: roots[0]) == [26, 1209, 5187, 0])
        // Parse Windows versions above, then exercise file URLs with native directory separators.
        let nativeRoots = roots.map { root in
            let folder = String(root.dropFirst(base.count))
            return FileManager.default.temporaryDirectory.appendingPathComponent(folder, isDirectory: true).path
        }
        let ordered = CodexDesktopPackage.bundledCLIs(inPackageRoots: nativeRoots)
        #expect(ordered.map { $0.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent } == [
            "OpenAI.Codex_26.1213.120.0_x64__2p2nqsd0c76g0",
            "OpenAI.Codex_26.1209.5187.0_x64__2p2nqsd0c76g0",
            "OpenAI.Codex_9.0.0.0_x64__2p2nqsd0c76g0",
        ])
        #expect(ordered.allSatisfy { $0.path.hasSuffix("app/resources/codex.exe") })
    }

    #if os(Windows)
    @Test func desktopsBundledCLIWinsOverPathUnlessACLIIsNamed() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "desktop-cli-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let pathDirectory = root.appending(path: "npm")
        let resources = root.appending(path: "OpenAI.Codex_1.0.0.0_x64__test/app/resources")
        try FileManager.default.createDirectory(at: pathDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let onPath = pathDirectory.appending(path: "codex.exe")
        let bundled = resources.appending(path: "codex.exe")
        try Data("MZ".utf8).write(to: onPath)
        try Data("MZ".utf8).write(to: bundled)
        let environment = ["Path": pathDirectory.path]

        let locator = CodexExecutableLocator(desktopBundledCLIs: { [bundled] })
        #expect(try locator.locate(environment: environment).standardizedFileURL == bundled.standardizedFileURL)
        // Naming a CLI, even plain `codex`, keeps the user's choice.
        #expect(try locator.locate(environment: environment.merging(["CODEX_CLI_PATH": "codex"]) { $1 })
            .standardizedFileURL == onPath.standardizedFileURL)
        // A blank override counts as unset.
        #expect(try locator.locate(environment: environment.merging(["CODEX_CLI_PATH": " "]) { $1 })
            .standardizedFileURL == bundled.standardizedFileURL)

        // Without Desktop, or after its package folder is gone, PATH is used as before.
        try FileManager.default.removeItem(at: bundled)
        #expect(try locator.locate(environment: environment).standardizedFileURL == onPath.standardizedFileURL)
        let withoutDesktop = CodexExecutableLocator(desktopBundledCLIs: { [] })
        #expect(try withoutDesktop.locate(environment: environment).standardizedFileURL == onPath.standardizedFileURL)
    }
    #endif
}
