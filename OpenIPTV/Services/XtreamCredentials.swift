import Foundation

struct XtreamCredentials: Sendable, Equatable {
    let serverURL: String
    let username: String
    let password: String
}

/// A parsed Xtream server address. Every API, stream, and timeshift URL is
/// built from these parts, so a port (`host:8080`, common on HTTP-only panels)
/// or a path prefix survives intact.
struct XtreamEndpoint: Sendable, Equatable {
    /// `http`/`https` if the user typed one, nil for a bare host.
    let scheme: String?
    let host: String
    let port: Int?
    /// Percent-encoded path prefix, without a trailing slash ("" for none).
    let basePath: String

    /// Accepts what people paste: optional scheme, optional port, surrounding
    /// whitespace, trailing slashes, and even a full `get.php` / `player_api.php`
    /// link (the file and its query are dropped). Returns nil when no host
    /// can be read or the scheme isn't http/https.
    init?(_ serverURL: String) {
        var text = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let typedScheme: String?
        if let separator = text.range(of: "://") {
            let scheme = text[..<separator.lowerBound].lowercased()
            guard scheme == "http" || scheme == "https" else { return nil }
            typedScheme = scheme
            text = scheme + text[separator.lowerBound...]
        } else {
            typedScheme = nil
            text = "http://" + text // only to let URLComponents parse it
        }

        guard let components = URLComponents(string: text),
              let host = components.host, !host.isEmpty
        else { return nil }

        var segments = components.percentEncodedPath.split(separator: "/").map(String.init)
        if let last = segments.last, last.lowercased().hasSuffix(".php") {
            segments.removeLast()
        }

        self.scheme = typedScheme
        self.host = host.lowercased() // hostnames are case-insensitive
        self.port = components.port
        self.basePath = segments.isEmpty ? "" : "/" + segments.joined(separator: "/")
    }

    /// The canonical server URL with an explicit scheme, e.g.
    /// `http://example.com:8080`. Saved on the profile after setup so the
    /// scheme that worked is remembered.
    func serverURL(scheme: String) -> String {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.percentEncodedPath = basePath
        return components.string ?? "\(scheme)://\(host)"
    }

    /// Builds `{scheme}://{host}[:port]{basePath}{path}?{query}`.
    /// `percentEncodedPath` must start with "/" and be escaped already.
    func url(scheme: String, percentEncodedPath: String, queryItems: [URLQueryItem]? = nil) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.percentEncodedPath = basePath + percentEncodedPath
        components.queryItems = queryItems
        // URLComponents leaves "+" literal, which PHP panels decode as a
        // space, so a password containing "+" would fail.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }
}
