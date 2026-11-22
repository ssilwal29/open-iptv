import Foundation
import Observation
import OSLog
import TVVLCKit
import UIKit

private let logger = Logger(subsystem: "com.openiptv.app", category: "VLCPlayer")

/// Drives a `VLCMediaPlayer` for `VLCPlayerView` and republishes its state for
/// SwiftUI. Used for containers AVPlayer can't open (see `PlaybackEngine`).
///
/// The libVLC player is created in `start`, not in `init`: SwiftUI evaluates a
/// `@State` default every time the view struct is rebuilt, and each throwaway
/// instance would otherwise spin up a libVLC player.
@MainActor
@Observable
final class VLCPlayerController: NSObject {
    enum Phase: Equatable {
        case idle
        case opening
        case playing
        case paused
        case ended
        case failed
    }

    struct Track: Identifiable, Equatable {
        /// libVLC's track id; `-1` is "off" for subtitles.
        let id: Int32
        let name: String
    }

    private(set) var phase: Phase = .idle
    /// True while the stream is opening or refilling its buffer.
    private(set) var isBuffering = false
    /// Seconds into the media.
    private(set) var position: Double = 0
    /// Seconds; 0 until libVLC knows the length.
    private(set) var duration: Double = 0
    private(set) var audioTracks: [Track] = []
    private(set) var subtitleTracks: [Track] = []
    private(set) var selectedAudioTrack: Int32 = -1
    private(set) var selectedSubtitleTrack: Int32 = -1

    /// Where the play head is heading: a pending seek's target, else `position`.
    /// Shown by the scrubber so repeated skips don't jump back while libVLC
    /// catches up.
    var displayPosition: Double { pendingSeek?.target ?? position }

    /// `(position, duration)` about every `progressInterval` seconds of playback.
    @ObservationIgnored var onProgress: ((Double, Double) -> Void)?
    /// Fired once when the media plays through to its end.
    @ObservationIgnored var onEnded: (() -> Void)?

    @ObservationIgnored private var player: VLCMediaPlayer?
    @ObservationIgnored private weak var drawable: UIView?
    @ObservationIgnored private var pendingResume: Double?
    private var pendingSeek: (target: Double, issuedAt: Date)?
    @ObservationIgnored private var lastProgressReport = Date.distantPast
    @ObservationIgnored private var hasStartedPlaying = false
    @ObservationIgnored private var hasEnded = false
    @ObservationIgnored private var lastTimeUpdate = Date()
    @ObservationIgnored private var stallWatch: Task<Void, Never>?

    static let progressInterval: TimeInterval = 5
    /// Seconds without a clock update before a playing stream counts as buffering.
    static let stallThreshold: TimeInterval = 1.5
    /// libVLC's network buffer, in ms. Its 1 s default stalls on the slower
    /// CDNs Xtream panels redirect VOD to.
    static let networkCachingMilliseconds = 3000

    // MARK: Lifecycle

    /// The view libVLC renders into. Safe to call before or after `start`.
    func attach(_ view: UIView) {
        drawable = view
        player?.drawable = view
    }

    /// Opens `url` and starts playing, seeking to `resumeAt` once the length is
    /// known (see `PlaybackSession.seekTarget`).
    func start(url: URL, resumeAt: Double?) {
        guard player == nil else { return }
        let player = VLCMediaPlayer()
        player.delegate = self
        player.drawable = drawable
        let media = VLCMedia(url: url)
        media.addOption(":network-caching=\(Self.networkCachingMilliseconds)")
        player.media = media
        self.player = player
        pendingResume = resumeAt
        phase = .opening
        isBuffering = true
        player.play()
        watchStalls()
    }

    /// Stops playback and releases libVLC. The controller can't be restarted.
    func stop() {
        guard let player else { return }
        stallWatch?.cancel()
        player.delegate = nil
        player.stop()
        player.drawable = nil
        self.player = nil
        isBuffering = false
    }

    // MARK: Transport

    func togglePlayPause() {
        guard let player else { return }
        switch phase {
        case .playing, .opening:
            pause()
        case .paused:
            player.play()
            phase = .playing
            lastTimeUpdate = Date()
        case .ended:
            hasEnded = false
            seek(to: 0)
            player.play()
            phase = .playing
            lastTimeUpdate = Date()
        case .idle, .failed:
            break
        }
    }

    func pause() {
        guard let player, phase == .playing || phase == .opening, player.canPause else { return }
        player.pause()
        // Shown at once; libVLC only confirms through `isPlaying`.
        if hasStartedPlaying {
            phase = .paused
            isBuffering = false
        }
    }

    /// Relative skip. Successive skips build on the previous target rather than
    /// the reported time, which lags behind a seek for a moment.
    func skip(by seconds: Double) {
        let base = activePendingSeek?.target ?? position
        seek(to: base + seconds)
    }

    func seek(to seconds: Double) {
        guard let player, player.isSeekable else { return }
        var target = max(0, seconds)
        if duration > 0 { target = min(target, max(0, duration - 1)) }
        pendingSeek = (target, Date())
        player.time = VLCTime(int: Int32(clamping: Int(target * 1000)))
    }

    func selectAudioTrack(_ id: Int32) {
        guard let player else { return }
        player.currentAudioTrackIndex = id
        selectedAudioTrack = player.currentAudioTrackIndex
    }

    func selectSubtitleTrack(_ id: Int32) {
        guard let player else { return }
        player.currentVideoSubTitleIndex = id
        selectedSubtitleTrack = player.currentVideoSubTitleIndex
    }

    // MARK: libVLC state
    //
    // TVVLCKit 3.7 reports `buffering` (with `isPlaying == true`) the whole
    // time frames are playing and never `playing`; a pause only shows as
    // `isPlaying == false`, never as `paused`. Only `error`, `ended` and
    // `stopped` are trustworthy. So: playing means the clock is advancing,
    // paused means `isPlaying` went false after playback began, and buffering
    // means the clock stalled (`watchStalls`).

    private var activePendingSeek: (target: Double, issuedAt: Date)? {
        guard let pendingSeek, Date().timeIntervalSince(pendingSeek.issuedAt) < 2 else { return nil }
        return pendingSeek
    }

    private func refreshState() {
        guard let player else { return }
        switch player.state {
        case .error:
            logger.error("VLC playback failed")
            isBuffering = false
            phase = .failed
        case .ended:
            finish()
        case .stopped:
            // libVLC can report `stopped` instead of `ended` at end of file.
            if hasStartedPlaying, duration > 0, duration - position < 5 { finish() }
        default:
            if !player.isPlaying, hasStartedPlaying, phase == .playing {
                phase = .paused
                isBuffering = false
            }
            refreshTracks()
        }
    }

    private func refreshTime() {
        guard let player else { return }
        position = Double(player.time.intValue) / 1000
        if duration == 0 { refreshDuration() }
        if let pendingSeek, abs(position - pendingSeek.target) < 2 || activePendingSeek == nil {
            self.pendingSeek = nil
        }
        guard player.isPlaying, phase != .ended, phase != .failed else { return }
        lastTimeUpdate = Date()
        isBuffering = false
        phase = .playing
        if !hasStartedPlaying {
            hasStartedPlaying = true
            refreshDuration()
            refreshTracks()
            applyPendingResume()
            // The first report waits a full interval, so it comes after the
            // resume seek rather than at 0 s.
            lastProgressReport = Date()
        }
        if Date().timeIntervalSince(lastProgressReport) >= Self.progressInterval {
            lastProgressReport = Date()
            onProgress?(position, duration)
        }
    }

    /// Flags buffering when a playing stream's clock stops advancing.
    private func watchStalls() {
        stallWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                if self.phase == .playing,
                   Date().timeIntervalSince(self.lastTimeUpdate) > Self.stallThreshold {
                    self.isBuffering = true
                }
            }
        }
    }

    private func refreshDuration() {
        guard let length = player?.media?.length.intValue, length > 0 else { return }
        duration = Double(length) / 1000
    }

    private func applyPendingResume() {
        defer { pendingResume = nil }
        guard let target = PlaybackSession.seekTarget(resumeAt: pendingResume, duration: duration) else { return }
        seek(to: target)
    }

    private func refreshTracks() {
        guard let player else { return }
        // Assign only on change: this runs on every state callback, and each
        // write would re-render the track panel under the viewer's focus.
        let audio = Self.tracks(names: player.audioTrackNames, ids: player.audioTrackIndexes)
            .filter { $0.id != -1 }
        let subtitles = Self.tracks(names: player.videoSubTitlesNames, ids: player.videoSubTitlesIndexes)
            .map { $0.id == -1 ? Track(id: -1, name: String(localized: "Off")) : $0 }
        if audio != audioTracks { audioTracks = audio }
        if subtitles != subtitleTracks { subtitleTracks = subtitles }
        if player.currentAudioTrackIndex != selectedAudioTrack { selectedAudioTrack = player.currentAudioTrackIndex }
        if player.currentVideoSubTitleIndex != selectedSubtitleTrack { selectedSubtitleTrack = player.currentVideoSubTitleIndex }
    }

    private func finish() {
        guard !hasEnded else { return }
        hasEnded = true
        phase = .ended
        isBuffering = false
        if duration > 0 {
            position = duration
            onProgress?(duration, duration)
        }
        onEnded?()
    }

    /// Pairs libVLC's parallel name/id arrays.
    nonisolated static func tracks(names: [Any], ids: [Any]) -> [Track] {
        zip(names, ids).compactMap { name, id in
            guard let id = (id as? NSNumber)?.int32Value else { return nil }
            let label = (name as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "Track \(id)")
            return Track(id: id, name: label)
        }
    }
}

extension VLCPlayerController: VLCMediaPlayerDelegate {
    // libVLC doesn't promise which thread these arrive on; hop to the main
    // actor and read the player's current state there.
    nonisolated func mediaPlayerStateChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in self?.refreshState() }
    }

    nonisolated func mediaPlayerTimeChanged(_ aNotification: Notification) {
        Task { @MainActor [weak self] in self?.refreshTime() }
    }
}
