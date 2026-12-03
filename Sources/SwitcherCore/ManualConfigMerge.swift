import Foundation

extension ManualConfigState {
    /// Undo only our overlay, retaining edits to the user's configuration verbatim.
    func restoringOriginal(in current: Data?) throws -> Data? {
        if current == installed { return original }
        guard let current else { throw ManualConfigurationError.configChanged }
        let before = try ConfigOverlayDocument(original ?? Data())
        let applied = try ConfigOverlayDocument(installed)
        let edited = try ConfigOverlayDocument(current)
        var removals = Set<Int>()
        var restored: [String] = []
        let selectors = [
            "model_provider", "profile", "cli_auth_credentials_store", "forced_login_method",
            "model", "web_search",
        ]
        for key in selectors {
            let old = before.roots[key]
            let overlay = applied.roots[key]
            // Settings we did not override belong entirely to the user.
            guard old?.text != overlay?.text else { continue }
            let live = edited.roots[key]
            if live?.text != overlay?.text && live?.text != old?.text {
                // User model/search preferences take precedence over the saved default.
                if key == "model" || key == "web_search" { continue }
                // A removed selector is safe to restore when leaving the overlay.
                guard live == nil else { throw ManualConfigurationError.configChanged }
            }
            if let live { removals.formUnion(live.range) }
            if let old { restored.append(contentsOf: before.lines[old.range]) }
        }
        // Generated provider tables are owned by the overlay. Accept external removal,
        // but never silently discard changes to their endpoint or authentication.
        for (name, overlay) in applied.tables
        where name.hasPrefix("model_providers.switcher_") && before.tables[name] == nil {
            guard !edited.tables.keys.contains(where: { $0.hasPrefix(name + ".") }) else {
                throw ManualConfigurationError.configChanged
            }
            guard let live = edited.tables[name] else { continue }
            guard edited.settings(in: live) == applied.settings(in: overlay) else {
                throw ManualConfigurationError.configChanged
            }
            removals.formUnion(
                live.filter {
                    let line = edited.lines[$0].trimmingCharacters(in: .whitespaces)
                    return !line.isEmpty && !line.hasPrefix("#")
                })
        }
        let body = edited.lines.enumerated().filter { !removals.contains($0.offset) }.map(\.element)
        return Data((restored + body).joined(separator: "\n").utf8)
    }
}

/// A lossless scanner for overlay locations, not a TOML serializer. Strings and
/// nested values are tracked so apparent keys/tables inside them stay untouched.
private struct ConfigOverlayDocument {
    struct Entry {
        let range: Range<Int>
        let text: String
    }
    let lines: [String]
    var roots: [String: Entry] = [:]
    var tables: [String: Range<Int>] = [:]

    init(_ data: Data) throws {
        guard let text = String(data: data, encoding: .utf8) else {
            throw ManualConfigurationError.unsupportedConfig
        }
        lines = text.components(separatedBy: "\n")
        var quote: Character?
        var multiline = false
        var depth = 0
        var table: (name: String, start: Int)?
        var statement: (key: String, start: Int)?
        for (lineIndex, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if quote == nil && depth == 0 {
                if trimmed.hasPrefix("[") {
                    if let table { tables[table.name] = table.start..<lineIndex }
                    // Normalize simple quoted table segments; reject ambiguous overlay names.
                    let header = trimmed.split(separator: "#", maxSplits: 1)[0].trimmingCharacters(
                        in: .whitespaces)
                    let name = header.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                        .split(separator: ".").map {
                            $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(
                                in: CharacterSet(charactersIn: "\"'"))
                        }.joined(separator: ".")
                    if name.hasPrefix("model_providers.switcher_"), tables[name] != nil {
                        throw ManualConfigurationError.unsupportedConfig
                    }
                    table = (name, lineIndex)
                } else if table == nil, !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                    let equal = trimmed.firstIndex(of: "=")
                {
                    let key = trimmed[..<equal].trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    guard roots[key] == nil else {
                        throw ManualConfigurationError.unsupportedConfig
                    }
                    statement = (key, lineIndex)
                } else if table == nil, !trimmed.isEmpty, !trimmed.hasPrefix("#") {
                    throw ManualConfigurationError.unsupportedConfig
                }
            }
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
                        } else if index + 2 < chars.count && chars[index + 1] == current
                            && chars[index + 2] == current
                        {
                            index += 2
                            while index + 1 < chars.count && chars[index + 1] == current {
                                index += 1
                            }
                            quote = nil
                            multiline = false
                        }
                    }
                } else {
                    if char == "#" { break }
                    if char == "\"" || char == "'" {
                        quote = char
                        multiline =
                            index + 2 < chars.count && chars[index + 1] == char
                            && chars[index + 2] == char
                        if multiline { index += 2 }
                    } else if char == "[" || char == "{" {
                        depth += 1
                    } else if char == "]" || char == "}" {
                        depth -= 1
                    }
                }
                index += 1
            }
            guard depth >= 0, quote == nil || multiline else {
                throw ManualConfigurationError.unsupportedConfig
            }
            if quote == nil && depth == 0, let pending = statement {
                let range = pending.start..<(lineIndex + 1)
                roots[pending.key] = Entry(range: range, text: lines[range].joined(separator: "\n"))
                statement = nil
            }
        }
        guard quote == nil, depth == 0 else { throw ManualConfigurationError.unsupportedConfig }
        if let table { tables[table.name] = table.start..<lines.count }
    }

    func settings(in range: Range<Int>) -> [String] {
        lines[range].map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}
