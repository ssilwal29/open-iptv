import Foundation

/// Which player renders a title.
///
/// AVPlayer is preferred: it brings the native transport bar, Info panel, HDR
/// and Atmos. It can't open Matroska, MPEG-TS files, AVI (DivX/Xvid), WebM and
/// the other containers Xtream VOD libraries are full of, so those play in
/// VLCKit (`VLCPlayerView`).
enum PlaybackEngine: Equatable {
    case native
    case vlc

    /// Containers AVPlayer opens: the MP4/QuickTime family and HLS.
    static let nativeContainers: Set<String> = ["mp4", "m4v", "mov", "m3u8"]

    /// Picks the engine from the catalog's `container_extension`.
    ///
    /// The played URL can't decide this: panels redirect VOD to storage URLs
    /// without an extension. Anything not known to work in AVPlayer, including
    /// a missing extension, goes to VLC, which also plays every native format.
    static func forContainer(_ containerExtension: String?) -> PlaybackEngine {
        let normalized = PlaybackEngine.normalize(containerExtension)
        return nativeContainers.contains(normalized) ? .native : .vlc
    }

    /// Lowercased, trimmed and without a leading dot (`" .MKV"` → `"mkv"`).
    static func normalize(_ containerExtension: String?) -> String {
        var ext = (containerExtension ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while ext.hasPrefix(".") { ext.removeFirst() }
        return ext
    }
}
