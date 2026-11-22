import Foundation

enum AppError: LocalizedError {
    case invalidURL
    case invalidResponse(statusCode: Int)
    case decodingFailed(Error)
    case credentialsMissing
    case authenticationFailed
    case networkUnavailable
    case retriesExhausted(underlying: Error)
    /// HTTP 200 carrying a web page instead of Xtream JSON.
    case unexpectedContent

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "The server URL is invalid. Please check your settings.")
        case .invalidResponse(let code):
            return String(localized: "The server returned an unexpected response (HTTP \(code)).")
        case .decodingFailed(let error):
            return String(localized: "Couldn't read the server's data — \(Self.decodeReason(error)). The response may be in an unexpected format.")
        case .credentialsMissing:
            return String(localized: "This profile has no saved password. Re-enter it with Edit Credentials.")
        case .authenticationFailed:
            return String(localized: "The server rejected that username or password.")
        case .networkUnavailable:
            return String(localized: "No internet connection. Reconnect and try again.")
        case .retriesExhausted(let underlying):
            return String(localized: "Server unreachable after several attempts: \(underlying.localizedDescription)")
        case .unexpectedContent:
            return String(localized: "The server sent a web page instead of IPTV data. A network filter (such as your router's security feature), a captive portal, or a wrong server URL may be in the way.")
        }
    }

    /// Concise, human-readable reason from a `DecodingError` so a malformed
    /// response names the offending field/type instead of a generic message.
    private static func decodeReason(_ error: Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        switch error {
        case .typeMismatch(let type, let ctx):
            return "unexpected type for '\(ctx.codingPath.last?.stringValue ?? "?")' (expected \(type))"
        case .keyNotFound(let key, _):
            return "missing field '\(key.stringValue)'"
        case .valueNotFound(_, let ctx):
            return "null value for '\(ctx.codingPath.last?.stringValue ?? "?")'"
        case .dataCorrupted(let ctx):
            return ctx.debugDescription
        @unknown default:
            return "decoding error"
        }
    }
}
