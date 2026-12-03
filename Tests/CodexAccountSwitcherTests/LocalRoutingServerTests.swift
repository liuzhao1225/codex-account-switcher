import Foundation
import Network
import SwitcherCore
import Testing

@testable import CodexAccountSwitcher

struct LocalRoutingServerTests {
    @Test(arguments: [401, 403, 500])
    func onlyUpstreamAuthenticationFailuresRequestRecovery(status: Int) async throws {
        let upstream = StubRoutingUpstream(body: "{}", status: status)
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let failures = RecoveryFailureCounter()
        server.setAuthenticationFailureHandler { _ in failures.record() }
        let port = try await server.start(
            token: "local-token",
            target: RoutingTarget(
                baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "key", model: "model"))
        do {
            let (_, response) = try await request(port: port, token: "local-token")
            #expect((response as? HTTPURLResponse)?.statusCode == status)
            #expect(failures.count == (status == 500 ? 0 : 1))
            _ = try await request(port: port, token: "incorrect-local-token")
            #expect(failures.count == (status == 500 ? 0 : 1))
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func forwardsResponsesAndInjectsOnlyTheUpstreamKey() async throws {
        let upstream = StubRoutingUpstream(body: #"{"id":"upstream-response","output":[]}"#)
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let target = RoutingTarget(
            baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "real-upstream-key",
            model: "actual-model")
        let port = try await server.start(token: "local-token", target: target)
        do {
            let (bytes, response) = try await request(port: port, token: "local-token")
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: bytes, as: UTF8.self).contains("upstream-response"))
            let received = try #require(await upstream.requests().first)
            #expect(received.path == "/v1/responses")
            #expect(received.headers["authorization"] == "Bearer real-upstream-key")
            #expect(
                (try JSONSerialization.jsonObject(with: received.body) as? [String: Any])?["model"] as? String
                    == "actual-model")
            let (_, unauthorized) = try await request(port: port, token: "wrong")
            #expect((unauthorized as? HTTPURLResponse)?.statusCode == 401)
            #expect(await upstream.requests().count == 1)
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func forwardsTheModelRequestedByCodex() async throws {
        let upstream = StubRoutingUpstream(body: #"{"id":"upstream-response","output":[]}"#)
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let port = try await server.start(token: "local-token", target: RoutingTarget(
            baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "key", model: "fallback-model"))
        do {
            _ = try await request(port: port, token: "local-token", model: "codex-selected-model")
            let received = try #require(await upstream.requests().first)
            let body = try #require(JSONSerialization.jsonObject(with: received.body) as? [String: Any])
            #expect(body["model"] as? String == "codex-selected-model")
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test(arguments: ["previous-domain-model", "current-model", "switcher-routed-model"])
    func staleConversationModelsAutomaticallyUseTheCurrentDomainDefault(requested: String) async throws {
        let upstream = StubRoutingUpstream(body: #"{"id":"response","output":[]}"#)
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let port = try await server.start(token: "local", target: RoutingTarget(
            baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "key", model: "automatic-default",
            models: ["automatic-default", "current-model"]))
        do {
            _ = try await request(port: port, token: "local", model: requested)
            let received = try #require(await upstream.requests().first)
            let body = try #require(JSONSerialization.jsonObject(with: received.body) as? [String: Any])
            #expect(body["model"] as? String == (requested == "current-model" ? "current-model" : "automatic-default"))
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func modelListIsForwardedFromTheSelectedUpstream() async throws {
        let catalog = #"{"object":"list","data":[{"id":"model-one"},{"id":"model-two"}]}"#
        let upstream = StubRoutingUpstream(body: catalog)
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let port = try await server.start(token: "local-token", target: RoutingTarget(
            baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "upstream-key", model: nil))
        do {
            let (bytes, response) = try await modelListRequest(port: port, token: "local-token")
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: bytes, as: UTF8.self) == catalog)
            let received = try #require(await upstream.requests().first)
            #expect(received.method == "GET" && received.path == "/v1/models")
            #expect(received.headers["authorization"] == "Bearer upstream-key")
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func nativeResponsesSSEIsForwardedByteForByte() async throws {
        let payload =
            "event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"你好\"}\n\n"
        let upstream = StubRoutingUpstream(body: payload, contentType: "text/event-stream")
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let port = try await server.start(
            token: "local-token",
            target: RoutingTarget(
                baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "key", model: "model"))
        do {
            let (bytes, _) = try await request(port: port, token: "local-token", stream: true)
            #expect(bytes == Data(payload.utf8))
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func convertsChatJSONAndPreservesPreviousResponseHistory() async throws {
        let upstream = StubRoutingUpstream(
            body:
                #"{"choices":[{"message":{"role":"assistant","content":"Hello"},"finish_reason":"stop"}],"usage":{"prompt_tokens":2,"completion_tokens":3}}"#
        )
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let target = RoutingTarget(
            baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "real-key", model: "chat-model",
            format: .chatCompletions)
        let port = try await server.start(token: "local-token", target: target)
        do {
            let (bytes, response) = try await request(port: port, token: "local-token")
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let id = try #require(object["id"] as? String)
            #expect(object["status"] as? String == "completed")
            _ = try await request(port: port, token: "local-token", previousID: id)
            let requests = await upstream.requests()
            #expect(requests.map(\.path) == ["/v1/chat/completions", "/v1/chat/completions"])
            let body = try #require(JSONSerialization.jsonObject(with: requests[1].body) as? [String: Any])
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.count == 3)
            #expect(messages[1]["role"] as? String == "assistant")
            #expect(messages[1]["content"] as? String == "Hello")
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func streamsChatAsResponsesSSE() async throws {
        let stream =
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"}}]}\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
        let upstream = StubRoutingUpstream(body: stream, contentType: "text/event-stream")
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let port = try await server.start(
            token: "local-token",
            target: RoutingTarget(
                baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "key", model: "chat-model",
                format: .chatCompletions))
        do {
            let (bytes, response) = try await request(port: port, token: "local-token", stream: true)
            #expect((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") == "text/event-stream")
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(text.contains("response.output_text.delta"))
            #expect(text.contains("response.completed"))
            #expect(text.contains("Hello"))
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func switchingUpstreamLeavesAnInflightRequestOnItsOriginalTarget() async throws {
        let first = StubRoutingUpstream(body: #"{"provider":"one"}"#, paused: true, status: 401)
        let second = StubRoutingUpstream(body: #"{"provider":"two"}"#)
        let firstPort = try await first.start()
        let secondPort = try await second.start()
        let server = LocalRoutingServer()
        let failures = RecoveryFailureCounter()
        server.setAuthenticationFailureHandler { _ in failures.record() }
        let port = try await server.start(
            token: "local-token",
            target: RoutingTarget(baseURL: URL(string: "http://127.0.0.1:\(firstPort)/v1")!, key: "one", model: "one"))
        do {
            let pending = Task { try await request(port: port, token: "local-token") }
            await first.waitForRequest()
            try await server.updateTarget(
                RoutingTarget(baseURL: URL(string: "http://127.0.0.1:\(secondPort)/v1")!, key: "two", model: "two"))
            await first.release()
            let (oldBytes, _) = try await pending.value
            let (newBytes, _) = try await request(port: port, token: "local-token")
            #expect(String(decoding: oldBytes, as: UTF8.self).contains("one"))
            #expect(String(decoding: newBytes, as: UTF8.self).contains("two"))
            #expect(failures.count == 0)
        } catch {
            await server.stop()
            await first.stop()
            await second.stop()
            throw error
        }
        await server.stop()
        await first.stop()
        await second.stop()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHER_TEST_INSTALLED_CLI"] != nil))
    func installedCodexCompletesThroughTheChatRoute() async throws {
        let executable = try #require(ProcessInfo.processInfo.environment["SWITCHER_TEST_INSTALLED_CLI"])
        let upstream = StubRoutingUpstream(
            body:
                "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Hello\"}}]}\n\ndata: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
            contentType: "text/event-stream")
        let upstreamPort = try await upstream.start()
        let server = LocalRoutingServer()
        let port = try await server.start(
            token: "local-token",
            target: RoutingTarget(
                baseURL: URL(string: "http://127.0.0.1:\(upstreamPort)/v1")!, key: "fixture-upstream-key",
                model: "fixture-chat-model", format: .chatCompletions))
        let root = FileManager.default.temporaryDirectory.appending(path: "routing-cli-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let config = """
                model = "switcher-routed-model"
                model_provider = "routing_fixture"
                web_search = "disabled"
                cli_auth_credentials_store = "file"
                [features]
                plugins = false
                remote_plugin = false
                apps = false
                shell_snapshot = false
                [model_providers.routing_fixture]
                name = "Routing Fixture"
                base_url = "http://127.0.0.1:\(port)/v1"
                wire_api = "responses"
                requires_openai_auth = true
                supports_websockets = false
                """
            try Data(config.utf8).write(to: root.appending(path: "config.toml"))
            try Data(#"{"auth_mode":"apikey","OPENAI_API_KEY":"local-token"}"#.utf8).write(
                to: root.appending(path: "auth.json"))
            let output = root.appending(path: "cli-output.log")
            #expect(FileManager.default.createFile(atPath: output.path, contents: nil))
            let handle = try FileHandle(forWritingTo: output)
            defer { try? handle.close() }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.currentDirectoryURL = root
            process.arguments = [
                "exec", "--skip-git-repo-check", "--ephemeral", "--json", "--sandbox", "read-only",
                "Reply Hello without using tools.",
            ]
            var environment = ProcessInfo.processInfo.environment.filter {
                !$0.key.hasPrefix("CODEX_") && !$0.key.hasPrefix("OPENAI_")
            }
            environment["CODEX_HOME"] = root.path
            process.environment = environment
            process.standardOutput = handle
            process.standardError = handle
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.setEventHandler { if process.isRunning { process.terminate() } }
            timer.schedule(deadline: .now() + 25)
            timer.resume()
            defer { timer.cancel() }
            let status = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Int32, any Error>) in
                process.terminationHandler = { process in continuation.resume(returning: process.terminationStatus) }
                do { try process.run() } catch { continuation.resume(throwing: error) }
            }
            let log = try String(contentsOf: output, encoding: .utf8)
            #expect(status == 0, Comment(rawValue: log))
            #expect(log.contains("Hello"), Comment(rawValue: log))
            #expect(await upstream.requests().isEmpty == false)
        } catch {
            await server.stop()
            await upstream.stop()
            throw error
        }
        await server.stop()
        await upstream.stop()
    }

    @Test func parserRejectsAmbiguousFramingAndWaitsForTheCompleteBody() throws {
        #expect(
            try RoutingHTTPRequest.parse(Data("POST /v1/responses HTTP/1.1\r\nContent-Length: 2\r\n\r\n{".utf8)) == nil)
        for headers in ["Content-Length: 2\r\nContent-Length: 2", "Transfer-Encoding: chunked", "Content-Length: -1"] {
            #expect(throws: LocalRoutingError.self) {
                try RoutingHTTPRequest.parse(Data("POST /v1/responses HTTP/1.1\r\n\(headers)\r\n\r\n{}".utf8))
            }
        }
    }
}

private func request(port: UInt16, token: String, stream: Bool = false, previousID: String? = nil,
                     model: String = "switcher-routed-model") async throws -> (
    Data, URLResponse
) {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/responses")!, timeoutInterval: 10)
    request.httpMethod = "POST"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var body: [String: Any] = ["model": model, "input": "Hello", "stream": stream]
    body["previous_response_id"] = previousID
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    return try await URLSession.shared.data(for: request)
}

private func modelListRequest(port: UInt16, token: String) async throws -> (Data, URLResponse) {
    var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/models")!, timeoutInterval: 10)
    request.httpMethod = "GET"
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    return try await URLSession.shared.data(for: request)
}

/// Loopback HTTP fixture; all mutable state and callbacks run on queue.
private final class StubRoutingUpstream: @unchecked Sendable {
    private let queue = DispatchQueue(label: "routing-test-upstream")
    private var listener: NWListener?
    private let body: String
    private let contentType: String
    private let status: Int
    private var paused: Bool
    private var records: [RoutingHTTPRequest] = []
    private var replies: [@Sendable () -> Void] = []
    private var requestWaiter: CheckedContinuation<Void, Never>?
    private var startWaiter: CheckedContinuation<UInt16, any Error>?

    init(body: String, contentType: String = "application/json", paused: Bool = false, status: Int = 200) {
        self.body = body
        self.status = status
        self.contentType = contentType
        self.paused = paused
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
                    let listener = try NWListener(using: parameters)
                    self.listener = listener
                    startWaiter = continuation
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        if case .ready = state, let port = self.listener?.port?.rawValue {
                            startWaiter?.resume(returning: port)
                            startWaiter = nil
                        }
                        if case .failed = state {
                            startWaiter?.resume(throwing: LocalRoutingError.unavailable)
                            startWaiter = nil
                        }
                    }
                    listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { return }
                        connection.start(queue: queue)
                        receive(connection, data: Data())
                    }
                    listener.start(queue: queue)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
    private func receive(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] bytes, _, done, error in
            guard let self else { return }
            var data = data
            if let bytes { data += bytes }
            do {
                if let request = try RoutingHTTPRequest.parse(data) {
                    records.append(request)
                    requestWaiter?.resume()
                    requestWaiter = nil
                    let reply: @Sendable () -> Void = { [self] in
                        let bytes = Data(body.utf8)
                        let header =
                            "HTTP/1.1 \(status) Result\r\nContent-Type: \(contentType)\r\nContent-Length: \(bytes.count)\r\nConnection: close\r\n\r\n"
                        connection.send(
                            content: Data(header.utf8) + bytes,
                            completion: .contentProcessed { _ in connection.cancel() })
                    }
                    if paused { replies.append(reply) } else { reply() }
                } else if done || error != nil {
                    connection.cancel()
                } else {
                    receive(connection, data: data)
                }
            } catch { connection.cancel() }
        }
    }
    func requests() async -> [RoutingHTTPRequest] {
        await withCheckedContinuation { c in queue.async { c.resume(returning: self.records) } }
    }
    func waitForRequest() async {
        await withCheckedContinuation { c in
            queue.async { if self.records.isEmpty { self.requestWaiter = c } else { c.resume() } }
        }
    }
    func release() async {
        await withCheckedContinuation { c in
            queue.async {
                self.paused = false
                let replies = self.replies
                self.replies = []
                for reply in replies { reply() }
                c.resume()
            }
        }
    }
    func stop() async {
        await withCheckedContinuation { c in
            queue.async {
                self.listener?.cancel()
                self.listener = nil
                c.resume()
            }
        }
    }
}

private final class RecoveryFailureCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func record() {
        lock.lock()
        defer { lock.unlock() }
        value += 1
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
