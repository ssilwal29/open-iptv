import Foundation
import OSLog
import os

private let logger = Logger(subsystem: "com.openiptv.app", category: "XtreamAPI")

/// A successful login: the account, plus the server URL rewritten with the
/// scheme that actually answered, which is the one to save on the profile.
struct XtreamAuthentication {
    let account: Account
    let serverURL: String
}

final class XtreamAPIService: IPTVRepository {
    private let credentials: XtreamCredentials
    /// Nil when `credentials.serverURL` can't be parsed; every call then
    /// fails with `AppError.invalidURL` and stream URLs are nil.
    private let endpoint: XtreamEndpoint?
    private let decoder = JSONDecoder()
    private let session: URLSession

    /// The scheme (http/https) to use for this server. It starts as the one in
    /// the saved server URL and follows whichever scheme the API last answered
    /// on. API calls try it first, skipping a failed-https round-trip per
    /// endpoint on HTTP-only panels, and stream URLs are built with it. Locked
    /// rather than an actor because stream URL construction is synchronous.
    private let workingScheme: OSAllocatedUnfairLock<String?>

    private static let maxRetries = 3
    private static let initialBackoff: UInt64 = 500_000_000 // 0.5s in ns

    init(credentials: XtreamCredentials, session: URLSession = .shared) {
        self.credentials = credentials
        self.session = session
        let endpoint = XtreamEndpoint(credentials.serverURL)
        self.endpoint = endpoint
        self.workingScheme = OSAllocatedUnfairLock(initialState: endpoint?.scheme)
    }

    /// Server + username fully determine which catalog this service returns.
    /// Matches `Profile.repositoryIdentity` so a view can tell whether the
    /// injected repository already points at the active profile.
    var identity: String { "\(credentials.serverURL)|\(credentials.username)" }

    /// Scheme for stream URLs. HTTPS only when nothing is known yet: a
    /// bare-host profile saved before the scheme was remembered, with no API
    /// response so far this session.
    private var streamScheme: String {
        workingScheme.withLock { $0 } ?? "https"
    }

    // MARK: - Static Authentication

    static func authenticate(
        serverURL: String,
        username: String,
        password: String,
        session: URLSession = .shared
    ) async throws -> XtreamAuthentication {
        guard let endpoint = XtreamEndpoint(serverURL) else { throw AppError.invalidURL }
        let (scheme, data, _) = try await requestWithFallback(
            endpoint: endpoint,
            username: username,
            password: password,
            params: [],
            session: session,
            preferredScheme: endpoint.scheme
        )
        let account: Account
        do {
            account = try JSONDecoder().decode(Account.self, from: data)
        } catch {
            throw AppError.decodingFailed(error)
        }
        // Panels answer bad credentials with HTTP 200 and `"auth": 0`.
        guard account.info.isAuthenticated else { throw AppError.authenticationFailed }
        return XtreamAuthentication(account: account, serverURL: endpoint.serverURL(scheme: scheme))
    }

    // MARK: - IPTVRepository

    func fetchMovieCategories() async throws -> [Category] {
        try await fetch([Category].self, action: "get_vod_categories")
    }

    func fetchMovies() async throws -> [Movie] {
        try await fetch([Movie].self, action: "get_vod_streams")
    }

    func fetchMovieDetail(id: Int) async throws -> MovieDetail {
        try await fetch(MovieDetail.self, action: "get_vod_info", extra: [URLQueryItem(name: "vod_id", value: "\(id)")])
    }

    func fetchSeriesCategories() async throws -> [Category] {
        try await fetch([Category].self, action: "get_series_categories")
    }

    func fetchSeries() async throws -> [Serie] {
        try await fetch([Serie].self, action: "get_series")
    }

    func fetchSerieDetail(id: Int) async throws -> SerieDetail {
        try await fetch(SerieDetail.self, action: "get_series_info", extra: [URLQueryItem(name: "series_id", value: "\(id)")])
    }

    func fetchLiveCategories() async throws -> [Category] {
        try await fetch([Category].self, action: "get_live_categories")
    }

    func fetchLive() async throws -> [Live] {
        try await fetch([Live].self, action: "get_live_streams")
    }

    func fetchAccount() async throws -> Account {
        try await fetch(Account.self, action: nil)
    }

    func fetchShortEPG(streamId: Int, limit: Int) async throws -> [EPGListing] {
        try await fetch(EPGResponse.self, action: "get_short_epg", extra: [
            URLQueryItem(name: "stream_id", value: "\(streamId)"),
            URLQueryItem(name: "limit", value: "\(limit)")
        ]).listings
    }

    func fetchEPGArchive(streamId: Int) async throws -> [EPGListing] {
        try await fetch(EPGResponse.self, action: "get_simple_data_table", extra: [
            URLQueryItem(name: "stream_id", value: "\(streamId)")
        ]).listings
    }

    // MARK: - Stream URL Construction

    func movieStreamURL(streamId: Int, containerExtension: String) -> URL? {
        streamURL(["movie", credentials.username, credentials.password, Self.vodFileName("\(streamId)", containerExtension)])
    }

    func liveStreamURL(streamId: Int) -> URL? {
        streamURL(["live", credentials.username, credentials.password, "\(streamId).m3u8"])
    }

    func episodeStreamURL(episodeId: String, containerExtension: String) -> URL? {
        streamURL(["series", credentials.username, credentials.password, Self.vodFileName(episodeId, containerExtension)])
    }

    /// `{id}.{ext}`; a missing extension falls back to `mp4` rather than
    /// producing `{id}.` (some catalogs leave `container_extension` empty).
    static func vodFileName(_ id: String, _ containerExtension: String) -> String {
        let ext = PlaybackEngine.normalize(containerExtension)
        return "\(id).\(ext.isEmpty ? "mp4" : ext)"
    }

    /// `/timeshift/{user}/{pass}/{minutes}/{yyyy-MM-dd:HH-mm}/{id}.m3u8`.
    /// The HLS variant is used because AVPlayer can't play the raw `.ts` one.
    func catchupStreamURL(streamId: Int, listing: EPGListing) -> URL? {
        guard let start = listing.timeshiftStart, listing.durationMinutes > 0 else { return nil }
        return streamURL([
            "timeshift", credentials.username, credentials.password,
            "\(listing.durationMinutes)", start, "\(streamId).m3u8"
        ])
    }

    /// `{scheme}://{host}[:port]{basePath}/{segments…}` with each segment
    /// escaped, so a "/" or space in a password can't break the path.
    private func streamURL(_ segments: [String]) -> URL? {
        guard let endpoint else { return nil }
        let path = "/" + segments.map(Self.pathEscaped).joined(separator: "/")
        return endpoint.url(scheme: streamScheme, percentEncodedPath: path)
    }

    private static func pathEscaped(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? value
    }

    // MARK: - Private

    /// `action == nil` hits the bare `player_api.php` endpoint, which returns
    /// the account payload.
    private func fetch<T: Decodable>(
        _ type: T.Type,
        action: String?,
        extra: [URLQueryItem] = []
    ) async throws -> T {
        let params = (action.map { [URLQueryItem(name: "action", value: $0)] } ?? []) + extra
        guard let endpoint else { throw AppError.invalidURL }
        // A credential-less request just earns an opaque status from the panel
        // (511 on some), so say what's actually wrong instead.
        guard !credentials.password.isEmpty else { throw AppError.credentialsMissing }
        let (scheme, data, _) = try await Self.requestWithFallback(
            endpoint: endpoint,
            username: credentials.username,
            password: credentials.password,
            params: params,
            session: session,
            preferredScheme: workingScheme.withLock { $0 }
        )
        workingScheme.withLock { $0 = scheme }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw AppError.decodingFailed(error)
        }
    }

    /// Performs a request with exponential backoff. Tries https first by default,
    /// or `preferredScheme` if provided (so cached HTTP-only servers skip the
    /// failed-TLS round-trip), and falls back to the other scheme when the first
    /// says nothing about the second (see `shouldFallback`).
    /// Returns the scheme that succeeded so the caller can update its cache.
    private static func requestWithFallback(
        endpoint: XtreamEndpoint,
        username: String,
        password: String,
        params: [URLQueryItem],
        session: URLSession,
        preferredScheme: String?
    ) async throws -> (scheme: String, data: Data, response: URLResponse) {
        let schemes: [String]
        if let preferred = preferredScheme {
            schemes = [preferred, preferred == "https" ? "http" : "https"]
        } else {
            schemes = ["https", "http"]
        }
        var failures: [Error] = []

        for scheme in schemes {
            guard let url = endpoint.url(
                scheme: scheme,
                percentEncodedPath: "/player_api.php",
                queryItems: [
                    URLQueryItem(name: "username", value: username),
                    URLQueryItem(name: "password", value: password)
                ] + params
            ) else {
                failures.append(AppError.invalidURL)
                continue
            }

            do {
                let (data, response) = try await requestWithRetry(url: url, session: session)
                return (scheme, data, response)
            } catch where shouldFallback(error) {
                logger.notice("\(scheme, privacy: .public) failed (\(String(describing: error), privacy: .public)); falling back")
                failures.append(error)
                continue
            } catch {
                throw error
            }
        }

        // Report the failure that explains the problem. With a known scheme
        // (typed, saved, or learned) its error is the real one; the fallback's
        // error is incidental. An HTTP-only panel behind Cloudflare, for
        // example, always answers 521 on https. With no known scheme, the
        // last attempt (http) is usually the informative one.
        let reported = (preferredScheme != nil ? failures.first : failures.last) ?? AppError.invalidURL
        switch reported {
        case let urlError as URLError where urlError.code == .notConnectedToInternet:
            throw AppError.networkUnavailable
        case AppError.retriesExhausted, AppError.unexpectedContent:
            // Already the user-facing error; wrapping again would repeat
            // "unreachable after several attempts".
            throw reported
        default:
            throw AppError.retriesExhausted(underlying: reported)
        }
    }

    private static func requestWithRetry(
        url: URL,
        session: URLSession
    ) async throws -> (Data, URLResponse) {
        var attempt = 0
        var backoff = initialBackoff
        var lastError: Error = AppError.invalidURL

        while attempt < maxRetries {
            do {
                let (data, response) = try await session.data(from: url)
                try validate(response: response, data: data)
                return (data, response)
            } catch let error as AppError {
                switch error {
                case .invalidResponse(let code) where (500...599).contains(code):
                    lastError = error
                    attempt += 1
                    if attempt >= maxRetries { break }
                    try await Task.sleep(nanoseconds: backoff)
                    backoff *= 2
                default:
                    throw error
                }
            } catch let urlError as URLError where shouldRetry(urlError) {
                lastError = urlError
                attempt += 1
                if attempt >= maxRetries { break }
                try await Task.sleep(nanoseconds: backoff)
                backoff *= 2
            } catch {
                throw error
            }
        }

        throw AppError.retriesExhausted(underlying: lastError)
    }

    private static func shouldRetry(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    /// Whether a failure on one scheme leaves the other worth trying:
    /// - TLS/connection failures (self-signed or HTTP-only panels).
    /// - HTTP 5xx: often a proxy (e.g. Cloudflare 521 "origin down") that only
    ///   fronts one scheme while the panel answers fine on the other.
    /// - A web page instead of JSON: a portal or filter on one scheme.
    /// Bad credentials come back as HTTP 200 JSON, so they never reach here.
    private static func shouldFallback(_ error: Error) -> Bool {
        switch error {
        case let urlError as URLError:
            switch urlError.code {
            case .secureConnectionFailed, .serverCertificateUntrusted,
                 .serverCertificateHasBadDate, .serverCertificateNotYetValid,
                 .cannotConnectToHost, .appTransportSecurityRequiresSecureConnection:
                return true
            default:
                return false
            }
        case AppError.invalidResponse(let code):
            return (500...599).contains(code)
        case AppError.unexpectedContent:
            return true
        case AppError.retriesExhausted(let underlying):
            return shouldFallback(underlying)
        default:
            return false
        }
    }


    static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AppError.invalidResponse(statusCode: 0)
        }
        guard http.statusCode == 200 else {
            throw AppError.invalidResponse(statusCode: http.statusCode)
        }
        // Panels often label JSON as text/html, so judge by the body: JSON
        // never starts with "<", but block pages and captive portals do.
        if data.first(where: { !Self.isJSONWhitespace($0) }) == UInt8(ascii: "<") {
            throw AppError.unexpectedContent
        }
    }

    private static func isJSONWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}
