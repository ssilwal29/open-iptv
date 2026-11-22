import Foundation

/// Builds movie playback requests (resume key, Info-panel metadata, player
/// engine) so the detail page, the Continue Watching rail and Top Shelf deep
/// links behave the same. The movie counterpart of `EpisodePlayback`.
@MainActor
enum MoviePlayback {
    /// Resolves the movie's stream (redirect probe) and builds the request.
    /// Nil when no stream URL can be built for the active server.
    static func resolve(
        movie: MovieEntity,
        profileId: String,
        repository: any IPTVRepository,
        fromBeginning: Bool = false
    ) async -> ResolvedPlayback? {
        guard let raw = repository.movieStreamURL(
            streamId: movie.streamId,
            containerExtension: movie.containerExtension
        ) else { return nil }
        let resolved = await StreamURLResolver.shared.resolve(raw)
        return make(url: resolved, movie: movie, profileId: profileId, fromBeginning: fromBeginning)
    }

    static func make(
        url: URL,
        movie: MovieEntity,
        profileId: String,
        fromBeginning: Bool
    ) -> ResolvedPlayback {
        ResolvedPlayback(
            url: url,
            title: movie.name,
            progressKey: .movie(profileId: profileId, streamId: movie.streamId),
            startFromBeginning: fromBeginning,
            engine: .forContainer(movie.containerExtension),
            metadata: PlaybackMetadata(
                title: movie.name,
                description: movie.detail?.plot,
                artworkURL: movie.streamIconURL
            )
        )
    }
}
