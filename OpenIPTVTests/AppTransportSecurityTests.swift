import Foundation
import Testing

/// Many Xtream panels are HTTP-only, so the app needs ATS's general cleartext
/// exception. tvOS ignores `NSAllowsArbitraryLoads` if any narrower exception
/// key is also present, which silently blocks every `http://` request
/// (URLError -1022). Tests run hosted in the app, so `Bundle.main` is the app.
@Suite("App Transport Security config")
struct AppTransportSecurityTests {
    private var ats: [String: Any] {
        Bundle.main.object(forInfoDictionaryKey: "NSAppTransportSecurity") as? [String: Any] ?? [:]
    }

    @Test func allowsCleartextLoads() {
        #expect(ats["NSAllowsArbitraryLoads"] as? Bool == true)
    }

    @Test func hasNoKeyThatDisablesArbitraryLoads() {
        let overriding = ["NSAllowsArbitraryLoadsForMedia",
                          "NSAllowsArbitraryLoadsInWebContent",
                          "NSAllowsLocalNetworking"]
        #expect(overriding.filter { ats[$0] != nil } == [])
    }
}
