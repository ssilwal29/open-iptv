import SwiftData
import UIKit

/// What a VOD player does around the video itself, shared by the AVPlayer
/// (`VideoPlayerView`) and VLC (`VLCPlayerView`) screens: the resume point,
/// periodic progress saves, screensaver suppression and the Top Shelf refresh.
///
/// A plain reference type, so the 5 s progress tick doesn't invalidate views.
@MainActor
final class PlaybackSession {
    private let progressKey: PlaybackKey?
    private let startFromBeginning: Bool
    private var lastPosition: Double = 0
    private var lastDuration: Double = 0
    private var isActive = false

    init(progressKey: PlaybackKey?, startFromBeginning: Bool) {
        self.progressKey = progressKey
        self.startFromBeginning = startFromBeginning
    }

    /// Whether progress is tracked at all (false for live channels).
    var tracksProgress: Bool { progressKey != nil }

    /// Saved position to resume from; nil when starting over, untracked, or
    /// nothing worth resuming.
    func resumePosition(in context: ModelContext) -> Double? {
        guard !startFromBeginning, let progressKey else { return nil }
        return PlaybackProgressStore.resumePosition(for: progressKey, in: context)
    }

    func record(position: Double, duration: Double, in context: ModelContext) {
        guard let progressKey else { return }
        lastPosition = position
        lastDuration = duration
        PlaybackProgressStore.record(progressKey, position: position, duration: duration, in: context)
    }

    /// Call when the player appears. The screensaver is suppressed for the
    /// whole session, not only while frames are playing: buffering gaps on
    /// live and slow VOD streams add up and the screensaver would fire.
    func begin() {
        guard !isActive else { return }
        isActive = true
        IdleTimerGuard.acquire()
    }

    /// Call when the player goes away: saves the seconds since the last tick
    /// and refreshes Top Shelf's Continue Watching.
    func end(in context: ModelContext) {
        guard isActive else { return }
        isActive = false
        IdleTimerGuard.release()
        guard let progressKey else { return }
        if lastPosition > 0 {
            PlaybackProgressStore.record(progressKey, position: lastPosition, duration: lastDuration, in: context)
        }
        TopShelfPublisher.publish(profileId: progressKey.profileId, in: context)
    }

    /// Where to seek for a saved position: past the first 15 s and, when the
    /// duration is known, more than 10 s before the end. Otherwise nil (start
    /// from the top).
    nonisolated static func seekTarget(resumeAt: Double?, duration: Double?) -> Double? {
        guard let resumeAt, resumeAt > 15 else { return nil }
        if let duration, duration.isFinite, duration > 0, resumeAt >= duration - 10 { return nil }
        return resumeAt
    }
}
