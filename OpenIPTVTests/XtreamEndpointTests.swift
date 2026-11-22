import Foundation
import Testing
@testable import OpenIPTV

@Suite("Xtream server URL parsing")
struct XtreamEndpointTests {
    @Test func bareHost() throws {
        let e = try #require(XtreamEndpoint("example.com"))
        #expect(e.scheme == nil)
        #expect(e.host == "example.com")
        #expect(e.port == nil)
        #expect(e.basePath == "")
    }

    @Test func schemePortAndTrailingSlash() throws {
        let e = try #require(XtreamEndpoint("  HTTP://Example.com:8080/  "))
        #expect(e.scheme == "http")
        #expect(e.port == 8080)
        #expect(e.basePath == "")
        #expect(e.serverURL(scheme: "http") == "http://example.com:8080")
    }

    @Test func keepsPathPrefix() throws {
        let e = try #require(XtreamEndpoint("https://example.com/panel/"))
        #expect(e.basePath == "/panel")
        #expect(e.url(scheme: "https", percentEncodedPath: "/player_api.php")?.absoluteString
                == "https://example.com/panel/player_api.php")
    }

    @Test func dropsPastedPlaylistLink() throws {
        let e = try #require(XtreamEndpoint("http://example.com:25461/get.php?username=u&password=p&type=m3u"))
        #expect(e.port == 25461)
        #expect(e.basePath == "")
        #expect(e.serverURL(scheme: "http") == "http://example.com:25461")
    }

    @Test(arguments: ["", "   ", "ftp://example.com", "http://", "http://example.com:notaport"])
    func rejectsUnusable(_ input: String) {
        #expect(XtreamEndpoint(input) == nil)
    }

    @Test func queryEscapesPlus() throws {
        let e = try #require(XtreamEndpoint("example.com"))
        let url = try #require(e.url(scheme: "http", percentEncodedPath: "/player_api.php",
                                     queryItems: [URLQueryItem(name: "password", value: "a+b c&d")]))
        #expect(url.query(percentEncoded: true) == "password=a%2Bb%20c%26d")
    }

    @Test func streamURLKeepsPortAndEscapesCredentials() throws {
        let service = XtreamAPIService(credentials: XtreamCredentials(
            serverURL: "http://example.com:8080", username: "me@x", password: "p/w d"))
        let url = try #require(service.movieStreamURL(streamId: 12, containerExtension: "mp4"))
        #expect(url.absoluteString == "http://example.com:8080/movie/me@x/p%2Fw%20d/12.mp4")
    }

    @Test func unparseableServerYieldsNoStreamURL() {
        let service = XtreamAPIService(credentials: XtreamCredentials(serverURL: "", username: "u", password: "p"))
        #expect(service.liveStreamURL(streamId: 1) == nil)
    }
}
