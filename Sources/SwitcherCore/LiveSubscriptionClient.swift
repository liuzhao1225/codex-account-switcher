import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum LiveSubscriptionError: Error, Equatable, Sendable, LocalizedError {
    case invalidCredential
    case unauthenticated
    case forbidden
    case rateLimited
    case serverUnavailable
    case redirected
    case responseTooLarge
    case invalidResponse
    case timedOut
    case requestFailed

    public var errorDescription: String? {
        switch self {
        case .invalidCredential: "The saved login does not match this account or lacks the required credentials."
        case .unauthenticated: "The subscription service requires a renewed login."
        case .forbidden: "The subscription service did not allow this account query."
        case .rateLimited: "The subscription service is temporarily rate limited."
        case .serverUnavailable: "The subscription service is temporarily unavailable."
        case .redirected: "The subscription service returned an unexpected redirect."
        case .responseTooLarge: "The subscription service response exceeded the size limit."
        case .invalidResponse: "The subscription service returned incomplete or invalid subscription information."
        case .timedOut: "The subscription query timed out."
        case .requestFailed: "The subscription query could not be completed."
        }
    }
}

public struct LiveSubscriptionClient: SubscriptionClient {
    /// Injection keeps checks offline. Production uses a bounded, redirect-blocking session.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    public let clientVersion: String
    private let transport: Transport
    private let now: @Sendable () -> Date
    private static let endpoint = URL(string: "https://chatgpt.com/backend-api/subscriptions")!
    fileprivate static let maximumResponseBytes = 1_048_576

    public init(clientVersion: String = SwitcherVersion.current) {
        self.clientVersion = clientVersion
        self.transport = { request in try await SharedSubscriptionSession.shared.perform(request) }
        self.now = { Date() }
    }

    public init(
        clientVersion: String = SwitcherVersion.current,
        transport: @escaping Transport,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.clientVersion = clientVersion
        self.transport = transport
        self.now = now
    }

    public func readSubscription(credential: Data, expectedAccountID: String?,
                                 expectedEmail: String?) async throws -> LiveSubscription {
        try Task.checkCancellation()
        guard credential.count <= Self.maximumResponseBytes else {
            throw LiveSubscriptionError.invalidCredential
        }
        let parsed: ParsedCredential
        do {
            parsed = try ParsedCredential.decode(credential)
        } catch {
            throw LiveSubscriptionError.invalidCredential
        }
        return try await readSubscription(
            parsed: parsed,
            expectedAccountID: expectedAccountID,
            expectedEmail: expectedEmail
        )
    }

    func readSubscription(
        parsed: ParsedCredential,
        expectedAccountID: String?,
        expectedEmail: String?
    ) async throws -> LiveSubscription {
        try Task.checkCancellation()
        let login = try parsed.validatedSubscriptionLogin(
            expectedAccountID: expectedAccountID,
            expectedEmail: expectedEmail
        )
        let url = Self.subscriptionURL(accountID: login.accountID)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.allHTTPHeaderFields = [
            "Authorization": "Bearer \(login.accessToken)",
            "Accept": "application/json",
            "ChatGPT-Account-ID": login.accountID,
            "OpenAI-Beta": "codex-1",
            "Originator": "codex-account-switcher",
            "User-Agent": "codex-account-switcher/\(clientVersion)",
        ]
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport(request)
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LiveSubscriptionError {
            throw error
        } catch let error as URLError {
            if error.code == .cancelled || Task.isCancelled { throw CancellationError() }
            if error.code == .timedOut { throw LiveSubscriptionError.timedOut }
            throw LiveSubscriptionError.requestFailed
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // Never expose transport diagnostics: they may include the URL or headers.
            throw LiveSubscriptionError.requestFailed
        }
        guard response.url == url else { throw LiveSubscriptionError.redirected }
        switch response.statusCode {
        case 200: break
        case 300..<400: throw LiveSubscriptionError.redirected
        case 401: throw LiveSubscriptionError.unauthenticated
        case 403: throw LiveSubscriptionError.forbidden
        case 429: throw LiveSubscriptionError.rateLimited
        case 500...599: throw LiveSubscriptionError.serverUnavailable
        default: throw LiveSubscriptionError.requestFailed
        }
        guard data.count <= Self.maximumResponseBytes else { throw LiveSubscriptionError.responseTooLarge }
        do {
            let payload = try Self.parseResponse(data)
            let plan = payload.planType.trimmedFast()
            guard !plan.isEmpty else { throw LiveSubscriptionError.invalidResponse }
            var activeUntil: Date?
            if let text = payload.activeUntil {
                activeUntil = ISO8601Timestamp.parse(text)
                guard activeUntil != nil else { throw LiveSubscriptionError.invalidResponse }
            }
            guard !payload.isActive || plan.equalsIgnoringCase("free") || activeUntil != nil else {
                throw LiveSubscriptionError.invalidResponse
            }
            return LiveSubscription(activeUntil: activeUntil, planType: plan, isActive: payload.isActive,
                                    willRenew: payload.willRenew, isDelinquent: payload.isDelinquent,
                                    fetchedAt: now())
        } catch {
            // Decoder diagnostics can quote server content. Return only a controlled category.
            throw LiveSubscriptionError.invalidResponse
        }
    }

    private static func subscriptionURL(accountID: String) -> URL {
        endpoint.appending(queryItems: [URLQueryItem(name: "account_id", value: accountID)])
    }

    private static func parseResponse(_ data: Data) throws -> ResponsePayload {
        try FastJSONParser.parseObject(from: data) { parser in
            var activeUntil: String?
            var planType: String?
            var isActive: Bool?
            var willRenew: Bool?
            var isDelinquent: Bool?
            var seenActiveUntil = false
            var seenPlanType = false
            var seenIsActive = false
            var seenWillRenew = false
            var seenIsDelinquent = false
            try parser.members { key, parser in
                switch key {
                case "active_until" where !seenActiveUntil:
                    seenActiveUntil = true
                    activeUntil = try parser.optionalString()
                case "plan_type" where !seenPlanType:
                    seenPlanType = true
                    planType = try parser.string()
                case "is_active" where !seenIsActive:
                    seenIsActive = true
                    isActive = try parser.bool()
                case "will_renew" where !seenWillRenew:
                    seenWillRenew = true
                    willRenew = try parser.optionalBool()
                case "is_delinquent" where !seenIsDelinquent:
                    seenIsDelinquent = true
                    isDelinquent = try parser.optionalBool()
                default:
                    try parser.skipValue(depth: 1)
                }
            }
            guard let planType, let isActive else { throw LiveSubscriptionError.invalidResponse }
            return ResponsePayload(
                activeUntil: activeUntil,
                planType: planType,
                isActive: isActive,
                willRenew: willRenew,
                isDelinquent: isDelinquent
            )
        }
    }

    private struct ResponsePayload {
        let activeUntil: String?
        let planType: String
        let isActive: Bool
        let willRenew: Bool?
        let isDelinquent: Bool?
    }
}

private final class SharedSubscriptionSession: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = SharedSubscriptionSession()
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        return URLSession(configuration: configuration, delegate: shared, delegateQueue: nil)
    }()

    private struct TaskState {
        let continuation: CheckedContinuation<(Data, HTTPURLResponse), any Error>
        var response: HTTPURLResponse?
        var data = Data()
    }

    private let limit = LiveSubscriptionClient.maximumResponseBytes
    private let lock = NSLock()
    private var tasks: [Int: TaskState] = [:]

    func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let task = Self.session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Check under the same lock as removal so early cancellation cannot lose a waiter.
                let registered = lock.withLock {
                    guard !Task.isCancelled else { return false }
                    tasks[task.taskIdentifier] = TaskState(continuation: continuation)
                    return true
                }
                if registered {
                    task.resume()
                } else {
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            self.fail(task, with: CancellationError())
        }
    }

    private func fail(_ task: URLSessionTask, with error: any Error) {
        guard let state = lock.withLock({ tasks.removeValue(forKey: task.taskIdentifier) }) else { return }
        task.cancel()
        state.continuation.resume(throwing: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        fail(task, with: LiveSubscriptionError.redirected)
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse else {
            fail(dataTask, with: LiveSubscriptionError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(limit) else {
            fail(dataTask, with: LiveSubscriptionError.responseTooLarge)
            completionHandler(.cancel)
            return
        }
        let accepted = lock.withLock {
            tasks[dataTask.taskIdentifier]?.response = response
            return tasks[dataTask.taskIdentifier] != nil
        }
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive bytes: Data) {
        let oversized = lock.withLock {
            let id = dataTask.taskIdentifier
            guard let count = tasks[id]?.data.count else { return false }
            guard bytes.count <= limit - count else { return true }
            tasks[id]?.data.append(bytes)
            return false
        }
        if oversized { fail(dataTask, with: LiveSubscriptionError.responseTooLarge) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let state = lock.withLock({ tasks.removeValue(forKey: task.taskIdentifier) }) else { return }
        if let error {
            state.continuation.resume(throwing: error)
        } else if let response = state.response {
            state.continuation.resume(returning: (state.data, response))
        } else {
            state.continuation.resume(throwing: LiveSubscriptionError.invalidResponse)
        }
    }
}
