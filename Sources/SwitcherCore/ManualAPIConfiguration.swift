import Foundation

public enum ManualConfigurationError: LocalizedError, Equatable {
    case invalidInput
    case staleConfiguration
    case activeDirectFormat
    case requiresRouting
    case invalidModel
    case unsupportedConfig
    case configChanged

    public func message(language: AppLanguage) -> String {
        switch self {
        case .staleConfiguration: return L10n.string("manual_editor_stale", language: language)
        case .activeDirectFormat: return L10n.string("manual_editor_direct_chat", language: language)
        default: return localizedDescription
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidInput:
            return
                "Enter a configuration name, an HTTP(S) API URL without credentials, query or fragment, and a nonempty API key without whitespace."
        case .staleConfiguration:
            return "This configuration changed while it was being edited. Reopen the editor to load the latest version."
        case .activeDirectFormat:
            return
                "This configuration is still the direct account. Switch to another direct account before changing it to Chat Completions, which requires routing."
        case .requiresRouting:
            return "Manual API configurations require local routing."
        case .invalidModel:
            return "Enter a nonempty model ID without control characters (up to 512 characters)."
        case .unsupportedConfig:
            return
                "The existing Codex provider settings cannot be safely adapted. Use simple top-level provider settings in config.toml."
        case .configChanged:
            return
                "config.toml changed while a manual configuration was active. Restore that configuration before switching so your edits are not overwritten."
        }
    }
}

/// Only public metadata belongs in the registry. The key stays in private auth.json files.
public struct ManualAPIConfiguration: Sendable {
    let name: String
    let baseURL: String
    let key: String
    let modelID: String?

    public init(name: String, domain: String, key: String, modelID: String? = nil) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let domain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = domain.contains("://") ? domain : "https://\(domain)"
        guard !name.isEmpty, name.count <= 128,
            !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
            !key.isEmpty, key.utf8.count <= 16_384, key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
            var url = URLComponents(string: address),
            ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
            let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            !address.contains(where: { $0.isWhitespace })
        else {
            throw ManualConfigurationError.invalidInput
        }
        if url.path.isEmpty || url.path == "/" { url.path = "/v1" }
        guard let normalized = url.url?.absoluteString else { throw ManualConfigurationError.invalidInput }
        let modelID = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let modelID, !Self.validModelID(modelID) { throw ManualConfigurationError.invalidModel }
        self.modelID = modelID
        self.name = name
        self.baseURL = normalized
        self.key = key
    }

    static func validModelID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 512 && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
    }

    func credential(id: UUID) throws -> Data {
        try JSONSerialization.data(
            withJSONObject: [
                "auth_mode": "apikey", "OPENAI_API_KEY": key, "switcher_profile_id": id.uuidString,
            ], options: [.sortedKeys])
    }

    static func identity(_ data: Data) throws -> AccountIdentity? {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawID = object["switcher_profile_id"] as? String
        else { return nil }
        guard let id = UUID(uuidString: rawID), object["auth_mode"] as? String == "apikey",
            let key = object["OPENAI_API_KEY"] as? String, !key.isEmpty,
            key.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), object["tokens"] == nil
        else {
            throw CodexClientError.identityUnavailable
        }
        return AccountIdentity(accountID: "api-key:\(id.uuidString)", email: nil)
    }

    static func config(original: Data?, profile: AccountProfile, disablesWebSearch: Bool = false,
                       clearsModel: Bool = false, modelCatalogPath: String? = nil) throws -> Data {
        guard profile.upstreamAPIFormat != .chatCompletions else { throw ManualConfigurationError.requiresRouting }
        guard let baseURL = profile.apiBaseURL else { throw ManualConfigurationError.invalidInput }
        guard let text = String(data: original ?? Data(), encoding: .utf8) else {
            throw ManualConfigurationError.unsupportedConfig
        }
        // Preserve unrelated TOML verbatim, including multiline strings and arrays.
        // Only simple root selector assignments are removed; ambiguous forms fail closed.
        var body: [String] = []
        var inRoot = true
        var quote: Character?
        var multiline = false
        var depth = 0
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if quote == nil && depth == 0 {
                if trimmed.hasPrefix("[") { inRoot = false }
                if inRoot, !trimmed.hasPrefix("#"), !trimmed.isEmpty {
                    guard let equals = trimmed.firstIndex(of: "=") else {
                        throw ManualConfigurationError.unsupportedConfig
                    }
                    let rawKey = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
                    let key = rawKey.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    let selectors =
                        ["model_provider", "profile", "cli_auth_credentials_store", "forced_login_method"]
                        + (profile.modelID == nil && !clearsModel ? [] : ["model"])
                        + (disablesWebSearch ? ["web_search"] : [])
                        + (modelCatalogPath == nil ? [] : ["model_catalog_json"])
                    if selectors.contains(key) {
                        let value = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
                        guard
                            value.range(of: #"^("([^"\\]|\\.)*"|'[^']*')\s*(#.*)?$"#, options: .regularExpression)
                                != nil
                        else {
                            throw ManualConfigurationError.unsupportedConfig
                        }
                        continue
                    }
                    if key == "model_providers" || key.hasPrefix("model_provider.") || rawKey.contains("\\") {
                        throw ManualConfigurationError.unsupportedConfig
                    }
                }
            }
            body.append(line)
            let chars = Array(line)
            var index = 0
            while index < chars.count {
                let char = chars[index]
                if let current = quote {
                    if current == "\"" && char == "\\" {
                        index += 2
                        continue
                    }
                    if char == current {
                        if !multiline {
                            quote = nil
                        } else if index + 2 < chars.count && chars[index + 1] == current && chars[index + 2] == current
                        {
                            // TOML permits one or two extra quote characters at the end.
                            index += 2
                            while index + 1 < chars.count && chars[index + 1] == current { index += 1 }
                            quote = nil
                            multiline = false
                        }
                    }
                } else {
                    if char == "#" { break }
                    if char == "\"" || char == "'" {
                        quote = char
                        multiline = index + 2 < chars.count && chars[index + 1] == char && chars[index + 2] == char
                        if multiline { index += 2 }
                    } else if char == "[" || char == "{" {
                        depth += 1
                    } else if char == "]" || char == "}" {
                        depth -= 1
                    }
                }
                index += 1
            }
            guard depth >= 0, quote == nil || multiline else { throw ManualConfigurationError.unsupportedConfig }
        }
        guard quote == nil, depth == 0 else { throw ManualConfigurationError.unsupportedConfig }
        let provider = "switcher_" + profile.id.uuidString.replacingOccurrences(of: "-", with: "")
        func literal(_ value: String) throws -> String {
            // JSON basic strings are also TOML basic strings for validated names and URLs.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            return String(decoding: try encoder.encode(value), as: UTF8.self)
        }
        let modelLine =
            (try profile.modelID.map { "model = \(try literal($0))\n" } ?? "")
            + (disablesWebSearch ? "web_search = \"disabled\"\n" : "")
        return Data(
            try """
            \(try modelCatalogPath.map { "model_catalog_json = \(try literal($0))\n" } ?? "")\(modelLine)model_provider = "\(provider)"
            cli_auth_credentials_store = "file"
            \(body.joined(separator: "\n"))

            [model_providers.\(provider)]
            name = \(literal(profile.displayName))
            base_url = \(literal(baseURL))
            wire_api = "responses"
            requires_openai_auth = true

            """.utf8)
    }
}

struct ManualConfigState: Codable {
    let original: Data?
    let installed: Data
}

/// Editor-only data, deliberately excluded from Codable account snapshots.
public struct ManualConfigurationDetails: Sendable {
    public let profile: AccountProfile
    public let key: String
}
