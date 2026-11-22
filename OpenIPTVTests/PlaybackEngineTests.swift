import Foundation
import SwiftData
import Testing
import TVVLCKit
@testable import OpenIPTV

/// Which player a title opens in, and the helpers both players share.
@MainActor
@Suite("Playback engine")
struct PlaybackEngineTests {
    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    init() throws {
        container = try ModelContainer(
            for: Schema(versionedSchema: SchemaV1.self),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }

    // MARK: Routing

    @Test func avPlayerContainersStayNative() {
        for ext in ["mp4", "MP4", "m4v", "mov", "m3u8", " .M3U8 "] {
            #expect(PlaybackEngine.forContainer(ext) == .native, "\(ext)")
        }
    }

    @Test func otherContainersPlayInVLC() {
        for ext in ["mkv", "MKV", "ts", "avi", "webm", "flv", "wmv", "mpg"] {
            #expect(PlaybackEngine.forContainer(ext) == .vlc, "\(ext)")
        }
    }

    /// An unknown container may be anything; VLC opens whatever the file is.
    @Test func unknownContainerPlaysInVLC() {
        #expect(PlaybackEngine.forContainer("") == .vlc)
        #expect(PlaybackEngine.forContainer(nil) == .vlc)
    }

    @Test func movieRequestsCarryTheirEngine() {
        let mkv = makeMovie(streamId: 1, ext: "mkv")
        let mp4 = makeMovie(streamId: 2, ext: "mp4")
        let url = URL(string: "http://example.com/stream")!
        #expect(MoviePlayback.make(url: url, movie: mkv, profileId: "p", fromBeginning: false).engine == .vlc)

        let playback = MoviePlayback.make(url: url, movie: mp4, profileId: "p", fromBeginning: true)
        #expect(playback.engine == .native)
        #expect(playback.startFromBeginning)
        #expect(playback.progressKey?.id == PlaybackKey.movie(profileId: "p", streamId: 2).id)
    }

    @Test func episodeRequestsCarryTheirEngine() throws {
        let serie = SerieEntity(
            seriesId: 7, num: 1, name: "Show", cover: "", plot: "", cast: "", director: "",
            genre: "", releaseDate: nil, lastModified: nil, rating: "", rating5Based: 0,
            youtubeTrailer: "", episodeRuntime: "", categoryId: "c"
        )
        context.insert(serie)
        let season = SeasonEntity(
            seasonNumber: 1, name: "", overview: "", airDate: "", episodeCount: 2, cover: "", serie: serie
        )
        context.insert(season)
        let first = EpisodeEntity(
            episodeId: "100", episodeNum: 1, title: "Pilot", containerExtension: "mkv",
            plot: "", releaseDate: "", movieImage: "", season: season
        )
        let second = EpisodeEntity(
            episodeId: "101", episodeNum: 2, title: "Two", containerExtension: "mp4",
            plot: "", releaseDate: "", movieImage: "", season: season
        )
        context.insert(first)
        context.insert(second)
        try context.save()

        let repository = XtreamAPIService(credentials: XtreamCredentials(
            serverURL: "http://example.com", username: "u", password: "p"
        ))
        let playback = EpisodePlayback.make(
            url: URL(string: "http://example.com/stream")!,
            episode: first, serie: serie, profileId: "p",
            repository: repository, fromBeginning: false
        )
        #expect(playback.engine == .vlc)
        #expect(playback.upNext != nil)
        #expect(EpisodePlayback.streamURL(for: first, repository: repository)?.lastPathComponent == "100.mkv")
    }

    // MARK: Stream file names

    @Test func vodFileNameNormalizesTheExtension() {
        #expect(XtreamAPIService.vodFileName("12", "mkv") == "12.mkv")
        #expect(XtreamAPIService.vodFileName("12", " .MKV ") == "12.mkv")
        #expect(XtreamAPIService.vodFileName("12", "") == "12.mp4")
    }

    // MARK: Shared player helpers

    @Test func resumeSeekTarget() {
        #expect(PlaybackSession.seekTarget(resumeAt: nil, duration: 600) == nil)
        #expect(PlaybackSession.seekTarget(resumeAt: 10, duration: 600) == nil, "too early to resume")
        #expect(PlaybackSession.seekTarget(resumeAt: 120, duration: 600) == 120)
        #expect(PlaybackSession.seekTarget(resumeAt: 595, duration: 600) == nil, "too close to the end")
        #expect(PlaybackSession.seekTarget(resumeAt: 120, duration: nil) == 120, "length not known yet")
        #expect(PlaybackSession.seekTarget(resumeAt: 120, duration: .nan) == 120)
    }

    @Test func timecodes() {
        #expect(PlaybackTimecode.string(0) == "0:00")
        #expect(PlaybackTimecode.string(65.9) == "1:05")
        #expect(PlaybackTimecode.string(3_723) == "1:02:03")
        #expect(PlaybackTimecode.string(-4) == "0:00")
        #expect(PlaybackTimecode.string(.infinity) == "0:00")
    }

    @Test func vlcTrackListsArePaired() {
        let tracks = VLCPlayerController.tracks(
            names: ["Disable", "English", "", 42],
            ids: [NSNumber(value: -1), NSNumber(value: 1), NSNumber(value: 2), NSNumber(value: 3)]
        )
        #expect(tracks.map(\.id) == [-1, 1, 2, 3])
        #expect(tracks[1].name == "English")
        #expect(tracks[2].name == "Track 2", "blank names get a label")
        #expect(tracks[3].name == "Track 3", "non-string names get a label")
    }

    /// The framework is embedded and loads in the app process (a missing or
    /// unsigned embed fails at launch, long before any MKV is played).
    @Test func vlcKitLoads() {
        #expect(!VLCLibrary.shared().version.isEmpty)
    }

    private func makeMovie(streamId: Int, ext: String) -> MovieEntity {
        let movie = MovieEntity(
            streamId: streamId, num: streamId, name: "Movie \(streamId)", streamType: "movie",
            streamIcon: "", rating5Based: 0, added: "", isAdult: false, categoryId: "c",
            containerExtension: ext, customSid: nil, directSource: ""
        )
        context.insert(movie)
        return movie
    }
}
