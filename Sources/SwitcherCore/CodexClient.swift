import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(AppKit)
import AppKit
#endif
#if os(Windows)
import SwitcherPlatform
#endif

enum JSONValue: Sendable {
    case object([String: JSONValue])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    var objectValue: [String: JSONValue]? {
        guard case let .object(value) = self else { return nil }
        return value
    }

    var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    var doubleValue: Double? {
        guard case let .number(value) = self else { return nil }
        return value
    }

    var intValue: Int? { doubleValue.flatMap(Int.init(exactly:)) }

    var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    subscript(key: String) -> JSONValue? { objectValue?[key] }
}

private struct RPCRemoteError: Sendable {
    let code: Int?
    let message: String
}

private struct RPCEnvelope: Sendable {
    var id: Int?
    var method: String?
    var params: JSONValue?
    var result: JSONValue?
    var error: RPCRemoteError?
}

// Dispatch on the UTF-8 token once. Keep the public, decoder-agnostic JSONValue
// conformance separate from the app-server's newline-delimited wire format.
struct FastJSONParser {
    let bytes: UnsafeBufferPointer<UInt8>
    var index = 0

    static func parseObject<T>(
        from data: Data,
        _ body: (inout Self) throws -> T
    ) throws -> T {
        try data.withUnsafeBytes { raw in
            try parseObject(from: raw.bindMemory(to: UInt8.self), body)
        }
    }

    static func parseObject<T>(
        from buffer: UnsafeBufferPointer<UInt8>,
        _ body: (inout Self) throws -> T
    ) throws -> T {
        var parser = Self(bytes: buffer)
        parser.skipWhitespace()
        let result = try body(&parser)
        parser.skipWhitespace()
        guard parser.index == parser.bytes.count else { throw CodexClientError.malformedResponse }
        return result
    }

    fileprivate static func envelope(from data: Data) throws -> RPCEnvelope {
        try parseObject(from: data) { parser in
            var envelope = RPCEnvelope()
            var seenID = false
            var seenMethod = false
            var seenParams = false
            var seenResult = false
            var seenError = false
            try parser.members { key, parser in
                switch key {
                case "id" where !seenID:
                    seenID = true
                    if !parser.consume("null") { envelope.id = try parser.integer() }
                case "method" where !seenMethod:
                    seenMethod = true
                    if !parser.consume("null") { envelope.method = try parser.string() }
                case "params" where !seenParams:
                    seenParams = true
                    if !parser.consume("null") { envelope.params = try parser.value(depth: 1) }
                case "result" where !seenResult:
                    seenResult = true
                    if !parser.consume("null") { envelope.result = try parser.value(depth: 1) }
                case "error" where !seenError:
                    seenError = true
                    if !parser.consume("null") { envelope.error = try parser.remoteError() }
                default:
                    try parser.skipValue(depth: 1)
                }
            }
            return envelope
        }
    }

    private mutating func remoteError() throws -> RPCRemoteError {
        var code: Int?
        var message: String?
        var seenCode = false
        var seenMessage = false
        try members { key, parser in
            switch key {
            case "code" where !seenCode:
                seenCode = true
                if !parser.consume("null") { code = try parser.integer() }
            case "message" where !seenMessage:
                seenMessage = true
                message = try parser.string()
            default: try parser.skipValue(depth: 2)
            }
        }
        guard let message else { throw CodexClientError.malformedResponse }
        return RPCRemoteError(code: code, message: message)
    }

    var peek: UInt8? { index < bytes.count ? bytes[index] : nil }

    mutating func take(_ byte: UInt8) -> Bool {
        guard peek == byte else { return false }
        index += 1
        return true
    }

    mutating func consume(_ token: StaticString) -> Bool {
        let count = token.utf8CodeUnitCount
        guard bytes.count - index >= count else { return false }
        let start = token.utf8Start
        for offset in 0..<count where bytes[index + offset] != start[offset] {
            return false
        }
        index += count
        return true
    }

    mutating func skipWhitespace() {
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 32 || byte == 9 || byte == 10 || byte == 13 {
                index += 1
            } else {
                break
            }
        }
    }

    mutating func bool() throws -> Bool {
        if consume("true") { return true }
        if consume("false") { return false }
        throw CodexClientError.malformedResponse
    }

    mutating func optionalBool() throws -> Bool? {
        if consume("null") { return nil }
        return try bool()
    }

    mutating func optionalString() throws -> String? {
        if consume("null") { return nil }
        return try string()
    }

    mutating func skipValue(depth: Int) throws {
        guard let byte = peek else { throw CodexClientError.malformedResponse }
        switch byte {
        case 0x7B:
            guard depth < 64 else { throw CodexClientError.malformedResponse }
            index += 1
            skipWhitespace()
            if take(0x7D) { return }
            repeat {
                skipWhitespace()
                try skipString()
                skipWhitespace()
                guard take(0x3A) else { throw CodexClientError.malformedResponse }
                skipWhitespace()
                try skipValue(depth: depth + 1)
                skipWhitespace()
            } while take(0x2C)
            guard take(0x7D) else { throw CodexClientError.malformedResponse }
        case 0x5B:
            guard depth < 64 else { throw CodexClientError.malformedResponse }
            index += 1
            skipWhitespace()
            if take(0x5D) { return }
            repeat {
                skipWhitespace()
                try skipValue(depth: depth + 1)
                skipWhitespace()
            } while take(0x2C)
            guard take(0x5D) else { throw CodexClientError.malformedResponse }
        case 0x22:
            try skipString()
        case 0x74 where consume("true"): break
        case 0x66 where consume("false"): break
        case 0x6E where consume("null"): break
        case 0x2D, 48...57:
            try skipNumber()
        default:
            throw CodexClientError.malformedResponse
        }
    }

    private mutating func skipNumber() throws {
        _ = take(0x2D)
        guard take(48) || digits() else { throw CodexClientError.malformedResponse }
        if take(0x2E), !digits() { throw CodexClientError.malformedResponse }
        if take(0x65) || take(0x45) {
            _ = take(0x2D) || take(0x2B)
            guard digits() else { throw CodexClientError.malformedResponse }
        }
    }

    private mutating func skipString() throws {
        guard take(0x22) else { throw CodexClientError.malformedResponse }
        while index < bytes.count {
            let start = index
            while index < bytes.count {
                let byte = bytes[index]
                if byte < 0x20 || byte == 0x22 || byte == 0x5C { break }
                index += 1
            }
            if index > start {
                let span = bytes[start..<index]
                if span.contains(where: { $0 >= 0x80 }) {
                    if #available(macOS 15, *) {
                        guard String(validating: span, as: UTF8.self) != nil else { throw CodexClientError.malformedResponse }
                    } else {
                        guard String(decoding: span, as: UTF8.self).utf8.elementsEqual(span) else { throw CodexClientError.malformedResponse }
                    }
                }
            }
            if take(0x22) { return }
            guard take(0x5C), let escape = peek else { throw CodexClientError.malformedResponse }
            index += 1
            switch escape {
            case 0x22, 0x2F, 0x5C, 0x62, 0x66, 0x6E, 0x72, 0x74: break
            case 0x75:
                let unit = try hexQuad()
                if (0xD800...0xDBFF).contains(unit) {
                    guard consume("\\u") else { throw CodexClientError.malformedResponse }
                    let low = try hexQuad()
                    guard (0xDC00...0xDFFF).contains(low) else { throw CodexClientError.malformedResponse }
                } else if (0xDC00...0xDFFF).contains(unit) {
                    throw CodexClientError.malformedResponse
                }
            default: throw CodexClientError.malformedResponse
            }
        }
        throw CodexClientError.malformedResponse
    }

    mutating func members(_ field: (String, inout Self) throws -> Void) throws {
        guard take(0x7B) else { throw CodexClientError.malformedResponse }
        skipWhitespace()
        if take(0x7D) { return }
        repeat {
            skipWhitespace()
            let key = try string()
            skipWhitespace()
            guard take(0x3A) else { throw CodexClientError.malformedResponse }
            skipWhitespace()
            try field(key, &self)
            skipWhitespace()
        } while take(0x2C)
        guard take(0x7D) else { throw CodexClientError.malformedResponse }
    }

    mutating func value(depth: Int) throws -> JSONValue {
        guard let byte = peek else { throw CodexClientError.malformedResponse }
        switch byte {
        case 0x7B:
            guard depth < 64 else { throw CodexClientError.malformedResponse }
            var fields: [String: JSONValue] = [:]
            try members { key, parser in
                let value = try parser.value(depth: depth + 1)
                if fields[key] == nil { fields[key] = value }
            }
            return .object(fields)
        case 0x5B:
            guard depth < 64 else { throw CodexClientError.malformedResponse }
            index += 1
            skipWhitespace()
            var values: [JSONValue] = []
            if take(0x5D) { return .array(values) }
            repeat {
                skipWhitespace()
                values.append(try value(depth: depth + 1))
                skipWhitespace()
            } while take(0x2C)
            guard take(0x5D) else { throw CodexClientError.malformedResponse }
            return .array(values)
        case 0x22: return .string(try string())
        case 0x74 where consume("true"): return .bool(true)
        case 0x66 where consume("false"): return .bool(false)
        case 0x6E where consume("null"): return .null
        case 0x2D, 48...57:
            let token = try numberToken()
            guard let number = Double(token), number.isFinite else { throw CodexClientError.malformedResponse }
            return .number(number)
        default: throw CodexClientError.malformedResponse
        }
    }

    private mutating func digits() -> Bool {
        let start = index
        while let byte = peek, (48...57).contains(byte) { index += 1 }
        return index > start
    }

    private mutating func numberToken() throws -> String {
        let start = index
        _ = take(0x2D)
        guard take(48) || digits() else { throw CodexClientError.malformedResponse }
        if take(0x2E), !digits() { throw CodexClientError.malformedResponse }
        if take(0x65) || take(0x45) {
            _ = take(0x2D) || take(0x2B)
            guard digits() else { throw CodexClientError.malformedResponse }
        }
        return String(decoding: bytes[start..<index], as: UTF8.self)
    }

    private mutating func integer() throws -> Int {
        let token = try numberToken()
        if let integer = Int(token) { return integer }
        // IDs and error codes must stay exact even above Double's 53-bit precision.
        // Move the decimal point for integral spellings such as 1.0 and 10e-1.
        let unsigned = token.drop(while: { $0 == "-" })
        let mantissa = unsigned.prefix { $0 != "e" && $0 != "E" }
        let whole = mantissa.prefix { $0 != "." }
        let fraction = mantissa.dropFirst(whole.count).dropFirst()
        let significant = (whole + fraction).drop(while: { $0 == "0" })
        if significant.isEmpty { return 0 }
        let exponentText = unsigned.dropFirst(mantissa.count).dropFirst()
        guard let exponent = exponentText.isEmpty ? 0 : Int(exponentText) else {
            throw CodexClientError.malformedResponse
        }
        let (shift, overflow) = exponent.subtractingReportingOverflow(fraction.count)
        guard !overflow, shift >= -significant.count, shift <= 19 else { throw CodexClientError.malformedResponse }
        let trim = max(0, -shift)
        guard significant.suffix(trim).allSatisfy({ $0 == "0" }) else { throw CodexClientError.malformedResponse }
        let magnitude = significant.dropLast(trim) + String(repeating: "0", count: max(0, shift))
        guard let integer = Int((token.hasPrefix("-") ? "-" : "") + magnitude) else {
            throw CodexClientError.malformedResponse
        }
        return integer
    }

    mutating func string() throws -> String {
        guard take(0x22) else { throw CodexClientError.malformedResponse }
        var decoded = ""
        while true {
            let start = index
            var isASCII = true
            while index < bytes.count {
                let byte = bytes[index]
                if byte < 0x20 || byte == 0x22 || byte == 0x5C { break }
                if byte >= 0x80 { isASCII = false }
                index += 1
            }
            let span = bytes[start..<index]
            let segment: String
            if isASCII {
                segment = String(decoding: span, as: UTF8.self)
            } else if #available(macOS 15, *) {
                guard let valid = String(validating: span, as: UTF8.self) else { throw CodexClientError.malformedResponse }
                segment = valid
            } else {
                // Foundation's encoding-based initializer strips a leading U+FEFF even inside a JSON string.
                segment = String(decoding: span, as: UTF8.self)
                guard segment.utf8.elementsEqual(span) else { throw CodexClientError.malformedResponse }
            }
            if take(0x22) { return decoded.isEmpty ? segment : decoded + segment }
            guard take(0x5C), let escape = peek else { throw CodexClientError.malformedResponse }
            decoded += segment
            index += 1
            let scalar: Unicode.Scalar
            switch escape {
            case 0x22, 0x2F, 0x5C: scalar = Unicode.Scalar(escape)
            case 0x62: scalar = "\u{8}"
            case 0x66: scalar = "\u{C}"
            case 0x6E: scalar = "\n"
            case 0x72: scalar = "\r"
            case 0x74: scalar = "\t"
            case 0x75:
                var unit = try hexQuad()
                if (0xD800...0xDBFF).contains(unit) {
                    guard consume("\\u") else { throw CodexClientError.malformedResponse }
                    let low = try hexQuad()
                    guard (0xDC00...0xDFFF).contains(low) else { throw CodexClientError.malformedResponse }
                    unit = 0x10000 + ((unit - 0xD800) << 10) + low - 0xDC00
                }
                guard let unicode = Unicode.Scalar(unit) else { throw CodexClientError.malformedResponse }
                scalar = unicode
            default: throw CodexClientError.malformedResponse
            }
            decoded.unicodeScalars.append(scalar)
        }
    }

    private mutating func hexQuad() throws -> UInt32 {
        var result: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = peek else { throw CodexClientError.malformedResponse }
            let nibble: UInt8
            switch byte {
            case 48...57: nibble = byte - 48
            case 65...70: nibble = byte - 65 + 10
            case 97...102: nibble = byte - 97 + 10
            default: throw CodexClientError.malformedResponse
            }
            result = (result << 4) + UInt32(nibble)
            index += 1
        }
        return result
    }
}

private func quotedJSONString(_ value: String) -> String {
    if !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C }) {
        return "\"\(value)\""
    }
    var bytes: [UInt8] = [0x22]
    bytes.reserveCapacity(value.utf8.count + 2)
    let hex = Array("0123456789abcdef".utf8)
    for byte in value.utf8 {
        switch byte {
        case 0x22, 0x5C: bytes.append(0x5C); bytes.append(byte)
        case 0..<0x20: bytes.append(contentsOf: [0x5C, 0x75, 48, 48, hex[Int(byte >> 4)], hex[Int(byte & 15)]])
        default: bytes.append(byte)
        }
    }
    bytes.append(0x22)
    return String(decoding: bytes, as: UTF8.self)
}

private enum RPCRequest {
    case account(refreshToken: Bool)
    case rateLimits
    case consumeCredit(id: String, key: String)
    case login

    func message(id: Int) -> String {
        let method: String
        let params: String
        switch self {
        case let .account(refreshToken):
            method = "account/read"
            params = #"{"refreshToken":\#(refreshToken)}"#
        case .rateLimits:
            method = "account/rateLimits/read"
            params = "{}"
        case let .consumeCredit(credit, key):
            method = "account/rateLimitResetCredit/consume"
            params = #"{"creditId":\#(quotedJSONString(credit)),"idempotencyKey":\#(quotedJSONString(key))}"#
        case .login:
            method = "account/login/start"
            params = #"{"type":"chatgpt","useHostedLoginSuccessPage":true,"appBrand":"codex"}"#
        }
        return #"{"method":"\#(method)","id":\#(id),"params":\#(params)}"#
    }
}

private final class LinePump: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [Data] = []
    private var linesHead = 0
    private var waiters: [CheckedContinuation<Data?, Never>] = []
    private var isFinished = false
    private let maximumQueuedLines = 256

    init(handle: FileHandle) {
        handle.readabilityHandler = { [weak self] readable in
            guard let self else {
                readable.readabilityHandler = nil
                return
            }
            let data = readable.availableData
            guard !data.isEmpty else {
                // Must clear readabilityHandler on EOF to avoid Darwin EV_EOF spin loops.
                readable.readabilityHandler = nil
                self.finish()
                return
            }
            self.consume(data)
        }
    }

    private func consume(_ data: Data) {
        var deliveries: [(CheckedContinuation<Data?, Never>, Data)] = []
        lock.lock()
        guard !isFinished else { lock.unlock(); return }
        // Only scan new bytes. A partial line can span many reads.
        var start = data.startIndex
        for newline in data.indices where data[newline] == 0x0A {
            let fragment = data[start..<newline]
            start = newline + 1
            let line: Data
            if buffer.isEmpty {
                line = fragment
            } else {
                buffer.append(fragment)
                line = buffer
                buffer = Data()
            }
            guard !line.isEmpty else { continue }
            if deliveries.count < waiters.count {
                deliveries.append((waiters[deliveries.count], line))
            } else {
                if lines.count - linesHead == maximumQueuedLines { _ = dequeue() }
                lines.append(line)
            }
        }
        buffer.append(data[start...])
        waiters.removeFirst(deliveries.count)
        lock.unlock()
        for (waiter, line) in deliveries { waiter.resume(returning: line) }
    }

    // Called under lock. Release consumed storage immediately and compact in batches.
    private func dequeue() -> Data? {
        guard linesHead < lines.count else { return nil }
        let line = lines[linesHead]
        lines[linesHead] = Data()
        linesHead += 1
        if linesHead == lines.count || linesHead >= maximumQueuedLines {
            lines.removeFirst(linesHead)
            linesHead = 0
        }
        return line
    }

    func next() async -> Data? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let line = dequeue() {
                lock.unlock()
                continuation.resume(returning: line)
            } else if isFinished {
                lock.unlock()
                continuation.resume(returning: nil)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func finish() {
        lock.lock()
        guard !isFinished else { lock.unlock(); return }
        isFinished = true
        if !buffer.isEmpty {
            lines.append(buffer)
            buffer = Data()
        }
        let pending = waiters
        waiters.removeAll()
        let deliveries = pending.map { _ in dequeue() }
        lock.unlock()
        for (waiter, data) in zip(pending, deliveries) { waiter.resume(returning: data) }
    }
}

private final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private let tailLimit: Int?
    private var buffer = Data()
    private var isFinished = false
    private var waiters: [CheckedContinuation<Data, Never>] = []

    init(handle: FileHandle, tailLimit: Int? = nil) {
        self.handle = handle
        self.tailLimit = tailLimit
        handle.readabilityHandler = { [weak self] readable in
            guard let self else {
                readable.readabilityHandler = nil
                return
            }
            let chunk = readable.availableData
            guard !chunk.isEmpty else {
                readable.readabilityHandler = nil
                self.finish()
                return
            }
            self.lock.lock()
            self.buffer.append(chunk)
            if let tailLimit = self.tailLimit, self.buffer.count > tailLimit {
                self.buffer.removeFirst(self.buffer.count - tailLimit)
            }
            self.lock.unlock()
        }
    }

    func finish() {
        handle.readabilityHandler = nil
        lock.lock()
        guard !isFinished else { lock.unlock(); return }
        isFinished = true
        let snapshot = buffer
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume(returning: snapshot) }
    }

    func data() async -> Data {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isFinished {
                let snapshot = buffer
                lock.unlock()
                continuation.resume(returning: snapshot)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func trimmedUTF8() async -> String {
        String(decoding: await data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// The termination handler may fire before a wait is registered. Latch the exit
// and remove timed-out waiters so escalation never consumes a later notification.
private final class ProcessExitSignal: @unchecked Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<Bool, Never>
        let timer: Task<Void, Never>?
    }

    private let lock = NSLock()
    private var exited = false
    private var waiters: [UUID: Waiter] = [:]

    func signal() {
        lock.lock()
        exited = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending.values {
            waiter.timer?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    @discardableResult
    func wait(timeout: Duration? = nil) async -> Bool {
        await withCheckedContinuation { continuation in
            lock.lock()
            if exited {
                lock.unlock()
                continuation.resume(returning: true)
                return
            }
            let id = UUID()
            let timer = timeout.map { duration in
                Task {
                    do { try await Task.sleep(for: duration) } catch { return }
                    let waiter = lock.withLock { waiters.removeValue(forKey: id) }
                    waiter?.continuation.resume(returning: false)
                }
            }
            waiters[id] = Waiter(continuation: continuation, timer: timer)
            lock.unlock()
        }
    }
}

private actor JSONRPCSession {
    private static let isolatedArguments = [
        "app-server",
        "-c", "cli_auth_credentials_store=\"file\"",
        "-c", "features.plugins=false",
        "-c", "features.remote_plugin=false",
        "-c", "features.apps=false",
        "-c", "features.shell_snapshot=false",
    ]

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let errorOutput: FileHandle
    private let pump: LinePump
    private let stderrDrain: PipeDrain
    private let exitSignal = ProcessExitSignal()
    private var didTimeout = false
    private var pendingNotifications: [RPCEnvelope] = []
    private let stopState = SessionStopState()
    private var didStop = false

    init(executableURL: URL, profileHome: URL, environment inheritedEnvironment: [String: String],
         modelCatalog: URL? = nil) throws {
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = Self.isolatedArguments
        if let modelCatalog {
            let quotedPath = quotedJSONString(modelCatalog.path)
            process.arguments?.append(contentsOf: ["-c", "model_catalog_json=\(quotedPath)"])
        }
        var environment = inheritedEnvironment
        environment["CODEX_HOME"] = profileHome.path
        process.environment = environment
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        let pump = LinePump(handle: outputPipe.fileHandleForReading)
        let stderrDrain = PipeDrain(handle: errorPipe.fileHandleForReading, tailLimit: 4_096)
        self.process = process
        input = inputPipe.fileHandleForWriting
        output = outputPipe.fileHandleForReading
        errorOutput = errorPipe.fileHandleForReading
        self.pump = pump
        self.stderrDrain = stderrDrain

        #if canImport(Darwin)
        // Prevent SIGPIPE from terminating the host when a child exits before stdin writes complete.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        #endif

        process.terminationHandler = { [exitSignal] _ in exitSignal.signal() }
        do {
            try process.run()
        } catch {
            output.readabilityHandler = nil
            errorOutput.readabilityHandler = nil
            throw CodexClientError.processLaunchFailed(error.localizedDescription)
        }
    }

    deinit {
        output.readabilityHandler = nil
        errorOutput.readabilityHandler = nil
        try? input.close()
        if process.isRunning { process.terminate() }
        pump.finish()
        stderrDrain.finish()
    }

    var isRunning: Bool { process.isRunning && !didStop }

    func initialize(timeout: Duration, clientVersion: String) async throws {
        let version = quotedJSONString(clientVersion)
        let info = #"{"name":"codex_account_switcher","title":"Codex Account Switcher","version":\#(version)}"#
        try await send(#"{"method":"initialize","id":0,"params":{"clientInfo":\#(info)}}"#, timeout: timeout)
        _ = try await response(id: 0, timeout: timeout)
        try await send(#"{"method":"initialized","params":{}}"#, timeout: timeout)
    }

    func request(_ request: RPCRequest, id: Int, timeout: Duration) async throws -> JSONValue {
        try Task.checkCancellation()
        try await send(request.message(id: id), timeout: timeout)
        let envelope = try await response(id: id, timeout: timeout)
        guard let result = envelope.result else { throw CodexClientError.malformedResponse }
        return result
    }

    func notification(method: String, timeout: Duration) async throws -> JSONValue {
        let envelope = try await receive(
            where: { $0.method == method && $0.id == nil },
            timeout: timeout
        )
        return envelope.params ?? .object([:])
    }

    @discardableResult
    func stop() async -> Bool {
        didStop = true
        output.readabilityHandler = nil
        errorOutput.readabilityHandler = nil
        try? input.close()
        pump.finish()
        stderrDrain.finish()
        let process = process
        let exitSignal = exitSignal
        return await stopState.stop(isRunning: { process.isRunning }) {
            guard process.isRunning else { return true }
            process.terminate()
            if await exitSignal.wait(timeout: .seconds(2)) { return true }
            guard process.isRunning else { return true }
            #if canImport(Darwin) || canImport(Glibc)
            _ = kill(process.processIdentifier, SIGKILL)
            #endif
            return await exitSignal.wait(timeout: .seconds(1)) || !process.isRunning
        }
    }

    private func response(id: Int, timeout: Duration) async throws -> RPCEnvelope {
        try await receive(where: { $0.id == id }, timeout: timeout)
    }

    private func receive(
        where predicate: @escaping @Sendable (RPCEnvelope) -> Bool,
        timeout: Duration
    ) async throws -> RPCEnvelope {
        if let index = pendingNotifications.firstIndex(where: predicate) {
            return pendingNotifications.remove(at: index)
        }
        didTimeout = false
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                await self?.triggerTimeout()
            } catch {}
        }
        defer { timeoutTask.cancel() }

        while let line = await pump.next() {
            let message = try FastJSONParser.envelope(from: line)
            if predicate(message) {
                if let error = message.error {
                    throw CodexClientError.remoteError(code: error.code, message: error.message)
                }
                return message
            }
            if message.method == "account/login/completed", message.id == nil {
                pendingNotifications.append(message)
                if pendingNotifications.count > 16 { pendingNotifications.removeFirst() }
            }
        }
        throw await drainClosedConnectionError()
    }

    private func triggerTimeout() async {
        didTimeout = true
        await stop()
    }

    private func send(_ message: String, timeout: Duration) async throws {
        var data = Data(message.utf8)
        data.append(0x0A)
        do {
            try input.write(contentsOf: data)
        } catch {
            throw await closedConnectionError(timeout: timeout)
        }
    }

    private func closedConnectionError(timeout: Duration) async -> CodexClientError {
        if didTimeout { return .timeout }
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                await self?.triggerTimeout()
            } catch {}
        }
        defer { timeoutTask.cancel() }
        return await drainClosedConnectionError()
    }

    private func drainClosedConnectionError() async -> CodexClientError {
        if didTimeout { return .timeout }
        let details = await stderrDrain.trimmedUTF8()
        if didTimeout { return .timeout }
        if !details.isEmpty { return .connectionClosedWithDetails(details) }
        return .connectionClosed
    }
}

/// The Codex CLI shipped inside the Codex Desktop Store package on Windows.
enum CodexDesktopPackage {
    static let familyName = "OpenAI.Codex_2p2nqsd0c76g0"
    static let bundledCLIPath = "app/resources/codex.exe"

    /// Bundled CLIs of the installed Codex Desktop package, newest package first. Package folders
    /// are versioned and change with every Desktop update, so they are looked up on each launch.
    static func bundledCLIs() -> [URL] {
        #if os(Windows)
        var buffer = [CChar](repeating: 0, count: 32_768)
        guard switcher_package_roots(familyName, &buffer, buffer.count) == 0 else { return [] }
        let text = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return bundledCLIs(inPackageRoots: text.split(separator: "\n").map(String.init))
        #else
        return []
        #endif
    }

    static func bundledCLIs(inPackageRoots roots: [String]) -> [URL] {
        roots.sorted { version(ofPackageRoot: $1).lexicographicallyPrecedes(version(ofPackageRoot: $0)) }
            .map { URL(fileURLWithPath: $0).appendingPathComponent(bundledCLIPath) }
    }

    /// `…\OpenAI.Codex_26.1209.5187.0_x64__2p2nqsd0c76g0` → `[26, 1209, 5187, 0]`.
    static func version(ofPackageRoot root: String) -> [Int] {
        let folder = root.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last ?? ""
        let fields = folder.split(separator: "_", omittingEmptySubsequences: false)
        guard fields.count > 1 else { return [] }
        return fields[1].split(separator: ".").compactMap { Int($0) }
    }
}

public struct CodexExecutableLocator: Sendable {
    public let explicitURL: URL?
    private let desktopApplicationURLs: [URL]
    private let desktopBundledCLIs: @Sendable () -> [URL]

    public init(explicitURL: URL? = nil, desktopApplicationURLs: [URL] = [
        URL(fileURLWithPath: "/Applications/Codex.app"),
        URL(fileURLWithPath: "/Applications/ChatGPT.app"),
    ]) {
        self.init(explicitURL: explicitURL, desktopApplicationURLs: desktopApplicationURLs,
                  desktopBundledCLIs: { CodexDesktopPackage.bundledCLIs() })
    }

    init(
        explicitURL: URL? = nil,
        desktopApplicationURLs: [URL] = [],
        desktopBundledCLIs: @escaping @Sendable () -> [URL]
    ) {
        self.explicitURL = explicitURL
        self.desktopApplicationURLs = desktopApplicationURLs
        self.desktopBundledCLIs = desktopBundledCLIs
    }

    public func locate(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        try locateCandidate(environment: environment).url
    }

    private func locateCandidate(
        environment: [String: String]
    ) throws -> (url: URL, alreadyVerifiedNative: Bool) {
        if let explicitURL, isExecutable(explicitURL.path) {
            return (explicitURL, false)
        }
        let command = environment["CODEX_CLI_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let executable = command.flatMap { $0.isEmpty ? nil : $0 } ?? "codex"
        #if os(Windows)
        if executable.contains("/") || executable.contains("\\") {
            guard URL(fileURLWithPath: executable).path == executable.replacingOccurrences(of: "\\", with: "/")
                    || (executable.count > 2 && executable[executable.index(after: executable.startIndex)] == ":") else {
                throw CodexClientError.executableNotFound
            }
            guard isExecutable(executable) else { throw CodexClientError.executableNotFound }
            return (URL(fileURLWithPath: executable), false)
        }
        // Codex Desktop writes the logins this app saves, and its bundled CLI is the one that
        // understands them: workspace routing and banked reset credits are missing from older
        // CLIs, and a `codex` on PATH (often a global npm install) can lag far behind Desktop.
        // Setting CODEX_CLI_PATH (even to plain `codex`) still selects another CLI.
        if command == nil || command == "",
           let bundled = desktopBundledCLIs().first(where: { isExecutable($0.path) }) {
            return (bundled, false)
        }
        for directory in (environment["Path"] ?? environment["PATH"] ?? "").split(separator: ";") {
            let dirURL = URL(fileURLWithPath: String(directory))
            let candidate = dirURL.appendingPathComponent(
                executable.lowercased().hasSuffix(".exe") ? executable : executable + ".exe")
            if isExecutable(candidate.path) { return (candidate, false) }
            // Support standard Windows global npm installations (`codex.cmd` -> `@openai/codex` native binary).
            if executable.caseInsensitiveCompare("codex") == .orderedSame {
                let npmScript = dirURL.appendingPathComponent("node_modules/@openai/codex/bin/codex.js")
                if FileManager.default.fileExists(atPath: dirURL.appendingPathComponent("codex.cmd").path),
                   let native = try? unwrapOfficialNPMLauncher(npmScript) {
                    return (native, true)
                }
            }
        }
        if command == nil || command == "", let local = environment["LOCALAPPDATA"] {
            let bin = URL(fileURLWithPath: local).appendingPathComponent("OpenAI/Codex/bin")
            let versions = (try? FileManager.default.contentsOfDirectory(at: bin,
                includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for version in versions.sorted(by: {
                let left = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let right = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return left > right
            }) {
                let candidate = version.appendingPathComponent("codex.exe")
                if isExecutable(candidate.path) { return (candidate, false) }
            }
        }
        #else
        if executable.contains("/") {
            guard executable.hasPrefix("/"), isExecutable(executable) else {
                throw CodexClientError.processLaunchFailed("CODEX_CLI_PATH is not executable: \(executable)")
            }
            return (URL(fileURLWithPath: executable), false)
        }
        if let path = environment["PATH"]?
            .split(separator: ":")
            .filter({ $0.hasPrefix("/") })
            .map({ String($0) + "/" + executable })
            .first(where: isExecutable)
        {
            return (URL(fileURLWithPath: path), false)
        }
        #if os(macOS)
        if command == nil || command == "" {
            for applicationURL in desktopApplicationURLs {
                for relativePath in [
                    "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                    "Contents/Resources/codex",
                ] {
                    let bundledCLI = applicationURL.appendingPathComponent(relativePath)
                    if isExecutable(bundledCLI.path) { return (bundledCLI, false) }
                }
            }
        }
        #endif
        #endif
        throw CodexClientError.executableNotFound
    }

    public func launchConfigurationAsync(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        requireDirectExecutable: Bool = false,
        shellTimeout: Duration = .seconds(5)
    ) async throws -> (executable: URL, environment: [String: String]) {
        var environment = environment
        #if !os(Windows)
        if explicitURL == nil {
            do {
                let resolved = try await Self.readLoginShellEnvironmentAsync(environment: environment, timeout: shellTimeout)
                environment["PATH"] = resolved.path
                environment["CODEX_CLI_PATH"] = resolved.codexCLIPath
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                environment = Self.fallbackEnvironment(environment)
            }
        }
        #endif
        return try finalizeLaunchConfiguration(environment: environment, requireDirectExecutable: requireDirectExecutable)
    }

    fileprivate func finalizeLaunchConfiguration(
        environment: [String: String],
        requireDirectExecutable: Bool
    ) throws -> (executable: URL, environment: [String: String]) {
        let located = try locateCandidate(environment: environment)
        if located.alreadyVerifiedNative {
            return (located.url, environment)
        }
        if let native = try unwrapOfficialLauncher(located.url) {
            return (native, environment)
        }
        return (requireDirectExecutable ? try checkedNativeExecutable(located.url) : located.url, environment)
    }

    #if !os(Windows)
    /// A slow or broken login-shell profile (e.g. a conda hook stalling under launchd) must not make
    /// every launch fail: use the inherited environment plus the install dirs a GUI app's minimal PATH lacks.
    private static func fallbackEnvironment(_ environment: [String: String]) -> [String: String] {
        var environment = environment
        var entries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for dir in ["/opt/homebrew/bin", "/usr/local/bin"] where !entries.contains(dir) { entries.append(dir) }
        environment["PATH"] = entries.joined(separator: ":")
        return environment
    }

    private static func parseShellFields(_ bytes: Data, status: Int32) throws -> (path: String, codexCLIPath: String) {
        let fields = String(decoding: bytes, as: UTF8.self).split(separator: "\0", omittingEmptySubsequences: false)
        guard status == 0, fields.count >= 4 else {
            throw CodexClientError.processLaunchFailed("Could not read the login shell's Codex path.")
        }
        return (String(fields[fields.count - 3]), String(fields[fields.count - 2]))
    }

    private static func readLoginShellEnvironmentAsync(
        environment: [String: String],
        timeout: Duration
    ) async throws -> (path: String, codexCLIPath: String) {
        try Task.checkCancellation()
        let shell = Process()
        let output = Pipe()
        let handle = output.fileHandleForReading
        shell.executableURL = URL(fileURLWithPath: environment["SHELL"] ?? "/bin/zsh")
        shell.arguments = ["-l", "-c", "printf '\\0%s\\0%s\\0' \"$PATH\" \"$CODEX_CLI_PATH\""]
        shell.environment = environment
        shell.standardOutput = output
        shell.standardError = FileHandle.nullDevice

        let drain = PipeDrain(handle: handle)
        let exit = ProcessExitSignal()
        shell.terminationHandler = { _ in exit.signal() }
        return try await withThrowingTaskGroup(of: (String, String).self) { group in
            group.addTask {
                try Task.checkCancellation()
                do {
                    try shell.run()
                } catch {
                    drain.finish()
                    throw CodexClientError.processLaunchFailed(error.localizedDescription)
                }
                // Installation after run also covers cancellation during launch.
                return try await withTaskCancellationHandler {
                    await exit.wait()
                    let bytes = await drain.data()
                    try Task.checkCancellation()
                    return try parseShellFields(bytes, status: shell.terminationStatus)
                } onCancel: {
                    drain.finish()
                    Task { await terminateProcessTreeAware(shell, exit: exit) }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CodexClientError.timeout
            }
            defer { group.cancelAll() }
            do {
                let fields = try await group.next()!
                try Task.checkCancellation()
                return fields
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }
    }

    private static func terminateProcessTreeAware(_ process: Process, exit: ProcessExitSignal) async {
        guard process.isRunning else { return }
        process.terminate()
        if await !exit.wait(timeout: .milliseconds(100)), process.isRunning {
            _ = kill(process.processIdentifier, SIGKILL)
        }
    }
    #endif

    /// Unwraps official Codex wrapper scripts (`@openai/codex` `bin/codex.js` or Desktop's
    /// `Contents/Resources/codex-cli/bin/codex`) to their underlying native binary so process
    /// lifecycle management tracks the actual `codex` process directly.
    private func unwrapOfficialLauncher(_ executable: URL) throws -> URL? {
        let resolved = executable.resolvingSymlinksInPath().standardizedFileURL
        if resolved.lastPathComponent == "codex",
           resolved.deletingLastPathComponent().lastPathComponent == "bin",
           resolved.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "codex-cli" {
            let bundled = resolved
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("CodexCLI.app/Contents/MacOS/codex")
            if isExecutable(bundled.path) {
                return try checkedNativeExecutable(bundled)
            }
        }
        return try unwrapOfficialNPMLauncher(executable)
    }

    private func unwrapOfficialNPMLauncher(_ executable: URL) throws -> URL? {
        let resolved = executable.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.lastPathComponent == "codex.js",
              resolved.deletingLastPathComponent().lastPathComponent == "bin" else {
            return nil
        }
        let root = resolved.deletingLastPathComponent().deletingLastPathComponent()
        guard let data = try? Data(contentsOf: root.appendingPathComponent("package.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              manifest["name"] as? String == "@openai/codex",
              let bin = manifest["bin"] as? [String: Any],
              let entry = bin["codex"] as? String,
              root.appendingPathComponent(entry).resolvingSymlinksInPath().standardizedFileURL == resolved else {
            return nil
        }
        let (package, triple, name) = try npmPlatform()
        var vendor = root.appendingPathComponent("vendor")
        var directory = root.standardizedFileURL
        for _ in 0..<256 {
            if directory.lastPathComponent != "node_modules" {
                let dependency = directory.appendingPathComponent("node_modules/\(package)")
                if FileManager.default.fileExists(atPath: dependency.appendingPathComponent("package.json").path) {
                    vendor = dependency.appendingPathComponent("vendor")
                    break
                }
            }
            if directory.path == "/" { break }
            let parent = directory.deletingLastPathComponent().standardizedFileURL
            if parent.path == directory.path { break }
            directory = parent
        }
        for folder in ["bin", "codex"] {
            let native = vendor.appendingPathComponent("\(triple)/\(folder)/\(name)")
            if isExecutable(native.path) {
                return try checkedNativeExecutable(native.resolvingSymlinksInPath())
            }
        }
        throw CodexClientError.processLaunchFailed("The official Codex npm package is missing its native executable.")
    }

    private func checkedNativeExecutable(_ executable: URL) throws -> URL {
        let resolved = executable.resolvingSymlinksInPath()
        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }
        let prefix = Array(try handle.read(upToCount: 4) ?? Data())
        let machHeaders: [[UInt8]] = [
            [0xfe, 0xed, 0xfa, 0xce], [0xce, 0xfa, 0xed, 0xfe],
            [0xfe, 0xed, 0xfa, 0xcf], [0xcf, 0xfa, 0xed, 0xfe],
            [0xca, 0xfe, 0xba, 0xbe], [0xbe, 0xba, 0xfe, 0xca],
            [0xca, 0xfe, 0xba, 0xbf], [0xbf, 0xba, 0xfe, 0xca],
        ]
        let isNative = machHeaders.contains(prefix) || prefix == [0x7f, 0x45, 0x4c, 0x46]
            || prefix.starts(with: [0x4d, 0x5a])
        guard isNative else {
            throw CodexClientError.processLaunchFailed("Credential renewal requires a native Codex executable or its official npm launcher.")
        }
        return resolved
    }

    private func npmPlatform() throws -> (package: String, triple: String, name: String) {
        #if arch(arm64)
        let cpu = "arm64"
        let machine = "aarch64"
        #elseif arch(x86_64)
        let cpu = "x64"
        let machine = "x86_64"
        #else
        throw CodexClientError.processLaunchFailed("Unsupported Codex npm architecture.")
        #endif
        #if os(macOS)
        return ("@openai/codex-darwin-\(cpu)", "\(machine)-apple-darwin", "codex")
        #elseif os(Windows)
        return ("@openai/codex-win32-\(cpu)", "\(machine)-pc-windows-msvc", "codex.exe")
        #elseif os(Linux)
        return ("@openai/codex-linux-\(cpu)", "\(machine)-unknown-linux-musl", "codex")
        #else
        throw CodexClientError.processLaunchFailed("Unsupported Codex npm platform.")
        #endif
    }

    func isExecutable(_ path: String) -> Bool {
        #if os(Windows)
        var isDirectory: ObjCBool = false
        return path.lowercased().hasSuffix(".exe")
            && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && !isDirectory.boolValue
        #else
        FileManager.default.isExecutableFile(atPath: path)
        #endif
    }
}

private actor LaunchConfigurationCache {
    private struct Entry {
        let executable: URL
        let environment: [String: String]
        let profileEnvironment: [String: String]
        let resolvedAt: ContinuousClock.Instant
    }

    private var cached: Entry?
    private var inFlight: Task<Void, Never>?
    private var waiters: [UUID: CheckedContinuation<Entry, any Error>] = [:]
    private let ttl: Duration = .seconds(300)

    func resolve(
        using locator: CodexExecutableLocator,
        environment: [String: String]?,
        requireDirectExecutable: Bool,
        profileOnly: Bool
    ) async throws -> (executable: URL, environment: [String: String]) {
        try Task.checkCancellation()
        if environment != nil || locator.explicitURL != nil {
            let launch = try await locator.launchConfigurationAsync(
                environment: environment ?? ProcessInfo.processInfo.environment,
                requireDirectExecutable: requireDirectExecutable
            )
            return (launch.executable, profileOnly ? CodexClient.profileEnvironment(launch.environment) : launch.environment)
        }

        let entry: Entry
        if let cached, ContinuousClock.now - cached.resolvedAt < ttl, locator.isExecutable(cached.executable.path) {
            entry = cached
        } else {
            do {
                entry = try await sharedResolution(using: locator)
            } catch {
                try Task.checkCancellation()
                throw error
            }
            try Task.checkCancellation()
        }
        // A symlink or wrapper may have been replaced since the ordinary launch.
        // Credential renewal always revalidates the native binary using the cached login PATH.
        let executable = requireDirectExecutable
            ? try locator.finalizeLaunchConfiguration(environment: entry.environment, requireDirectExecutable: true).executable
            : entry.executable
        return (executable, profileOnly ? entry.profileEnvironment : entry.environment)
    }

    private func sharedResolution(using locator: CodexExecutableLocator) async throws -> Entry {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters[id] = continuation
                guard inFlight == nil else { return }
                inFlight = Task {
                    let result: Result<Entry, any Error>
                    do {
                        let launch = try await locator.launchConfigurationAsync()
                        let entry = Entry(executable: launch.executable, environment: launch.environment,
                                          profileEnvironment: CodexClient.profileEnvironment(launch.environment),
                                          resolvedAt: .now)
                        result = .success(entry)
                    } catch { result = .failure(error) }
                    // The last waiter may have cancelled and a new flight started.
                    guard !Task.isCancelled else { return }
                    if case let .success(entry) = result { cached = entry }
                    let pending = waiters
                    waiters.removeAll()
                    inFlight = nil
                    for waiter in pending.values { waiter.resume(with: result) }
                }
            }
        } onCancel: { Task { await self.cancelWaiter(id) } }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        if waiters.isEmpty {
            inFlight?.cancel()
            inFlight = nil
        }
        waiter.resume(throwing: CancellationError())
    }
}

public enum ResetCreditOutcome: String, Codable, Sendable {
    case reset, nothingToReset, noCredit, alreadyRedeemed
}

public protocol AccountClient: CodexIdentityReading {
    func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage
    func stopUsageSessions() async throws
    func stopUsageSession(profileHome: URL) async throws
    func forgetUsageSession(profileHome: URL) async throws
    func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome
    func refreshIdentity(profileHome: URL) async throws -> AccountIdentity
    func login(profileHome: URL) async throws -> AccountIdentity
}

extension AccountClient {
    public func readWeeklyUsage(profileHome: URL) async throws -> WeeklyUsage {
        try await readWeeklyUsage(profileHome: profileHome, expectedAccountID: nil)
    }
    public func stopUsageSessions() async throws {}
    public func stopUsageSession(profileHome: URL) async throws { try await stopUsageSessions() }
    public func forgetUsageSession(profileHome: URL) async throws { try await stopUsageSession(profileHome: profileHome) }

    public func refreshIdentity(profileHome: URL) async throws -> AccountIdentity {
        throw CodexClientError.identityUnavailable
    }
}

public struct CodexClient: AccountClient {
    public let locator: CodexExecutableLocator
    public let requestTimeout: Duration
    public let clientVersion: String
    private let usageSessions: UsageSessions
    private let launchCache = LaunchConfigurationCache()
    private let baseEnvironment: [String: String]?
    private let openBrowser: @Sendable (URL) async throws -> Void

    public init(
        locator: CodexExecutableLocator = .init(),
        requestTimeout: Duration = .seconds(20),
        clientVersion: String = SwitcherVersion.current,
        usageSessionIdleTimeout: Duration = .seconds(90),
        openBrowser: @escaping @Sendable (URL) async throws -> Void = CodexClient.defaultOpenBrowser
    ) {
        self.usageSessions = UsageSessions(idleTimeout: usageSessionIdleTimeout)
        self.locator = locator
        self.requestTimeout = requestTimeout
        self.clientVersion = clientVersion
        self.baseEnvironment = nil
        self.openBrowser = openBrowser
    }

    init(
        locator: CodexExecutableLocator = .init(),
        requestTimeout: Duration = .seconds(20),
        clientVersion: String = SwitcherVersion.current,
        usageSessionIdleTimeout: Duration = .seconds(90),
        environment: [String: String],
        openBrowser: @escaping @Sendable (URL) async throws -> Void = CodexClient.defaultOpenBrowser
    ) {
        self.usageSessions = UsageSessions(idleTimeout: usageSessionIdleTimeout)
        self.locator = locator
        self.requestTimeout = requestTimeout
        self.clientVersion = clientVersion
        self.baseEnvironment = environment
        self.openBrowser = openBrowser
    }

    public static func isSafeSignInURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased(),
              !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        return scheme == "http" && ["localhost", "127.0.0.1", "::1"].contains(host)
    }

    @Sendable
    public static func defaultOpenBrowser(_ url: URL) async throws {
        guard isSafeSignInURL(url) else {
            throw CodexClientError.loginFailed("Unsupported sign-in URL.")
        }
        #if canImport(AppKit)
        guard await MainActor.run(body: { NSWorkspace.shared.open(url) }) else {
            throw CodexClientError.loginFailed("The sign-in page could not be opened.")
        }
        #else
        throw CodexClientError.loginFailed("A native browser adapter is required.")
        #endif
    }

    public func readIdentity(profileHome: URL) async throws -> AccountIdentity {
        let result = try await withSession(profileHome: profileHome, useProfileAuthenticationOnly: true) { session in
            try await session.request(.account(refreshToken: false), id: 1, timeout: requestTimeout)
        }
        return try parseIdentity(result, profileHome: profileHome)
    }

    public func readWeeklyUsage(profileHome: URL, expectedAccountID: String?) async throws -> WeeklyUsage {
        let worker = await usageSessions.worker(for: profileHome)
        let locator = locator
        let launchCache = launchCache
        let baseEnvironment = baseEnvironment
        let result = try await worker.read(
            resolveLaunch: {
                try await launchCache.resolve(
                    using: locator,
                    environment: baseEnvironment,
                    requireDirectExecutable: false,
                    profileOnly: true
                )
            },
            timeout: requestTimeout,
            clientVersion: clientVersion
        )
        try validateQuotaAccountID(result, profileHome: profileHome, expectedAccountID: expectedAccountID)
        let availableCount = result["rateLimitResetCredits"]?["availableCount"]?.intValue
        let credits: [BankedResetCredit]?
        switch result["rateLimitResetCredits"]?["credits"] {
        case let .array(rows):
            credits = try rows.map { row in
                guard let id = row["id"]?.stringValue, !id.isEmpty,
                      let status = row["status"]?.stringValue,
                      let resetType = row["resetType"]?.stringValue else {
                    throw CodexClientError.malformedResponse
                }
                let expiresAt: Date?
                switch row["expiresAt"] {
                case .none, .null: expiresAt = nil
                case let .number(seconds) where seconds.isFinite:
                    expiresAt = Date(timeIntervalSince1970: seconds)
                default: throw CodexClientError.malformedResponse
                }
                return BankedResetCredit(id: id, status: status, resetType: resetType, expiresAt: expiresAt)
            }
        case .none, .null: credits = nil
        default: throw CodexClientError.malformedResponse
        }
        let quotaBucket = result["rateLimitsByLimitId"]?["codex"] ?? result["rateLimits"]
        return try WeeklyUsageNormalizer.normalize(
            [quotaBucket?["primary"], quotaBucket?["secondary"]].compactMap(parseWindow),
            resetCreditsRemaining: availableCount.flatMap { $0 >= 0 ? $0 : nil },
            resetCredits: credits,
            codexCreditBalance: Self.parseCreditBalance(quotaBucket?["credits"])
        )
    }

    public func refreshIdentity(profileHome: URL) async throws -> AccountIdentity {
        let worker = await usageSessions.worker(for: profileHome)
        let result = try await worker.withStoppedSession {
            try await withSession(profileHome: profileHome, requireDirectExecutable: true,
                                  useProfileAuthenticationOnly: true) { session in
                try await session.request(.account(refreshToken: true), id: 1, timeout: requestTimeout)
            }
        }
        return try parseIdentity(result, profileHome: profileHome)
    }

    public func consumeResetCredit(profileHome: URL, creditID: String, idempotencyKey: String) async throws -> ResetCreditOutcome {
        let worker = await usageSessions.worker(for: profileHome)
        let result = try await worker.withStoppedSession {
            try await withSession(profileHome: profileHome, useProfileAuthenticationOnly: true) { session in
                try await session.request(
                    .consumeCredit(id: creditID, key: idempotencyKey), id: 1,
                    timeout: requestTimeout
                )
            }
        }
        guard let value = result["outcome"]?.stringValue,
              let outcome = ResetCreditOutcome(rawValue: value) else {
            throw CodexClientError.malformedResponse
        }
        return outcome
    }

    public func login(profileHome: URL) async throws -> AccountIdentity {
        try await withSession(profileHome: profileHome) { session in
            let start = try await session.request(
                .login, id: 1,
                timeout: requestTimeout
            )
            guard let authURLString = start["authUrl"]?.stringValue,
                  let authURL = URL(string: authURLString)
            else {
                throw CodexClientError.malformedResponse
            }
            try await openBrowser(authURL)

            let completion = try await session.notification(
                method: "account/login/completed",
                timeout: .seconds(600)
            )
            guard completion["success"]?.boolValue == true else {
                throw CodexClientError.loginFailed(
                    completion["error"]?.stringValue ?? "The sign-in did not complete."
                )
            }
            let identityValue = try await session.request(.account(refreshToken: false), id: 2, timeout: requestTimeout)
            return try parseIdentity(identityValue, profileHome: profileHome)
        }
    }

    public func stopUsageSessions() async throws {
        try await usageSessions.stop()
    }

    public func stopUsageSession(profileHome: URL) async throws {
        try await usageSessions.stop(for: profileHome)
    }

    public func forgetUsageSession(profileHome: URL) async throws {
        try await usageSessions.forget(for: profileHome)
    }

    var usageSessionCount: Int { get async { await usageSessions.count } }

    private func withSession<T: Sendable>(
        profileHome: URL,
        requireDirectExecutable: Bool = false,
        useProfileAuthenticationOnly: Bool = false,
        operation: (JSONRPCSession) async throws -> T
    ) async throws -> T {
        let launch = try await launchCache.resolve(
            using: locator,
            environment: baseEnvironment,
            requireDirectExecutable: requireDirectExecutable,
            profileOnly: useProfileAuthenticationOnly
        )
        let session = try JSONRPCSession(executableURL: launch.executable, profileHome: profileHome,
                                         environment: launch.environment)
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try await session.initialize(timeout: requestTimeout, clientVersion: clientVersion)
                let result = try await operation(session)
                guard await session.stop() else { throw CodexClientError.timeout }
                try Task.checkCancellation()
                return result
            } catch {
                await session.stop()
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            Task { await session.stop() }
        }
    }

    private static let profileOverrides: Set<String> = [
        "CODEX_API_KEY",
        "CODEX_ACCESS_TOKEN",
        "OPENAI_API_KEY",
        "OPENAI_BASE_URL",
        "OPENAI_FEDERATION_RULE_ID",
        "OPENAI_IDENTITY_TOKEN_FILE",
        "CODEX_SQLITE_HOME",
        "CODEX_REFRESH_TOKEN_URL_OVERRIDE",
        "CODEX_REVOKE_TOKEN_URL_OVERRIDE",
    ]

    static func profileEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { !profileOverrides.contains($0.key.uppercased()) }
    }

    private func parseIdentity(_ value: JSONValue, profileHome: URL) throws -> AccountIdentity {
        guard let account = value["account"]?.objectValue else {
            throw CodexClientError.identityUnavailable
        }
        let rpcAccountIDs = [
            Self.nonemptyString(account["accountId"]?.stringValue),
            Self.nonemptyString(account["accountID"]?.stringValue),
            Self.nonemptyString(account["chatgptAccountId"]?.stringValue),
            Self.nonemptyString(account["id"]?.stringValue),
            Self.nonemptyString(value["workspaceRouting"]?["chatgptAccountId"]?.stringValue),
        ].compactMap { $0 }
        let uniqueRPCAccountIDs = Set(rpcAccountIDs)
        guard uniqueRPCAccountIDs.count <= 1 else {
            throw CodexClientError.identityUnavailable
        }
        var accountID = rpcAccountIDs.first
        let email = Self.nonemptyString(account["email"]?.stringValue)
        if let credential = try CredentialIdentity.read(from: profileHome) {
            if let email, let credentialEmail = credential.email,
               !email.equalsIgnoringCase(credentialEmail) {
                throw CodexClientError.identityUnavailable
            }
            if let rpcAccountID = accountID, let credentialAccountID = credential.accountID {
                guard rpcAccountID == credentialAccountID else {
                    throw CodexClientError.identityUnavailable
                }
            } else if accountID == nil {
                accountID = credential.accountID
            }
        }
        guard accountID != nil || email != nil else {
            throw CodexClientError.identityUnavailable
        }
        return AccountIdentity(accountID: accountID, email: email)
    }

    private func validateQuotaAccountID(_ value: JSONValue, profileHome: URL, expectedAccountID: String?) throws {
        let expected = Self.nonemptyString(expectedAccountID)
        let responseAccountID = Self.nonemptyString(value["accountId"]?.stringValue)
        guard expected != nil || responseAccountID != nil else { return }
        let local = try CredentialIdentity.read(from: profileHome)?.accountID
        if let expected, let local, expected != local {
            throw CodexClientError.identityUnavailable
        }
        guard let responseAccountID else { return }
        if let expected, expected != responseAccountID {
            throw CodexClientError.identityUnavailable
        }
        if let local, local != responseAccountID {
            throw CodexClientError.identityUnavailable
        }
    }

    private static func nonemptyString(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmedFast()
        return trimmed.isEmpty ? nil : trimmed
    }

    static func parseCreditBalance(_ credits: JSONValue?) -> String? {
        guard credits?["hasCredits"]?.boolValue == true,
              credits?["unlimited"]?.boolValue == false,
              let balance = credits?["balance"]?.stringValue?.trimmedFast(),
              balance.wholeMatch(of: /-?[0-9]+(?:\.[0-9]+)?/) != nil
        else { return nil }
        return balance
    }

    private func parseWindow(_ value: JSONValue?) -> RateLimitWindow? {
        guard let value,
              let used = value["usedPercent"]?.doubleValue,
              let duration = value["windowDurationMins"]?.intValue
                ?? value["durationMinutes"]?.intValue,
              let reset = value["resetsAt"]?.doubleValue
        else {
            return nil
        }
        return RateLimitWindow(
            usedPercent: used,
            windowDurationMins: duration,
            resetsAt: reset
        )
    }
}

// One serialized quota channel per profile with genuine idle expiration between 5-minute polls.
private actor UsageSessions {
    private struct ExecutableFingerprint: Hashable, Sendable {
        let url: URL
        let modified: Date?
        let size: UInt64?

        init(url: URL) {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            self.url = resolved
            let values = try? FileManager.default.attributesOfItem(atPath: resolved.path)
            modified = values?[.modificationDate] as? Date
            size = (values?[.size] as? NSNumber)?.uint64Value
        }
    }

    private var workers: [URL: UsageSession] = [:]
    private var rejectedCatalogExecutables: Set<ExecutableFingerprint> = []
    private let idleTimeout: Duration

    init(idleTimeout: Duration) { self.idleTimeout = idleTimeout }

    func worker(for home: URL) -> UsageSession {
        let key = home.standardizedFileURL
        if let worker = workers[key] { return worker }
        let worker = UsageSession(
            home: key,
            idleTimeout: idleTimeout,
            shouldUseModelCatalog: { [weak self] executable in
                await self?.shouldUseModelCatalog(for: executable) ?? true
            },
            markModelCatalogRejected: { [weak self] executable in
                await self?.markModelCatalogRejected(for: executable)
            }
        )
        workers[key] = worker
        return worker
    }

    private func shouldUseModelCatalog(for executable: URL) -> Bool {
        rejectedCatalogExecutables.isEmpty || !rejectedCatalogExecutables.contains(ExecutableFingerprint(url: executable))
    }

    private func markModelCatalogRejected(for executable: URL) {
        rejectedCatalogExecutables.insert(ExecutableFingerprint(url: executable))
    }

    var count: Int { workers.count }

    func stop(for home: URL) async throws {
        try await workers[home.standardizedFileURL]?.stop()
    }

    func forget(for home: URL) async throws {
        let key = home.standardizedFileURL
        guard let worker = workers[key] else { return }
        try await worker.retire()
        if workers[key] === worker { workers.removeValue(forKey: key) }
    }

    func stop() async throws {
        let snapshot = Array(workers.values)
        var firstError: (any Error)?
        await withTaskGroup(of: (any Error)?.self) { group in
            for worker in snapshot {
                group.addTask {
                    do { try await worker.stop(); return nil }
                    catch { return error }
                }
            }
            for await error in group { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }
}

private protocol AnyQueuedTask: Sendable {
    func wait() async
}

extension Task: AnyQueuedTask {
    func wait() async { _ = await result }
}

private actor UsageSession {
    private static let modelCatalogFilename = "switcher-quota-model-catalog.json"

    // App-server requires one model in a local catalog. Quota sessions never run inference.
    // Includes legacy required ModelInfo fields (`base_instructions`,
    // `supports_reasoning_summaries`, `supports_parallel_tool_calls`) for Codex CLI 0.107.0–0.147.0;
    // newer Codex CLIs ignore unknown ModelInfo fields.
    private static let modelCatalog = Data("""
        {"models":[{
            "slug":"switcher-quota-only",
            "display_name":"Quota only",
            "base_instructions":"",
            "supported_reasoning_levels":[],
            "shell_type":"disabled",
            "visibility":"hide",
            "supported_in_api":false,
            "priority":0,
            "supports_reasoning_summaries":false,
            "support_verbosity":false,
            "truncation_policy":{"mode":"tokens","limit":1},
            "supports_parallel_tool_calls":false,
            "experimental_supported_tools":[]
        }]}
        """.utf8)

    private let home: URL
    private let idleTimeout: Duration
    private let shouldUseModelCatalog: @Sendable (URL) async -> Bool
    private let markModelCatalogRejected: @Sendable (URL) async -> Void
    private var session: JSONRPCSession?
    private var credential: Data?
    private var executable: URL?
    private var tail: (any AnyQueuedTask)?
    private var idleTask: Task<Void, Never>?
    private var generation = 0
    private var nextID = 1
    private var retired = false

    init(
        home: URL,
        idleTimeout: Duration,
        shouldUseModelCatalog: @escaping @Sendable (URL) async -> Bool,
        markModelCatalogRejected: @escaping @Sendable (URL) async -> Void
    ) {
        self.home = home
        self.idleTimeout = idleTimeout
        self.shouldUseModelCatalog = shouldUseModelCatalog
        self.markModelCatalogRejected = markModelCatalogRejected
    }

    func read(
        resolveLaunch: @escaping @Sendable () async throws -> (executable: URL, environment: [String: String]),
        timeout: Duration,
        clientVersion: String
    ) async throws -> JSONValue {
        let previous = tail
        let task = Task {
            await previous?.wait()
            try Task.checkCancellation()
            return try await self.performRead(resolveLaunch: resolveLaunch, timeout: timeout, clientVersion: clientVersion)
        }
        tail = task
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
    }

    func stop() async throws {
        let previous = tail
        let task = Task {
            await previous?.wait()
            try await self.close()
        }
        tail = task
        try await task.value
    }

    func withStoppedSession<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task {
            await previous?.wait()
            try Task.checkCancellation()
            guard !self.retired else { throw CodexClientError.connectionClosed }
            try await self.close()
            return try await operation()
        }
        tail = task
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func retire() async throws {
        let previous = tail
        let task = Task {
            await previous?.wait()
            try await self.close()
            self.retired = true
        }
        tail = task
        try await task.value
    }

    private func cleanup(after error: any Error) async throws -> Never {
        try await SessionFailure.finish(error, cancelled: Task.isCancelled || error is CancellationError) {
            try await self.close()
        }
    }

    private func close() async throws {
        idleTask?.cancel()
        idleTask = nil
        generation += 1
        if let session {
            guard await session.stop() else { throw CodexClientError.timeout }
        }
        session = nil
        credential = nil
        executable = nil
    }

    private func performRead(
        resolveLaunch: @Sendable () async throws -> (executable: URL, environment: [String: String]),
        timeout: Duration,
        clientVersion: String
    ) async throws -> JSONValue {
        guard !retired else { throw CodexClientError.connectionClosed }
        idleTask?.cancel()
        let currentCredential: Data?
        do {
            currentCredential = try readCredential()
        } catch {
            try await cleanup(after: error)
        }
        // Only tear down or resolve launch configuration when opening/replacing a session.
        if let existing = session {
            let running = await existing.isRunning
            let binaryStillExists = executable.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            if credential != currentCredential || !running || !binaryStillExists {
                try await close()
            }
        }
        if session == nil {
            let launch = try await resolveLaunch()
            let useModelCatalog = await shouldUseModelCatalog(launch.executable)
            do {
                try await openSession(
                    launch: launch,
                    currentCredential: currentCredential,
                    useModelCatalog: useModelCatalog,
                    timeout: timeout,
                    clientVersion: clientVersion
                )
            } catch {
                guard useModelCatalog,
                      !Task.isCancelled,
                      !(error is CancellationError),
                      Self.isModelCatalogRejection(error)
                else {
                    try await cleanup(after: error)
                }
                try await close()
                try Task.checkCancellation()
                let retryCredential = try readCredential()
                do {
                    try await openSession(
                        launch: launch,
                        currentCredential: retryCredential,
                        useModelCatalog: false,
                        timeout: timeout,
                        clientVersion: clientVersion
                    )
                    await markModelCatalogRejected(launch.executable)
                } catch {
                    try await cleanup(after: error)
                }
            }
        }
        guard let session else { throw CodexClientError.connectionClosed }
        let id = nextID
        nextID += 1
        do {
            let value = try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await session.request(.rateLimits, id: id, timeout: timeout)
            } onCancel: { Task { await session.stop() } }
            generation += 1
            let token = generation
            let idleTimeout = idleTimeout
            idleTask = Task { [weak self] in
                do { try await Task.sleep(for: idleTimeout) } catch { return }
                await self?.expire(generation: token)
            }
            return value
        } catch {
            try await cleanup(after: error)
        }
    }

    private func openSession(
        launch: (executable: URL, environment: [String: String]),
        currentCredential: Data?,
        useModelCatalog: Bool,
        timeout: Duration,
        clientVersion: String
    ) async throws {
        let catalog = useModelCatalog ? try writeModelCatalogIfNeeded() : nil
        let opened = try JSONRPCSession(
            executableURL: launch.executable,
            profileHome: home,
            environment: launch.environment,
            modelCatalog: catalog
        )
        session = opened
        executable = launch.executable
        credential = currentCredential
        try await withTaskCancellationHandler {
            try await opened.initialize(timeout: timeout, clientVersion: clientVersion)
        } onCancel: { Task { await opened.stop() } }
    }

    private func writeModelCatalogIfNeeded() throws -> URL {
        let catalog = home.appendingPathComponent(Self.modelCatalogFilename)
        if (try? Data(contentsOf: catalog)) != Self.modelCatalog {
            #if os(Windows)
            let writeError = Self.modelCatalog.withUnsafeBytes { buffer in
                switcher_atomic_write(catalog.path, buffer.baseAddress, buffer.count, 1)
            }
            guard writeError == 0 else {
                throw NSError(domain: "CodexAccountSwitcher.Windows", code: Int(writeError), userInfo: [
                    NSLocalizedDescriptionKey: "Windows could not write quota model catalog (error \(writeError)).",
                ])
            }
            #else
            try Self.modelCatalog.write(to: catalog, options: .atomic)
            #endif
        }
        return catalog
    }

    private static func isModelCatalogRejection(_ error: any Error) -> Bool {
        guard case let CodexClientError.connectionClosedWithDetails(details) = error else {
            return false
        }
        if details.localizedCaseInsensitiveContains(modelCatalogFilename) {
            return true
        }
        guard details.localizedCaseInsensitiveContains("model_catalog_json") else {
            return false
        }
        return details.localizedCaseInsensitiveContains("failed to parse")
            || details.localizedCaseInsensitiveContains("must contain at least one model")
            || details.localizedCaseInsensitiveContains("unknown field")
    }

    private func readCredential() throws -> Data? {
        let url = home.appendingPathComponent("auth.json")
        do {
            return try Data(contentsOf: url)
        } catch let error as NSError where Self.isMissingFileError(error) {
            return nil
        }
    }

    private static func isMissingFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return true
        }
        #if !os(Windows)
        if error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXError.Code.ENOENT.rawValue) {
            return true
        }
        #endif
        return false
    }

    private func expire(generation token: Int) async {
        let previous = tail
        let task = Task {
            await previous?.wait()
            if self.generation == token { try await self.close() }
        }
        tail = task
        _ = await task.result
    }
}

actor SessionStopState {
    private var task: Task<Bool, Never>?
    private var generation = 0

    func stop(isRunning: @escaping @Sendable () -> Bool,
              terminate: @escaping @Sendable () async -> Bool) async -> Bool {
        if !isRunning() { return true }
        let current: Task<Bool, Never>
        let token: Int
        if let task { current = task; token = generation }
        else {
            generation += 1
            token = generation
            current = Task.detached { await terminate() }
            task = current
        }
        let exited = await current.value || !isRunning()
        if !exited, generation == token { task = nil }
        return exited
    }
}

enum SessionFailure {
    static func finish(_ failure: any Error, cancelled: Bool,
                       cleanup: @Sendable () async throws -> Void) async throws -> Never {
        do { try await cleanup() }
        catch { if cancelled { throw CancellationError() }; throw error }
        if cancelled { throw CancellationError() }
        throw failure
    }
}
