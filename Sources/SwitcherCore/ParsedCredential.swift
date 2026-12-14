import Foundation

public enum ISO8601Timestamp {
    // Cumulative days in a common year, with a sentinel for December.
    private static let monthStarts = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334, 365]

    public static func parse(_ text: String) -> Date? {
        var input = text.utf8.makeIterator()

        func number(_ width: Int) -> Int? {
            var value = 0
            for _ in 0..<width {
                guard let byte = input.next(), byte >= 48, byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            return value
        }

        guard let year = number(4), input.next() == 45,
              let month = number(2), (1...12).contains(month), input.next() == 45,
              let day = number(2), let separator = input.next(), separator == 84 || separator == 116,
              let hour = number(2), hour < 24, input.next() == 58,
              let minute = number(2), minute < 60, input.next() == 58,
              let second = number(2), second < 60 else { return nil }

        let leap = year.isMultiple(of: 4) && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
        let monthLength = monthStarts[month] - monthStarts[month - 1] + (leap && month == 2 ? 1 : 0)
        guard day >= 1, day <= monthLength else { return nil }

        var zone = input.next()
        var fraction = 0.0
        if zone == 46 { // "."
            var place = 0.1
            zone = input.next()
            guard let first = zone, (48...57).contains(first) else { return nil }
            while let byte = zone, (48...57).contains(byte) {
                fraction += Double(byte - 48) * place
                place *= 0.1
                zone = input.next()
            }
        }

        var offset = 0
        switch zone {
        case 90, 122: break // Z, z
        case 43, 45: // +, -
            guard let hours = number(2), hours < 24, let nextByte = input.next() else { return nil }
            let minutes: Int
            if nextByte == 58 { // ":"
                guard let parsedMinutes = number(2), parsedMinutes < 60 else { return nil }
                minutes = parsedMinutes
            } else if nextByte >= 48, nextByte <= 57,
                      let secondDigit = input.next(), secondDigit >= 48, secondDigit <= 57 {
                let parsedMinutes = Int(nextByte - 48) * 10 + Int(secondDigit - 48)
                guard parsedMinutes < 60 else { return nil }
                minutes = parsedMinutes
            } else {
                return nil
            }
            offset = (hours * 3600 + minutes * 60) * (zone == 43 ? 1 : -1)
        default: return nil
        }
        guard input.next() == nil else { return nil }

        // Count Gregorian days from year zero. 2001-01-01 is Foundation's reference date.
        let leapDays = (year + 3) / 4 - (year + 99) / 100 + (year + 399) / 400
        let dayOfYear = monthStarts[month - 1] + (leap && month > 2 ? 1 : 0) + day - 1
        let days = year * 365 + leapDays + dayOfYear - 730_851
        let seconds = days * 86_400 + hour * 3600 + minute * 60 + second - offset
        return Date(timeIntervalSinceReferenceDate: Double(seconds) + fraction)
    }

    // Proleptic Gregorian 0000-01-01T00:00:00Z through 9999-12-31T23:59:59Z.
    private static let minRepresentableEpoch: Double = -62_167_219_200.0
    private static let maxRepresentableEpochExclusive: Double = 253_402_300_800.0

    public static func format(_ date: Date) -> String? {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite,
              interval >= minRepresentableEpoch,
              interval < maxRepresentableEpochExclusive else { return nil }
        let totalSeconds = Int64(floor(interval))
        var days = totalSeconds / 86_400
        var secondsOfDay = totalSeconds % 86_400
        if secondsOfDay < 0 {
            secondsOfDay += 86_400
            days -= 1
        }
        // Howard Hinnant's civil-from-days algorithm (Gregorian proleptic calendar).
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = UInt64(z - era * 146_097)
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
        let y = Int64(yoe) + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp < 10 ? mp + 3 : mp - 9)
        let year = Int(y + (month <= 2 ? 1 : 0))
        guard year >= 0, year <= 9999 else { return nil }
        let hour = Int(secondsOfDay / 3600)
        let minute = Int((secondsOfDay % 3600) / 60)
        let second = Int(secondsOfDay % 60)

        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { buf in
            buf[0] = UInt8(48 + (year / 1000) % 10)
            buf[1] = UInt8(48 + (year / 100) % 10)
            buf[2] = UInt8(48 + (year / 10) % 10)
            buf[3] = UInt8(48 + year % 10)
            buf[4] = 45
            buf[5] = UInt8(48 + month / 10)
            buf[6] = UInt8(48 + month % 10)
            buf[7] = 45
            buf[8] = UInt8(48 + day / 10)
            buf[9] = UInt8(48 + day % 10)
            buf[10] = 84
            buf[11] = UInt8(48 + hour / 10)
            buf[12] = UInt8(48 + hour % 10)
            buf[13] = 58
            buf[14] = UInt8(48 + minute / 10)
            buf[15] = UInt8(48 + minute % 10)
            buf[16] = 58
            buf[17] = UInt8(48 + second / 10)
            buf[18] = UInt8(48 + second % 10)
            buf[19] = 90
            return String(decoding: buf, as: UTF8.self)
        }
    }

    public static let encodeDateStrategy: JSONEncoder.DateEncodingStrategy = .custom { date, encoder in
        guard let formatted = format(date) else {
            throw EncodingError.invalidValue(
                date,
                EncodingError.Context(
                    codingPath: encoder.codingPath,
                    debugDescription: "Date is outside the representable ISO-8601 range."
                )
            )
        }
        var container = encoder.singleValueContainer()
        try container.encode(formatted)
    }

    public static let decodeDateStrategy: JSONDecoder.DateDecodingStrategy = .custom { decoder in
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let date = parse(text) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected date string to be ISO8601-formatted."
            )
        }
        return date
    }
}

/// Decodes an `auth.json` payload and its embedded `id_token` claims once so
/// identity recognition, historical snapshots, and live subscription queries
/// share one parsing pass while enforcing their distinct validation rules.
struct ParsedCredential: Sendable {
    static let maximumCredentialBytes = 1_048_576

    private static let base64URLTable: [UInt8] = {
        var table = [UInt8](repeating: 0xFF, count: 128)
        for i in 0..<26 {
            table[Int(UInt8(ascii: "A")) + i] = UInt8(i)
            table[Int(UInt8(ascii: "a")) + i] = UInt8(i + 26)
        }
        for i in 0..<10 {
            table[Int(UInt8(ascii: "0")) + i] = UInt8(i + 52)
        }
        table[Int(UInt8(ascii: "-"))] = 62
        table[Int(UInt8(ascii: "+"))] = 62
        table[Int(UInt8(ascii: "_"))] = 63
        table[Int(UInt8(ascii: "/"))] = 63
        return table
    }()

    let hasTokens: Bool
    let selectedAccountID: String?
    let tokenAccountID: String?
    /// Workspace named by the access token's own claims, when it is a readable JWT.
    let accessAccountID: String?
    let email: String?
    let rawEmail: String?
    /// The ChatGPT user named by the ID token, when it says.
    let userID: String?
    let rawAccessToken: String?
    let rawRefreshToken: String?
    /// When Codex last renewed this login's tokens (`last_refresh`).
    let lastRefresh: Date?
    let planType: String?
    let subscriptionActiveUntilText: String?
    let subscriptionLastCheckedText: String?

    /// The refresh token, when this is a ChatGPT login that has one.
    var refreshToken: String? {
        guard hasTokens, let token = rawRefreshToken, !token.isEmpty else { return nil }
        return token
    }

    /// True when `other` belongs to the same ChatGPT user (ID-token user and email), as every
    /// workspace copy of one sign-in does. It only guards a refresh-token match: a separate
    /// sign-in of the same user never holds the same refresh token.
    func isSameUser(as other: ParsedCredential) -> Bool {
        guard hasTokens, other.hasTokens else { return false }
        var compared = false
        if let mine = userID, let theirs = other.userID {
            guard mine == theirs else { return false }
            compared = true
        }
        if let mine = email, let theirs = other.email {
            guard mine.equalsIgnoringCase(theirs) else { return false }
            compared = true
        }
        if compared { return true }
        guard let mine = tokenAccountID, let theirs = other.tokenAccountID else { return false }
        return mine == theirs
    }

    /// `data` with only `tokens.refresh_token` changed to `newToken`, every other byte kept, or
    /// nil when the token cannot be replaced without touching anything else.
    static func replacingRefreshToken(in data: Data, with newToken: String) -> Data? {
        guard let current = try? decode(data), let oldToken = current.refreshToken,
              !newToken.isEmpty, oldToken != newToken else { return nil }
        let old = Array(jsonStringLiteral(oldToken).utf8)
        let bytes = [UInt8](data)
        var matches: [Int] = []
        if bytes.count >= old.count {
            for start in 0...(bytes.count - old.count) where bytes[start] == old[0] {
                if bytes[start..<(start + old.count)].elementsEqual(old) { matches.append(start) }
            }
        }
        guard matches.count == 1 else { return nil }
        var result = bytes
        result.replaceSubrange(matches[0]..<(matches[0] + old.count), with: Array(jsonStringLiteral(newToken).utf8))
        let updated = Data(result)
        guard let parsed = try? decode(updated), parsed.refreshToken == newToken,
              parsed.selectedAccountID == current.selectedAccountID,
              parsed.rawAccessToken == current.rawAccessToken,
              parsed.tokenAccountID == current.tokenAccountID, parsed.rawEmail == current.rawEmail,
              parsed.userID == current.userID, parsed.lastRefresh == current.lastRefresh else { return nil }
        return updated
    }

    /// A JSON string literal escaped as Codex (serde_json) writes it.
    private static func jsonStringLiteral(_ value: String) -> String {
        var result = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            case let control where control.value < 0x20:
                result += String(format: "\\u%04x", control.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }

    var localIdentity: AccountIdentity? {
        guard hasTokens, let accountID = selectedAccountID ?? tokenAccountID else { return nil }
        return AccountIdentity(accountID: accountID, email: email)
    }

    /// True when the login is labelled with one workspace (`tokens.account_id`) but was
    /// signed in to another (the ID token's `chatgpt_account_id`). Codex Desktop's in-app
    /// workspace switch produces this without a new sign-in, so the login shares its
    /// sign-in (and refresh token) with the original workspace. It works, but must never
    /// replace a separate sign-in that carries the same workspace label.
    var isWorkspaceSwitchedCopy: Bool {
        guard hasTokens, let selected = selectedAccountID, let home = tokenAccountID else { return false }
        return home != selected
    }

    /// True when the access token already belongs to a different workspace than the label,
    /// so usage reads and requests reach the wrong workspace. Codex CLIs without workspace
    /// routing fall back to the sign-in's own workspace when they refresh a switched login.
    var hasRevertedWorkspace: Bool {
        guard hasTokens, let selected = selectedAccountID, let access = accessAccountID else { return false }
        return access != selected
    }

    static func decode(_ data: Data) throws -> ParsedCredential {
        var hasTokens = false
        var accountID: String?
        var idToken: String?
        var accessToken: String?
        var refreshToken: String?
        var lastRefreshText: String?
        do {
            try FastJSONParser.parseObject(from: data) { parser in
                var seenTokens = false
                var seenLastRefresh = false
                try parser.members { key, parser in
                    if key == "tokens", !seenTokens {
                        seenTokens = true
                        if parser.consume("null") { return }
                        hasTokens = true
                        var seenAccount = false
                        var seenID = false
                        var seenAccess = false
                        var seenRefresh = false
                        try parser.members { subkey, parser in
                            switch subkey {
                            case "account_id" where !seenAccount:
                                seenAccount = true
                                accountID = try parser.optionalString()
                            case "id_token" where !seenID:
                                seenID = true
                                idToken = try parser.optionalString()
                            case "access_token" where !seenAccess:
                                seenAccess = true
                                accessToken = try parser.optionalString()
                            case "refresh_token" where !seenRefresh:
                                seenRefresh = true
                                refreshToken = try parser.optionalString()
                            default:
                                try parser.skipValue(depth: 2)
                            }
                        }
                    } else if key == "last_refresh", !seenLastRefresh {
                        seenLastRefresh = true
                        // Any other value leaves the renewal time unknown.
                        if parser.peek == 0x22 { lastRefreshText = try parser.string() }
                        else { try parser.skipValue(depth: 1) }
                    } else {
                        try parser.skipValue(depth: 1)
                    }
                }
            }
        } catch {
            throw CodexClientError.identityUnavailable
        }

        var rawEmail: String?
        var tokenAccountID: String?
        var userID: String?
        var planType: String?
        var activeUntilText: String?
        var lastCheckedText: String?
        if hasTokens, let idToken {
            let claims = try decodeClaims(idToken)
            rawEmail = claims.email
            tokenAccountID = claims.accountID
            userID = claims.chatGPTUserID ?? claims.userID
            planType = claims.planType
            activeUntilText = claims.activeUntil
            lastCheckedText = claims.lastChecked
        }
        // Access tokens may be opaque; only a readable JWT contributes a workspace claim.
        let accessAccountID = hasTokens ? accessToken.flatMap { try? decodeClaims($0).accountID } : nil

        return ParsedCredential(
            hasTokens: hasTokens,
            selectedAccountID: nonempty(accountID),
            tokenAccountID: nonempty(tokenAccountID),
            accessAccountID: nonempty(accessAccountID),
            email: nonempty(rawEmail),
            rawEmail: rawEmail,
            userID: nonempty(userID),
            rawAccessToken: accessToken,
            rawRefreshToken: refreshToken,
            lastRefresh: lastRefreshText.flatMap(ISO8601Timestamp.parse),
            planType: planType,
            subscriptionActiveUntilText: activeUntilText,
            subscriptionLastCheckedText: lastCheckedText
        )
    }

    func subscriptionSnapshot(expectedAccountID: String?, expectedEmail: String?) -> SubscriptionSnapshot? {
        guard hasTokens else { return nil }
        if let expectedAccountID, !expectedAccountID.isEmpty {
            guard tokenAccountID == expectedAccountID else { return nil }
        } else if let expectedEmail, !expectedEmail.isEmpty {
            guard let rawEmail, rawEmail.equalsIgnoringCase(expectedEmail) else { return nil }
        } else {
            return nil
        }
        if let expectedEmail, !expectedEmail.isEmpty, let rawEmail,
           !rawEmail.equalsIgnoringCase(expectedEmail) {
            return nil
        }
        if let planType, planType.equalsIgnoringCase("free") { return nil }
        guard let untilText = subscriptionActiveUntilText,
              let checkedText = subscriptionLastCheckedText,
              let activeUntil = ISO8601Timestamp.parse(untilText),
              let lastChecked = ISO8601Timestamp.parse(checkedText)
        else { return nil }
        return SubscriptionSnapshot(activeUntil: activeUntil, lastChecked: lastChecked)
    }

    func validatedSubscriptionLogin(
        expectedAccountID: String?,
        expectedEmail: String?
    ) throws -> (accountID: String, accessToken: String) {
        guard let expectedAccountID, Self.validHeaderValue(expectedAccountID),
              let accessToken = rawAccessToken, Self.validHeaderValue(accessToken),
              let identity = localIdentity, identity.accountID == expectedAccountID else {
            throw LiveSubscriptionError.invalidCredential
        }
        if let expectedEmail = Self.nonempty(expectedEmail) {
            guard let actualEmail = identity.email, actualEmail.equalsIgnoringCase(expectedEmail) else {
                throw LiveSubscriptionError.invalidCredential
            }
        }
        return (expectedAccountID, accessToken)
    }

    private static func validHeaderValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { $0 > 32 && $0 < 127 }
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        if let first = value.utf8.first, first > 32, first < 127 { return value }
        guard value.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return nil
        }
        return value
    }

    private struct DecodedClaims {
        var email: String?
        var accountID: String?
        var chatGPTUserID: String?
        var userID: String?
        var planType: String?
        var activeUntil: String?
        var lastChecked: String?
    }

    private static func decodeBase64URL(_ slice: Substring.UTF8View) -> [UInt8]? {
        let originalCount = slice.count
        var count = originalCount
        var end = slice.endIndex
        while count > 0 {
            let prev = slice.index(before: end)
            if slice[prev] == 61 { // '='
                end = prev
                count -= 1
            } else {
                break
            }
        }
        let paddingCount = originalCount - count
        guard paddingCount <= 2, paddingCount == 0 || originalCount.isMultiple(of: 4) else { return nil }
        let remainder = count & 3
        guard remainder != 1 else { return nil }
        let outputCount = (count / 4) * 3 + (remainder == 2 ? 1 : (remainder == 3 ? 2 : 0))
        var out = [UInt8]()
        out.reserveCapacity(outputCount)

        let table = base64URLTable
        var cursor = slice.startIndex
        let fullQuads = count / 4
        for _ in 0..<fullQuads {
            let b0 = slice[cursor]; cursor = slice.index(after: cursor)
            let b1 = slice[cursor]; cursor = slice.index(after: cursor)
            let b2 = slice[cursor]; cursor = slice.index(after: cursor)
            let b3 = slice[cursor]; cursor = slice.index(after: cursor)
            guard b0 < 128, b1 < 128, b2 < 128, b3 < 128 else { return nil }
            let v0 = table[Int(b0)], v1 = table[Int(b1)], v2 = table[Int(b2)], v3 = table[Int(b3)]
            guard (v0 | v1 | v2 | v3) < 64 else { return nil }
            out.append((v0 << 2) | (v1 >> 4))
            out.append((v1 << 4) | (v2 >> 2))
            out.append((v2 << 6) | v3)
        }
        if remainder == 2 {
            let b0 = slice[cursor]; cursor = slice.index(after: cursor)
            let b1 = slice[cursor]
            guard b0 < 128, b1 < 128 else { return nil }
            let v0 = table[Int(b0)], v1 = table[Int(b1)]
            guard (v0 | v1) < 64 else { return nil }
            out.append((v0 << 2) | (v1 >> 4))
        } else if remainder == 3 {
            let b0 = slice[cursor]; cursor = slice.index(after: cursor)
            let b1 = slice[cursor]; cursor = slice.index(after: cursor)
            let b2 = slice[cursor]
            guard b0 < 128, b1 < 128, b2 < 128 else { return nil }
            let v0 = table[Int(b0)], v1 = table[Int(b1)], v2 = table[Int(b2)]
            guard (v0 | v1 | v2) < 64 else { return nil }
            out.append((v0 << 2) | (v1 >> 4))
            out.append((v1 << 4) | (v2 >> 2))
        }
        return out
    }

    private static func decodeClaims(_ token: String) throws -> DecodedClaims {
        let bytes = token.utf8
        guard let first = bytes.firstIndex(of: 46),
              let last = bytes[bytes.index(after: first)...].firstIndex(of: 46),
              !bytes[bytes.index(after: last)...].contains(46) else {
            throw CodexClientError.identityUnavailable
        }
        let payload = token[bytes.index(after: first)..<last].utf8
        guard let decodedBytes = decodeBase64URL(payload) else {
            throw CodexClientError.identityUnavailable
        }
        do {
            return try decodedBytes.withUnsafeBufferPointer { buffer in
                try FastJSONParser.parseObject(from: buffer) { parser in
                    var claims = DecodedClaims()
                    var seenEmail = false
                    var seenAuth = false
                    try parser.members { key, parser in
                        switch key {
                        case "email" where !seenEmail:
                            seenEmail = true
                            claims.email = try parser.optionalString()
                        case "https://api.openai.com/auth" where !seenAuth:
                            seenAuth = true
                            if parser.consume("null") { return }
                            var seenAccount = false
                            var seenPlan = false
                            var seenUntil = false
                            var seenChecked = false
                            var seenChatGPTUser = false
                            var seenUser = false
                            try parser.members { subkey, parser in
                                switch subkey {
                                case "chatgpt_account_id" where !seenAccount:
                                    seenAccount = true
                                    claims.accountID = try parser.optionalString()
                                case "chatgpt_user_id" where !seenChatGPTUser:
                                    seenChatGPTUser = true
                                    if parser.peek == 0x22 { claims.chatGPTUserID = try parser.string() }
                                    else { try parser.skipValue(depth: 2) }
                                case "user_id" where !seenUser:
                                    seenUser = true
                                    if parser.peek == 0x22 { claims.userID = try parser.string() }
                                    else { try parser.skipValue(depth: 2) }
                                case "chatgpt_plan_type" where !seenPlan:
                                    seenPlan = true
                                    claims.planType = try parser.optionalString()
                                case "chatgpt_subscription_active_until" where !seenUntil:
                                    seenUntil = true
                                    claims.activeUntil = try parser.optionalString()
                                case "chatgpt_subscription_last_checked" where !seenChecked:
                                    seenChecked = true
                                    claims.lastChecked = try parser.optionalString()
                                default:
                                    try parser.skipValue(depth: 2)
                                }
                            }
                        default:
                            try parser.skipValue(depth: 1)
                        }
                    }
                    return claims
                }
            }
        } catch {
            throw CodexClientError.identityUnavailable
        }
    }
}
