import Foundation
import Testing

@testable import SwitcherCore

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

struct ModelListClientTests {
    @Test func requestsModelsWithBearerKeyAndPreservesUniqueIDsInUpstreamOrder() async throws {
        let probe = ModelRequestProbe()
        let client = ModelListClient { request in
            await probe.record(request)
            return try response(
                request, body: #"{"data":[{"id":"z-model"},{"id":"a-model"},{"id":"z-model"},{"id":""}],"models":42}"#)
        }
        #expect(try await client.fetchModels(domain: "example.test", key: " fixture-key ") == ["z-model", "a-model"])
        let request = try #require(await probe.requests.first)
        #expect(request.url?.absoluteString == "https://example.test/v1/models")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "User-Agent")?.contains("codex-account-switcher") == true)
        #expect(request.timeoutInterval == 15)
    }

    @Test func supportsCodexCatalogAndIgnoresMalformedEntries() async throws {
        let client = ModelListClient { request in
            try response(
                request,
                body:
                    #"{"models":[{"slug":"codex-model","id":"ignored"},{"id":"other-model"},{"name":"models/gemini-model"},{"slug":"","id":"fallback"},null,{"slug":7},{"slug":"\nunsafe"}]}"#
            )
        }
        #expect(
            try await client.fetchModels(domain: "https://example.test/api/v1", key: "key") == [
                "codex-model", "other-model", "gemini-model", "fallback",
            ])
    }

    @Test func candidatesMatchCCSwitchForVersionAndCompatibilityPaths() throws {
        let cases: [(String, [String])] = [
            ("https://example.test/v1/", ["https://example.test/v1/models"]),
            (
                "https://example.test/api/coding/paas/v4",
                ["https://example.test/api/coding/paas/v4/models", "https://example.test/api/coding/paas/v4/v1/models"]
            ),
            (
                "https://example.test/anthropic",
                [
                    "https://example.test/anthropic/v1/models", "https://example.test/v1/models",
                    "https://example.test/models",
                ]
            ),
            (
                "https://example.test/apps/anthropic",
                [
                    "https://example.test/apps/anthropic/v1/models", "https://example.test/v1/models",
                    "https://example.test/models", "https://example.test/compatible-mode/v1/models",
                ]
            ),
            ("https://example.test/custom", ["https://example.test/custom/v1/models"]),
        ]
        for (base, expected) in cases {
            #expect(try ModelListClient.candidateURLs(baseURL: base).map(\.absoluteString) == expected)
        }
    }

    @Test(arguments: [404, 405])
    func triesFallbackOnlyForMissingEndpoints(status: Int) async throws {
        let probe = ModelRequestProbe()
        let client = ModelListClient { request in
            await probe.record(request)
            if request.url?.path == "/api/v4/models" { return try response(request, status: status, body: "not found") }
            return try response(request, body: #"{"data":[{"id":"model"}]}"#)
        }
        #expect(try await client.fetchModels(domain: "https://example.test/api/v4", key: "key") == ["model"])
        #expect(await probe.requests.map { $0.url?.path } == ["/api/v4/models", "/api/v4/v1/models"])
    }

    @Test(arguments: [401, 403, 429, 500])
    func stopsOnAuthenticationAndServiceErrorsWithoutLeakingBody(status: Int) async throws {
        let probe = ModelRequestProbe()
        let client = ModelListClient { request in
            await probe.record(request)
            return try response(request, status: status, body: "echoed fixture-secret")
        }
        do {
            _ = try await client.fetchModels(domain: "https://example.test/anthropic", key: "fixture-secret")
            Issue.record("The request must fail.")
        } catch let error as ModelListError {
            #expect(error == (status == 401 || status == 403 ? .authentication : .httpStatus(status)))
            #expect(!error.localizedDescription.contains("fixture-secret"))
        }
        #expect(await probe.requests.count == 1)
    }

    @Test func reportsUnavailableWhenAllCandidatesFail() async {
        let client = ModelListClient { request in try response(request, status: 404, body: "secret error body") }
        await #expect(throws: ModelListError.endpointUnavailable) {
            try await client.fetchModels(domain: "https://example.test/v1", key: "key")
        }
    }

    @Test(arguments: [#"{"data":[]}"#, #"{"models":[]}"#, #"{"data":[{"id":""}]}"#])
    func reportsEmptyModels(body: String) async {
        let client = ModelListClient { request in try response(request, body: body) }
        await #expect(throws: ModelListError.empty) { try await client.fetchModels(domain: "example.test", key: "key") }
    }

    @Test(arguments: ["not json", #"{"error":"fixture-secret"}"#, "[]"])
    func rejectsMalformedResponsesWithoutLeakingContent(body: String) async {
        let client = ModelListClient { request in try response(request, body: body) }
        await #expect(throws: ModelListError.invalidResponse) {
            try await client.fetchModels(domain: "example.test", key: "key")
        }
    }

    @Test func rejectsOversizedResponsesAndRedirects() async {
        let large = ModelListClient { request in try response(request, body: String(repeating: "a", count: 1_048_577)) }
        await #expect(throws: ModelListError.responseTooLarge) {
            try await large.fetchModels(domain: "example.test", key: "key")
        }
        let redirect = ModelListClient { request in try response(request, status: 302, body: "") }
        await #expect(throws: ModelListError.redirected) {
            try await redirect.fetchModels(domain: "example.test", key: "key")
        }
        let changedURL = ModelListClient { request in
            let url = try #require(URL(string: "https://another.example.test/models"))
            return (
                Data(), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            )
        }
        await #expect(throws: ModelListError.redirected) {
            try await changedURL.fetchModels(domain: "example.test", key: "key")
        }
    }

    @Test func sanitizesTransportErrorsAndMapsTimeoutAndCancellation() async {
        let timeout = ModelListClient { _ in throw URLError(.timedOut) }
        await #expect(throws: ModelListError.timedOut) {
            try await timeout.fetchModels(domain: "example.test", key: "key")
        }
        let cancelled = ModelListClient { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) {
            try await cancelled.fetchModels(domain: "example.test", key: "key")
        }
        let failure = ModelListClient { _ in throw NSError(domain: "fixture-secret", code: 1) }
        await #expect(throws: ModelListError.requestFailed) {
            try await failure.fetchModels(domain: "example.test", key: "key")
        }
    }

    @Test func invalidInputsNeverSendARequest() async {
        let probe = ModelRequestProbe()
        let client = ModelListClient { request in
            await probe.record(request)
            return try response(request, body: "{}")
        }
        for (domain, key) in [("https://user:pass@example.test", "key"), ("example.test", "key\ninjected"), ("", "")] {
            await #expect(throws: ModelListError.invalidInput) {
                try await client.fetchModels(domain: domain, key: key)
            }
        }
        #expect(await probe.requests.isEmpty)
    }
}

private actor ModelRequestProbe {
    private(set) var requests: [URLRequest] = []
    func record(_ request: URLRequest) { requests.append(request) }
}

private func response(_ request: URLRequest, status: Int = 200, body: String) throws -> (Data, HTTPURLResponse) {
    let url = try #require(request.url)
    let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
    return (Data(body.utf8), response)
}
