import Foundation
import Testing
@testable import OpenIPTV

/// Serves canned responses keyed by host, so parallel tests (each with its
/// own host) don't interfere, and records the scheme of every request.
private final class HostStubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URL) -> (status: Int, body: String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var schemes: [String: [String]] = [:]

    static func register(host: String, handler: @escaping Handler) {
        lock.withLock { handlers[host] = handler; schemes[host] = [] }
    }

    static func requestedSchemes(host: String) -> [String] {
        lock.withLock { schemes[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        let handler = Self.lock.withLock { () -> Handler? in
            Self.schemes[host, default: []].append(url.scheme ?? "")
            return Self.handlers[host]
        }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)); return
        }
        let (status, body) = handler(url)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "text/html"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("Xtream HTTPS → HTTP fallback")
struct XtreamFallbackTests {
    private static let accountJSON = #"{"user_info":{"username":"u","auth":1,"status":"Active"},"server_info":{}}"#
    private static let blockPage = "\n  <!doctype html><html><body>Blocked</body></html>"

    private static var stubSession: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HostStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    /// A bare host (no scheme typed) exercises the default https-first order.
    private func service(host: String) -> XtreamAPIService {
        service(serverURL: host)
    }

    private func service(serverURL: String) -> XtreamAPIService {
        XtreamAPIService(
            credentials: XtreamCredentials(serverURL: serverURL, username: "u", password: "p"),
            session: Self.stubSession
        )
    }

    @Test func proxyServerErrorOnHTTPSFallsBackToHTTP() async throws {
        let host = "origin-down.test"
        HostStubURLProtocol.register(host: host) { url in
            url.scheme == "https" ? (521, "error code: 521") : (200, Self.accountJSON)
        }
        let account = try await service(host: host).fetchAccount()
        #expect(account.info.isAuthenticated)
        // https is retried before giving up on it, then http answers once.
        #expect(HostStubURLProtocol.requestedSchemes(host: host).last == "http")
        #expect(HostStubURLProtocol.requestedSchemes(host: host).filter { $0 == "http" }.count == 1)
    }

    @Test func webPageOnBothSchemesReportsUnexpectedContent() async {
        let host = "blocked.test"
        HostStubURLProtocol.register(host: host) { url in
            url.scheme == "https" ? (521, "error code: 521") : (200, Self.blockPage)
        }
        do {
            _ = try await service(host: host).fetchAccount()
            Issue.record("Expected a failure")
        } catch AppError.unexpectedContent {
            // Expected: surfaced directly, not wrapped in retriesExhausted.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func serverErrorOnBothSchemesIsNotDoubleWrapped() async {
        let host = "all-down.test"
        HostStubURLProtocol.register(host: host) { _ in (503, "") }
        do {
            _ = try await service(host: host).fetchAccount()
            Issue.record("Expected a failure")
        } catch AppError.retriesExhausted(let underlying) {
            if case AppError.invalidResponse(503) = underlying {} else {
                Issue.record("Underlying should be HTTP 503, got \(underlying)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(HostStubURLProtocol.requestedSchemes(host: host).contains("http"))
    }

    @Test func clientErrorDoesNotFallBack() async {
        let host = "not-found.test"
        HostStubURLProtocol.register(host: host) { _ in (404, "") }
        await #expect(throws: AppError.self) { _ = try await service(host: host).fetchAccount() }
        #expect(HostStubURLProtocol.requestedSchemes(host: host) == ["https"])
    }

    /// The saved scheme's failure is the one to show, not the incidental
    /// https 521 from the fallback (the bug seen against a real panel).
    @Test func knownSchemeFailureIsReported() async {
        let host = "known-http-down.test"
        HostStubURLProtocol.register(host: host) { url in
            url.scheme == "https" ? (521, "error code: 521") : (511, "")
        }
        await expectUnderlyingStatus(511, from: service(serverURL: "http://\(host)"))
        #expect(HostStubURLProtocol.requestedSchemes(host: host).contains("https"))
    }

    @Test func bareHostReportsLastAttempt() async {
        let host = "bare-both-down.test"
        HostStubURLProtocol.register(host: host) { url in
            url.scheme == "https" ? (521, "error code: 521") : (511, "")
        }
        await expectUnderlyingStatus(511, from: service(host: host))
    }

    private func expectUnderlyingStatus(_ status: Int, from service: XtreamAPIService) async {
        do {
            _ = try await service.fetchAccount()
            Issue.record("Expected a failure")
        } catch AppError.retriesExhausted(let underlying) {
            if case AppError.invalidResponse(let code) = underlying {
                #expect(code == status)
            } else {
                Issue.record("Underlying should be HTTP \(status), got \(underlying)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    /// A profile whose password was lost must say so, not send a
    /// credential-less request (which the panel answers with a bare 511).
    @Test func emptyPasswordFailsWithoutRequest() async {
        let host = "no-password.test"
        HostStubURLProtocol.register(host: host) { _ in (511, "") }
        let service = XtreamAPIService(
            credentials: XtreamCredentials(serverURL: "http://\(host)", username: "u", password: ""),
            session: Self.stubSession
        )
        do {
            _ = try await service.fetchLiveCategories()
            Issue.record("Expected a failure")
        } catch AppError.credentialsMissing {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(HostStubURLProtocol.requestedSchemes(host: host).isEmpty)
    }

    @Test func typedSchemeIsTriedFirst() async throws {
        let host = "typed-http.test"
        HostStubURLProtocol.register(host: host) { _ in (200, Self.accountJSON) }
        _ = try await service(serverURL: "http://\(host)").fetchAccount()
        #expect(HostStubURLProtocol.requestedSchemes(host: host) == ["http"])
    }

    @Test func streamURLsFollowTheSchemeThatAnswered() async throws {
        let host = "learned.test"
        HostStubURLProtocol.register(host: host) { url in
            url.scheme == "https" ? (521, "error code: 521") : (200, Self.accountJSON)
        }
        let service = service(host: host)
        // Nothing known yet for a bare host: https.
        #expect(service.movieStreamURL(streamId: 7, containerExtension: "mkv")?.scheme == "https")
        _ = try await service.fetchAccount()
        #expect(service.movieStreamURL(streamId: 7, containerExtension: "mkv")?.absoluteString
                == "http://learned.test/movie/u/p/7.mkv")
        #expect(service.liveStreamURL(streamId: 3)?.absoluteString == "http://learned.test/live/u/p/3.m3u8")
        #expect(service.episodeStreamURL(episodeId: "9", containerExtension: "mp4")?.absoluteString
                == "http://learned.test/series/u/p/9.mp4")
    }

    @Test func authenticateReturnsURLWithWorkingScheme() async throws {
        let host = "auth-http.test"
        HostStubURLProtocol.register(host: host) { url in
            url.scheme == "https" ? (521, "error code: 521") : (200, Self.accountJSON)
        }
        let auth = try await XtreamAPIService.authenticate(
            serverURL: "  \(host)/ ", username: "u", password: "p", session: Self.stubSession
        )
        #expect(auth.serverURL == "http://\(host)")
        #expect(auth.account.info.isAuthenticated)
    }

    @Test func authenticateKeepsPort() async throws {
        let host = "auth-port.test"
        HostStubURLProtocol.register(host: host) { url in
            url.port == 8080 ? (200, Self.accountJSON) : (404, "")
        }
        let auth = try await XtreamAPIService.authenticate(
            serverURL: "http://\(host):8080", username: "u", password: "p", session: Self.stubSession
        )
        #expect(auth.serverURL == "http://\(host):8080")
    }

    @Test func rejectedLoginIsAuthenticationFailed() async {
        let host = "auth-bad.test"
        HostStubURLProtocol.register(host: host) { _ in (200, #"{"user_info":{"auth":0},"server_info":{}}"#) }
        await #expect(throws: AppError.self) {
            _ = try await XtreamAPIService.authenticate(
                serverURL: "http://\(host)", username: "u", password: "p", session: Self.stubSession
            )
        }
    }

    @Test func jsonLabelledAsHTMLIsAccepted() throws {
        let response = HTTPURLResponse(url: URL(string: "http://x.test")!, statusCode: 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "text/html"])!
        try XtreamAPIService.validate(response: response, data: Data(" \n{\"a\":1}".utf8))
        #expect(throws: AppError.self) {
            try XtreamAPIService.validate(response: response, data: Data(Self.blockPage.utf8))
        }
    }
}
