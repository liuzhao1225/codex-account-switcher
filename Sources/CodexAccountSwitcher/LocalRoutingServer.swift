import Foundation
import Network
import SwitcherCore

struct RoutingTarget: Sendable, Equatable {
    let baseURL: URL
    let key: String
    let model: String?
    var format: UpstreamAPIFormat = .responses
    var models: [String]? = nil
}

enum LocalRoutingError: LocalizedError {
    case unavailable
    case invalidRequest
    case invalidTarget
    case configurationChanged

    var errorDescription: String? {
        switch self {
        case .unavailable: "The local routing service could not start."
        case .invalidRequest: "The local routing request is invalid or too large."
        case .invalidTarget: "The upstream returned no usable model. Check the API configuration."
        case .configurationChanged:
            "The active Codex configuration changed outside Switcher. Routing could not safely restore it."
        }
    }
}

/// All listener, target, and connection state is confined to queue. Each request takes
/// a target snapshot, so changing upstream never changes a request already in flight.
final class LocalRoutingServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "codex-switcher.routing")
    private var authenticationFailure: @Sendable (RoutingTarget) -> Void = { _ in }
    func setAuthenticationFailureHandler(_ handler: @escaping @Sendable (RoutingTarget) -> Void) {
        queue.async { self.authenticationFailure = handler }
    }
    private var listener: NWListener?
    private var target: RoutingTarget?
    private var startContinuation: CheckedContinuation<UInt16, any Error>?
    private var history: [String: Data] = [:]
    private var historyOrder: [String] = []
    private var token = ""
    private var exchanges: [UUID: RoutingExchange] = [:]

    func start(token: String, target: RoutingTarget, port: UInt16 = 0) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard listener == nil else {
                    continuation.resume(throwing: LocalRoutingError.unavailable)
                    return
                }
                do {
                    let parameters = NWParameters.tcp
                    parameters.allowLocalEndpointReuse = true
                    guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
                        throw LocalRoutingError.unavailable
                    }
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
                    let listener = try NWListener(using: parameters)
                    self.listener = listener
                    self.target = target
                    self.token = token
                    self.startContinuation = continuation
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard let self, let listener, self.listener === listener else { return }
                        switch state {
                        case .ready:
                            if let port = listener.port?.rawValue {
                                self.startContinuation?.resume(returning: port)
                            } else {
                                self.startContinuation?.resume(throwing: LocalRoutingError.unavailable)
                            }
                            self.startContinuation = nil
                        case .failed:
                            self.startContinuation?.resume(throwing: LocalRoutingError.unavailable)
                            self.startContinuation = nil
                            listener.cancel()
                            self.listener = nil
                        case .cancelled:
                            self.startContinuation?.resume(throwing: CancellationError())
                            self.startContinuation = nil
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self, let target = self.target, exchanges.count < 8 else {
                            connection.cancel()
                            return
                        }
                        let id = UUID()
                        let exchange = RoutingExchange(
                            connection: connection, queue: queue, target: target, token: self.token,
                            readHistory: { [weak self] id in self?.history[id] },
                            saveHistory: { [weak self] id, data in
                                guard let self, data.count <= 8 * 1_048_576 else { return }
                                history[id] = data
                                historyOrder.append(id)
                                while historyOrder.count > 64
                                    || history.values.reduce(0, { $0 + $1.count }) > 8 * 1_048_576
                                {
                                    history.removeValue(forKey: historyOrder.removeFirst())
                                }
                            },
                            onAuthenticationFailure: { [weak self] in
                                guard let self, self.target == target else { return }
                                self.authenticationFailure(target)
                            }, onClose: { [weak self] in self?.exchanges.removeValue(forKey: id) })
                        exchanges[id] = exchange
                        exchange.start()
                    }
                    listener.start(queue: queue)
                } catch { continuation.resume(throwing: LocalRoutingError.unavailable) }
            }
        }
    }

    func updateTarget(_ target: RoutingTarget) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                guard listener != nil else {
                    continuation.resume(throwing: LocalRoutingError.unavailable)
                    return
                }
                self.target = target
                continuation.resume()
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                startContinuation?.resume(throwing: CancellationError())
                startContinuation = nil
                listener?.cancel()
                listener = nil
                target = nil
                token = ""
                history = [:]
                historyOrder = []
                let active = Array(exchanges.values)
                for exchange in active { exchange.close() }
                continuation.resume()
            }
        }
    }
}

struct RoutingHTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    static let maximumBodyBytes = 32 * 1_048_576

    static func parse(_ data: Data) throws -> RoutingHTTPRequest? {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            guard data.count <= 32_768 else { throw LocalRoutingError.invalidRequest }
            return nil
        }
        guard separator.lowerBound <= 32_768,
            let text = String(data: data[..<separator.lowerBound], encoding: .utf8)
        else { throw LocalRoutingError.invalidRequest }
        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count == 3, first[2] == "HTTP/1.1", ["GET", "POST"].contains(first[0]) else {
            throw LocalRoutingError.invalidRequest
        }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw LocalRoutingError.invalidRequest }
            let name = String(line[..<colon]).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, headers[name] == nil,
                name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
                !value.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 })
            else { throw LocalRoutingError.invalidRequest }
            headers[name] = value
        }
        guard headers["transfer-encoding"] == nil else { throw LocalRoutingError.invalidRequest }
        let length: Int
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }), let count = Int(raw),
                count <= maximumBodyBytes
            else { throw LocalRoutingError.invalidRequest }
            length = count
        } else {
            guard first[0] == "GET" else { throw LocalRoutingError.invalidRequest }
            length = 0
        }
        let body = data[separator.upperBound...]
        guard body.count <= length else { throw LocalRoutingError.invalidRequest }
        guard body.count == length else { return nil }
        return RoutingHTTPRequest(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body))
    }
}

/// URLSession delegates and NWConnection callbacks share one serial queue. Upstream
/// reads pause while downstream writes complete, preserving SSE streaming with bounded buffering.
private final class RoutingExchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let target: RoutingTarget
    private let token: String
    private let onAuthenticationFailure: @Sendable () -> Void
    private let onClose: @Sendable () -> Void
    private var input = Data()
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var timer: DispatchSourceTimer?
    private var closed = false
    private var ending = false
    private var sentHeaders = false
    private var pendingWrites = 0
    private var bufferedBytes = 0
    private var upstreamFinished = false
    private let readHistory: @Sendable (String) -> Data?
    private let saveHistory: @Sendable (String, Data) -> Void
    private var chatConverter: ChatResponseConverter?
    private var chatMessages: [[String: Any]] = []
    private var chatStreaming = false
    private var upstreamSSE = false
    private var convertingResponse = false
    private var responseBuffer = Data()

    init(
        connection: NWConnection, queue: DispatchQueue, target: RoutingTarget, token: String,
        readHistory: @escaping @Sendable (String) -> Data?,
        saveHistory: @escaping @Sendable (String, Data) -> Void,
        onAuthenticationFailure: @escaping @Sendable () -> Void, onClose: @escaping @Sendable () -> Void
    ) {
        self.connection = connection
        self.queue = queue
        self.target = target
        self.token = token
        self.onClose = onClose
        self.onAuthenticationFailure = onAuthenticationFailure
        self.readHistory = readHistory
        self.saveHistory = saveHistory
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
            if case .cancelled = state { self?.close() }
        }
        connection.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in self?.close() }
        self.timer = timer
        timer.schedule(deadline: .now() + 15)
        timer.resume()
        receive()
    }

    func close() {
        guard !closed else { return }
        closed = true
        timer?.cancel()
        timer = nil
        task?.cancel()
        task = nil
        session?.invalidateAndCancel()
        session = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        onClose()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            guard let self, !closed else { return }
            if let data { input.append(data) }
            do {
                guard input.count <= RoutingHTTPRequest.maximumBodyBytes + 32_772 else {
                    throw LocalRoutingError.invalidRequest
                }
                if let request = try RoutingHTTPRequest.parse(input) {
                    input = Data()
                    handle(request)
                } else if complete || error != nil {
                    close()
                } else {
                    receive()
                }
            } catch { respond(status: 400, body: "Invalid routing request.") }
        }
    }

    private func handle(_ request: RoutingHTTPRequest) {
        guard request.headers["authorization"] == "Bearer \(token)" else {
            respond(status: 401, body: "Local routing authentication required.")
            return
        }
        guard let host = request.headers["host"], host.hasPrefix("127.0.0.1:") else {
            respond(status: 400, body: "Invalid host.")
            return
        }
        let isModelList = request.method == "GET" && request.path == "/v1/models"
        let isResponse = request.method == "POST"
            && ["/v1/responses", "/v1/responses/compact"].contains(request.path)
        guard isModelList || isResponse else {
            respond(status: 404, body: "Unsupported routing endpoint.")
            return
        }
        do {
            var body: [String: Any] = [:]
            if isResponse {
                guard let decoded = try JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
                    throw LocalRoutingError.invalidRequest
                }
                body = decoded
                if let requestedModel = body["model"] as? String,
                   !requestedModel.isEmpty, requestedModel.count <= 512,
                   !requestedModel.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
                   requestedModel != "switcher-routed-model",
                   target.models?.contains(requestedModel) ?? true {
                    body["model"] = requestedModel
                } else if let model = target.model {
                    body["model"] = model
                } else {
                    throw LocalRoutingError.invalidTarget
                }
            }
            var suffix = String(request.path.dropFirst(3))
            if isResponse, target.format == .chatCompletions {
                guard suffix == "/responses" else {
                    respond(
                        status: 400,
                        body:
                            "Chat Completions routing does not support Responses compaction. Use a Responses upstream.")
                    return
                }
                var previous: [[String: Any]] = []
                if let id = body["previous_response_id"] as? String {
                    guard let data = readHistory(id),
                        let messages = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
                    else {
                        respond(
                            status: 400, body: "Previous response history is unavailable. Resend the full conversation."
                        )
                        return
                    }
                    previous = messages
                }
                let custom = Set(
                    (body["tools"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "custom" }.compactMap {
                        $0["name"] as? String
                    })
                chatStreaming = body["stream"] as? Bool ?? false
                guard let routedModel = body["model"] as? String else { throw LocalRoutingError.invalidTarget }
                chatConverter = try ChatResponseConverter(
                    model: routedModel, customTools: custom,
                    toolIdentities: ChatCompletionsBridge.toolIdentities(body))
                body = try ChatCompletionsBridge.request(body, model: routedModel,
                                                         previousMessages: previous)
                chatMessages = body["messages"] as? [[String: Any]] ?? []
                suffix = "/chat/completions"
            }
            let base = target.baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: base + suffix) else { throw LocalRoutingError.invalidTarget }
            var upstream = URLRequest(url: url, timeoutInterval: 120)
            upstream.httpMethod = request.method
            if isResponse {
                upstream.httpBody = try JSONSerialization.data(withJSONObject: body)
                upstream.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            upstream.setValue("Bearer \(target.key)", forHTTPHeaderField: "Authorization")
            upstream.setValue("application/json", forHTTPHeaderField: "Accept")
            upstream.setValue("codex-account-switcher/\(SwitcherVersion.current)", forHTTPHeaderField: "User-Agent")
            for header in [
                "accept", "openai-beta", "x-client-request-id", "x-codex-turn-state", "x-codex-turn-metadata",
            ] {
                if let value = request.headers[header] { upstream.setValue(value, forHTTPHeaderField: header) }
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCredentialStorage = nil
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 1800
            let delegates = OperationQueue()
            delegates.maxConcurrentOperationCount = 1
            delegates.underlyingQueue = queue
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegates)
            self.session = session
            let task = session.dataTask(with: upstream)
            self.task = task
            timer?.schedule(deadline: .now() + 120)
            task.resume()
        } catch let error as ChatBridgeError { respond(status: 422, body: error.message) } catch {
            respond(status: 400, body: "Invalid JSON routing request.")
        }
    }

    private func respond(status: Int, body: String) {
        guard !closed, !ending else { return }
        ending = true
        task?.cancel()
        let data: Data
        if status == 200 {
            data = Data(body.utf8)
        } else {
            // Controlled messages only; never include upstream diagnostics or credentials.
            do {
                data = try JSONSerialization.data(withJSONObject: [
                    "error": ["message": body, "type": "local_routing_error"]
                ])
            } catch {
                close()
                return
            }
        }
        let header =
            "HTTP/1.1 \(status) Result\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        connection.send(
            content: Data(header.utf8) + data, completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse, !(300..<400).contains(response.statusCode), !closed else {
            completionHandler(.cancel)
            respond(status: 502, body: "Upstream routing request failed.")
            return
        }
        if response.statusCode == 401 || response.statusCode == 403 { onAuthenticationFailure() }
        let contentType = response.value(forHTTPHeaderField: "Content-Type") ?? "application/json"
        guard !contentType.contains("\r"), !contentType.contains("\n") else {
            completionHandler(.cancel)
            close()
            return
        }
        convertingResponse = chatConverter != nil && (200..<300).contains(response.statusCode)
        upstreamSSE = contentType.lowercased().contains("text/event-stream")
        if !convertingResponse || chatStreaming {
            sendHeaders(
                status: response.statusCode, contentType: convertingResponse ? "text/event-stream" : contentType)
        }
        completionHandler(.allow)
    }

    private func sendHeaders(status: Int, contentType: String) {
        sentHeaders = true
        let header =
            "HTTP/1.1 \(status) Result\r\nContent-Type: \(contentType)\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        connection.send(
            content: Data(header.utf8),
            completion: .contentProcessed { [weak self] error in if error != nil { self?.close() } })
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !closed, !ending else { return }
        timer?.schedule(deadline: .now() + 120)
        if convertingResponse, let converter = chatConverter {
            do {
                if upstreamSSE {
                    let converted = try converter.consume(data)
                    if chatStreaming { sendChunk(converted) }
                } else {
                    guard data.count <= 16 * 1_048_576 - responseBuffer.count else {
                        throw ChatCompletionsBridge.unsupported()
                    }
                    responseBuffer += data
                }
            } catch { close() }
        } else {
            sendChunk(data)
        }
    }

    private func sendChunk(_ data: Data) {
        guard !data.isEmpty, !closed else { return }
        guard data.count <= 32 * 1_048_576 - bufferedBytes else {
            close()
            return
        }
        bufferedBytes += data.count
        pendingWrites += 1
        let sendingTask = task
        sendingTask?.suspend()
        let frame = Data("\(String(data.count, radix: 16))\r\n".utf8) + data + Data("\r\n".utf8)
        connection.send(
            content: frame,
            completion: .contentProcessed { [weak self] error in
                guard let self, !closed else { return }
                bufferedBytes -= data.count
                pendingWrites -= 1
                if error != nil {
                    close()
                    return
                }
                sendingTask?.resume()
                finishIfReady()
            })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard !closed, !ending else { return }
        if error != nil {
            if sentHeaders { close() } else { respond(status: 502, body: "Upstream routing request failed.") }
            return
        }
        if convertingResponse, let converter = chatConverter {
            do {
                let final: Data
                if upstreamSSE {
                    final = try converter.finish()
                } else {
                    final = try converter.convertJSONEvents(responseBuffer)
                }
                if chatStreaming {
                    sendChunk(final)
                } else {
                    sendHeaders(status: 200, contentType: "application/json")
                    sendChunk(try converter.finalJSON())
                }
                saveHistory(
                    converter.responseID,
                    try JSONSerialization.data(withJSONObject: chatMessages + [converter.assistantMessage]))
            } catch {
                if sentHeaders {
                    close()
                } else {
                    respond(status: 502, body: "Invalid upstream Chat Completions response.")
                }
                return
            }
        }
        upstreamFinished = true
        finishIfReady()
    }

    private func finishIfReady() {
        guard upstreamFinished, pendingWrites == 0, !closed, !ending else { return }
        ending = true
        connection.send(
            content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in self?.close() })
    }
}
