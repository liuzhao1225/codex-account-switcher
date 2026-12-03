import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

public protocol ModelListFetching: Sendable {
    func fetchModels(domain: String, key: String) async throws -> [String]
}

public enum ModelListError: Error, Equatable, Sendable, LocalizedError {
    case invalidInput
    case authentication
    case endpointUnavailable
    case empty
    case invalidResponse
    case responseTooLarge
    case redirected
    case timedOut
    case requestFailed
    case httpStatus(Int)

    public var messageKey: String {
        switch self {
        case .invalidInput: "models_invalid_input"
        case .authentication: "models_authentication"
        case .endpointUnavailable: "models_endpoint_unavailable"
        case .empty: "models_empty"
        case .invalidResponse: "models_invalid_response"
        case .responseTooLarge: "models_response_too_large"
        case .redirected: "models_redirected"
        case .timedOut: "models_timed_out"
        case .requestFailed: "models_request_failed"
        case .httpStatus: "models_http_status"
        }
    }

    public func message(language: AppLanguage) -> String {
        let text = L10n.string(messageKey, language: language)
        if case .httpStatus(let code) = self { return text.replacingOccurrences(of: "%@", with: String(code)) }
        return text
    }

    public var errorDescription: String? { message(language: .english) }
}

public struct ModelListClient: ModelListFetching {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let transport: Transport
    private static let maximumResponseBytes = 1_048_576

    public init() {
        transport = { request in try await BoundedSubscriptionRequest.perform(request) }
    }

    public init(transport: @escaping Transport) { self.transport = transport }

    public func fetchModels(domain: String, key: String) async throws -> [String] {
        let input: ManualAPIConfiguration
        do { input = try ManualAPIConfiguration(name: "Models", domain: domain, key: key) } catch {
            throw ModelListError.invalidInput
        }
        for url in try Self.candidateURLs(baseURL: input.baseURL) {
            try Task.checkCancellation()
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.httpMethod = "GET"
            request.setValue("Bearer \(input.key)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("codex-account-switcher/\(SwitcherVersion.current)", forHTTPHeaderField: "User-Agent")
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport(request)
                try Task.checkCancellation()
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as LiveSubscriptionError {
                switch error {
                case .redirected: throw ModelListError.redirected
                case .responseTooLarge: throw ModelListError.responseTooLarge
                default: throw ModelListError.requestFailed
                }
            } catch let error as URLError {
                if Task.isCancelled || error.code == .cancelled { throw CancellationError() }
                throw error.code == .timedOut ? ModelListError.timedOut : ModelListError.requestFailed
            } catch {
                if Task.isCancelled { throw CancellationError() }
                // Server/transport diagnostics can contain credentials. Return controlled errors only.
                throw ModelListError.requestFailed
            }
            guard response.url == url else { throw ModelListError.redirected }
            switch response.statusCode {
            case 200..<300: break
            case 404, 405: continue
            case 401, 403: throw ModelListError.authentication
            case 300..<400: throw ModelListError.redirected
            default: throw ModelListError.httpStatus(response.statusCode)
            }
            guard data.count <= Self.maximumResponseBytes else { throw ModelListError.responseTooLarge }
            return try Self.decodeModels(data)
        }
        throw ModelListError.endpointUnavailable
    }

    /// Matches cc-switch's OpenAI-compatible base-URL candidate order. Only 404/405 try the next URL.
    static func candidateURLs(baseURL: String) throws -> [URL] {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let segment = base.split(separator: "/").last.map(String.init) ?? ""
        let version =
            segment.hasPrefix("v") && segment.count > 1 && segment.dropFirst().utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
        var candidates = version ? [base + "/models"] : [base + "/v1/models"]
        if version && segment != "v1" { candidates.append(base + "/v1/models") }
        let suffixes = [
            "/api/claudecode", "/api/anthropic", "/apps/anthropic", "/api/coding",
            "/claudecode", "/anthropic", "/step_plan", "/coding", "/claude",
        ]
        if let suffix = suffixes.first(where: { base.hasSuffix($0) }) {
            let root = String(base.dropLast(suffix.count))
            candidates += [root + "/v1/models", root + "/models"]
            if suffix == "/apps/anthropic" { candidates.append(root + "/compatible-mode/v1/models") }
        }
        var urls: [URL] = []
        for candidate in candidates {
            guard let url = URL(string: candidate), let host = url.host, !host.isEmpty else {
                throw ModelListError.invalidInput
            }
            if !urls.contains(url) { urls.append(url) }
        }
        return urls
    }

    private static func decodeModels(_ data: Data) throws -> [String] {
        let object: [String: Any]
        do {
            guard let decoded = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ModelListError.invalidResponse
            }
            object = decoded
        } catch { throw ModelListError.invalidResponse }
        let identifiers: [String]
        if let entries = object["data"] as? [[String: Any]] {
            identifiers = entries.compactMap { $0["id"] as? String }
        } else if let entries = object["models"] as? [Any] {
            identifiers = entries.compactMap { entry in
                guard let entry = entry as? [String: Any] else { return nil }
                for field in ["slug", "id"] {
                    if let value = entry[field] as? String, ManualAPIConfiguration.validModelID(value) { return value }
                }
                if let name = entry["name"] as? String, name.hasPrefix("models/") { return String(name.dropFirst(7)) }
                return nil
            }
        } else {
            throw ModelListError.invalidResponse
        }
        var seen = Set<String>()
        let models = identifiers.filter { ManualAPIConfiguration.validModelID($0) && seen.insert($0).inserted }
        guard !models.isEmpty else { throw ModelListError.empty }
        return models
    }
}
