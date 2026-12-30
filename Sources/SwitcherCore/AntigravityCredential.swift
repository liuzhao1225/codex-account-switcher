import Foundation
#if os(Windows)
import SwitcherPlatform
#endif

/// Parsed non-secret identity metadata from an Antigravity CLI OAuth token JSON.
public struct AntigravityCredential: Equatable, Sendable {
    public static let tokenFileName = "antigravity-oauth-token"
    public static let keyringService = "gemini"
    public static let keyringAccount = "antigravity"
    public static let windowsTargetName = "\(keyringService):\(keyringAccount)"
    public static let goKeyringBase64Prefix = "go-keyring-base64:"
    public static let maximumCredentialBytes = 64 * 1024

    public let email: String
    public let authMethod: String?

    public var identity: AccountIdentity {
        AccountIdentity(provider: .antigravity, accountID: email.lowercased(), email: email)
    }

    public static func decode(_ bytes: Data) throws -> AntigravityCredential {
        guard !bytes.isEmpty, bytes.count <= maximumCredentialBytes else {
            throw AntigravityClientError.invalidCredential
        }
        guard let root = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let tokenObject = root["token"] as? [String: Any]
        else {
            throw AntigravityClientError.invalidCredential
        }
        let refreshToken = (tokenObject["refresh_token"] as? String)?.trimmedFast() ?? ""
        let accessToken = (tokenObject["access_token"] as? String)?.trimmedFast() ?? ""
        guard !refreshToken.isEmpty || !accessToken.isEmpty else {
            throw AntigravityClientError.invalidCredential
        }
        guard let rawEmail = root["id_token_email"] as? String else {
            throw AntigravityClientError.invalidCredential
        }
        let email = rawEmail.trimmedFast()
        guard !email.isEmpty else {
            throw AntigravityClientError.invalidCredential
        }
        let authMethod = (root["auth_method"] as? String)?.trimmedFast()
        return AntigravityCredential(email: email, authMethod: authMethod?.isEmpty == true ? nil : authMethod)
    }

    /// Decode a raw string stored by zalando/go-keyring (optional `go-keyring-base64:` prefix).
    public static func decodeKeyringPayload(_ raw: String) throws -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AntigravityClientError.invalidCredential }
        if trimmed.hasPrefix(goKeyringBase64Prefix) {
            let encoded = String(trimmed.dropFirst(goKeyringBase64Prefix.count))
            guard let decoded = Data(base64Encoded: encoded) else {
                throw AntigravityClientError.invalidCredential
            }
            return decoded
        }
        return Data(trimmed.utf8)
    }

    /// Encode JSON bytes into the exact format zalando/go-keyring expects on macOS.
    public static func encodeMacOSKeyringPayload(_ bytes: Data) -> String {
        goKeyringBase64Prefix + bytes.base64EncodedString()
    }
}

/// Platform abstraction for reading/writing the globally active Antigravity CLI credential
/// (OS Keyring / Credential Manager + `~/.gemini/antigravity-cli/antigravity-oauth-token` fallback).
public protocol AntigravityActiveCredentialStore: Sendable {
    func readActiveCredential() throws -> Data?
    func writeActiveCredential(_ bytes: Data) throws
    func clearActiveCredential() throws
}

/// File-backed store used for isolated tests or when `ANTIGRAVITY_HOME` is explicitly set.
public struct FileOnlyAntigravityCredentialStore: AntigravityActiveCredentialStore {
    public let tokenFileURL: URL

    public init(tokenFileURL: URL) {
        self.tokenFileURL = tokenFileURL
    }

    public func readActiveCredential() throws -> Data? {
        guard FileManager.default.fileExists(atPath: tokenFileURL.path) else { return nil }
        return try Data(contentsOf: tokenFileURL)
    }

    public func writeActiveCredential(_ bytes: Data) throws {
        let parent = tokenFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try SecureFileWriter.writePrivate(bytes, to: tokenFileURL)
    }

    public func clearActiveCredential() throws {
        guard FileManager.default.fileExists(atPath: tokenFileURL.path) else { return }
        try FileManager.default.removeItem(at: tokenFileURL)
    }
}

#if os(macOS)
/// The CLI can migrate to unified login while the menu bar app stays open.
/// Resolve the same keychain/file pair for reads, switches and rollback.
/// Only a missing credential permits fallback. Never mask a keychain error.
struct MacAntigravityCredentialStore: AntigravityActiveCredentialStore {
    let legacy: any AntigravityActiveCredentialStore
    let unified: any AntigravityActiveCredentialStore

    func readActiveCredential() throws -> Data? {
        try unified.readActiveCredential() ?? legacy.readActiveCredential()
    }

    private func activeStore() throws -> any AntigravityActiveCredentialStore {
        try unified.readActiveCredential() == nil ? legacy : unified
    }

    func writeActiveCredential(_ bytes: Data) throws {
        try activeStore().writeActiveCredential(bytes)
    }

    func clearActiveCredential() throws {
        try activeStore().clearActiveCredential()
    }
}
#endif

/// One Antigravity CLI keyring entry and its corresponding file fallback.
public struct SystemAntigravityActiveCredentialStore: AntigravityActiveCredentialStore {
    public let fallbackFileURL: URL
    public let useSystemKeyring: Bool
    #if os(macOS)
    private var keyringAccount = AntigravityCredential.keyringAccount
    #endif

    public init(
        fallbackFileURL: URL? = nil,
        useSystemKeyring: Bool = true,
        fileManager: FileManager = .default
    ) {
        if let fallbackFileURL {
            self.fallbackFileURL = fallbackFileURL
        } else {
            self.fallbackFileURL = fileManager.homeDirectoryForCurrentUser
                .appending(path: ".gemini", directoryHint: .isDirectory)
                .appending(path: "antigravity-cli", directoryHint: .isDirectory)
                .appending(path: AntigravityCredential.tokenFileName)
        }
        self.useSystemKeyring = useSystemKeyring
    }

    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) -> any AntigravityActiveCredentialStore {
        func store(suffix: String) -> any AntigravityActiveCredentialStore {
            let fileName = AntigravityCredential.tokenFileName + suffix
            if let home = environment["ANTIGRAVITY_HOME"], !home.trimmedFast().isEmpty {
                return FileOnlyAntigravityCredentialStore(
                    tokenFileURL: URL(fileURLWithPath: home).appending(path: fileName)
                )
            }
            #if os(macOS)
            var store = SystemAntigravityActiveCredentialStore(
                fallbackFileURL: fileManager.homeDirectoryForCurrentUser
                    .appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory)
                    .appending(path: fileName),
                fileManager: fileManager
            )
            store.keyringAccount += suffix
            return store
            #else
            return SystemAntigravityActiveCredentialStore(fileManager: fileManager)
            #endif
        }
        #if os(macOS)
        switch environment["AGY_UNIFIED_LOGIN"]?.trimmedFast().lowercased() {
        case "0", "false": return store(suffix: "")
        case "1", "true": return store(suffix: "-unified")
        default: return MacAntigravityCredentialStore(legacy: store(suffix: ""), unified: store(suffix: "-unified"))
        }
        #else
        return store(suffix: "")
        #endif
    }

    public func readActiveCredential() throws -> Data? {
        if useSystemKeyring {
            if let bytes = try readKeyring() {
                return bytes
            }
        }
        return try readFallbackFile()
    }

    public func writeActiveCredential(_ bytes: Data) throws {
        // Validate before touching the global keyring.
        _ = try AntigravityCredential.decode(bytes)
        if useSystemKeyring {
            try writeKeyring(bytes)
        }
        // Keep file-based fallback synchronized if the file or directory already exists, or when keyring is off.
        let fileManager = FileManager.default
        if !useSystemKeyring || fileManager.fileExists(atPath: fallbackFileURL.path) {
            try writeFallbackFile(bytes)
        }
    }

    public func clearActiveCredential() throws {
        if useSystemKeyring {
            try deleteKeyring()
        }
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: fallbackFileURL.path) {
            try fileManager.removeItem(at: fallbackFileURL)
        }
    }

    private func readFallbackFile() throws -> Data? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fallbackFileURL.path) else { return nil }
        return try Data(contentsOf: fallbackFileURL)
    }

    private func writeFallbackFile(_ bytes: Data) throws {
        let parent = fallbackFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try SecureFileWriter.writePrivate(bytes, to: fallbackFileURL)
    }

    // MARK: - Platform Keyring

    private func readKeyring() throws -> Data? {
        #if os(macOS)
        let result = try runSecurity(
            arguments: [
                "find-generic-password",
                "-s", AntigravityCredential.keyringService,
                "-a", keyringAccount,
                "-w",
            ],
            stdinText: nil
        )
        if result.status == 44 {
            return nil // errSecItemNotFound
        }
        guard result.status == 0 else {
            let detail = result.stderr.isEmpty ? "exit code \(result.status)" : result.stderr
            throw AntigravityClientError.keychainError(detail)
        }
        return try AntigravityCredential.decodeKeyringPayload(result.stdout)
        #elseif os(Windows)
        var rawPtr: UnsafeMutablePointer<UInt8>?
        var rawLen: Int = 0
        let err = switcher_cred_read(AntigravityCredential.windowsTargetName, &rawPtr, &rawLen)
        if err == 1168 { // ERROR_NOT_FOUND
            return nil
        }
        guard err == 0 else {
            throw AntigravityClientError.keychainError("Windows Credential Manager read failed (error \(err)).")
        }
        defer { switcher_free_bytes(rawPtr) }
        guard let rawPtr, rawLen > 0 else { return nil }
        let raw = Data(bytes: rawPtr, count: rawLen)
        if let asString = String(data: raw, encoding: .utf8),
           asString.hasPrefix(AntigravityCredential.goKeyringBase64Prefix) {
            return try AntigravityCredential.decodeKeyringPayload(asString)
        }
        return raw
        #else
        return nil
        #endif
    }

    private func writeKeyring(_ bytes: Data) throws {
        #if os(macOS)
        // Use `/usr/bin/security -i` so the encoded secret is delivered via stdin, never in argv,
        // while keeping native `/usr/bin/security` Keychain ACL compatibility with zalando/go-keyring.
        let encoded = AntigravityCredential.encodeMacOSKeyringPayload(bytes)
        let command = "add-generic-password -U -s \"\(AntigravityCredential.keyringService)\" -a \"\(keyringAccount)\" -w \"\(encoded)\"\n"
        let result = try runSecurity(arguments: ["-i"], stdinText: command)
        let stderr = result.stderr.trimmedFast()
        guard result.status == 0 && !stderr.lowercased().contains("security:") else {
            let detail = stderr.isEmpty ? "exit code \(result.status)" : stderr
            throw AntigravityClientError.keychainError(detail)
        }
        #elseif os(Windows)
        let err: UInt32 = bytes.withUnsafeBytes { raw in
            switcher_cred_write(
                AntigravityCredential.windowsTargetName,
                AntigravityCredential.keyringAccount,
                raw.baseAddress,
                raw.count
            )
        }
        guard err == 0 else {
            throw AntigravityClientError.keychainError("Windows Credential Manager write failed (error \(err)).")
        }
        #endif
    }

    private func deleteKeyring() throws {
        #if os(macOS)
        let result = try runSecurity(
            arguments: [
                "delete-generic-password",
                "-s", AntigravityCredential.keyringService,
                "-a", keyringAccount,
            ],
            stdinText: nil
        )
        if result.status == 44 { return }
        guard result.status == 0 else {
            let detail = result.stderr.isEmpty ? "exit code \(result.status)" : result.stderr
            throw AntigravityClientError.keychainError(detail)
        }
        #elseif os(Windows)
        let err = switcher_cred_delete(AntigravityCredential.windowsTargetName)
        if err == 1168 { return } // ERROR_NOT_FOUND
        guard err == 0 else {
            throw AntigravityClientError.keychainError("Windows Credential Manager delete failed (error \(err)).")
        }
        #endif
    }

    #if os(macOS)
    private func runSecurity(
        arguments: [String],
        stdinText: String?
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = arguments
        process.standardOutput = outPipe
        process.standardError = errPipe
        if let stdinText {
            let inPipe = Pipe()
            process.standardInput = inPipe
            try process.run()
            if let data = stdinText.data(using: .utf8) {
                try? inPipe.fileHandleForWriting.write(contentsOf: data)
            }
            try? inPipe.fileHandleForWriting.close()
        } else {
            process.standardInput = FileHandle.nullDevice
            try process.run()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (
            process.terminationStatus,
            String(decoding: outData, as: UTF8.self),
            String(decoding: errData, as: UTF8.self)
        )
    }
    #endif
}
