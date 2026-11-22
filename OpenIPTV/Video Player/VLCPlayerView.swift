import SwiftUI
import SwiftData
import UIKit

/// Full-screen VLC playback for containers AVPlayer can't open (MKV, MPEG-TS,
/// AVI...). The VLC counterpart of `VideoPlayerView`: the same resume,
/// progress and Up Next contract through `PlaybackSession`, with SwiftUI
/// controls because libVLC has no transport UI of its own.
///
/// Siri Remote: Play/Pause toggles playback anywhere. With the controls
/// hidden, left/right skip 10 s and any other press shows them. Menu closes
/// the track panel, then the controls, then the player.
struct VLCPlayerView: View {
    let url: URL
    let title: String
    let metadata: PlaybackMetadata?
    let onPlayedToEnd: (() -> Void)?

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var controller = VLCPlayerController()
    @State private var session: PlaybackSession
    @State private var controlsVisible = true
    @State private var showingTracks = false
    @State private var showsSeekFeedback = false
    @State private var hideTask: Task<Void, Never>?
    @State private var seekFeedbackTask: Task<Void, Never>?
    @FocusState private var focus: Control?

    private enum Control: Hashable {
        case catcher, skipBack, playPause, skipForward, tracks, close
        case audio(Int32), subtitle(Int32)
    }

    static let skipSeconds: Double = 10
    static let controlsTimeout: Duration = .seconds(5)

    init(
        url: URL,
        title: String,
        progressKey: PlaybackKey? = nil,
        startFromBeginning: Bool = false,
        metadata: PlaybackMetadata? = nil,
        onPlayedToEnd: (() -> Void)? = nil
    ) {
        self.url = url
        self.title = title
        self.metadata = metadata
        self.onPlayedToEnd = onPlayedToEnd
        _session = State(initialValue: PlaybackSession(progressKey: progressKey, startFromBeginning: startFromBeginning))
    }

    private var info: PlaybackMetadata { metadata ?? PlaybackMetadata(title: title) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VLCVideoSurface(controller: controller).ignoresSafeArea()

            if controller.isBuffering, controller.phase != .failed {
                ProgressView().tint(.white).scaleEffect(1.5)
            }

            if controller.phase == .failed {
                failureView
            } else if controlsVisible {
                controlsOverlay
                    .disabled(showingTracks)
                    .transition(.opacity)
            } else {
                remoteCatcher
                if showsSeekFeedback {
                    seekFeedback.transition(.opacity)
                }
            }

            if showingTracks {
                trackPanel.transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .foregroundStyle(.white)
        .animation(.easeInOut(duration: 0.25), value: controlsVisible)
        .animation(.easeInOut(duration: 0.25), value: showingTracks)
        .animation(.easeInOut(duration: 0.2), value: showsSeekFeedback)
        .onAppear(perform: begin)
        .onDisappear(perform: end)
        .onPlayPauseCommand {
            controller.togglePlayPause()
            if !controlsVisible { revealControls() }
        }
        .onExitCommand(perform: handleExit)
        .onChange(of: controller.phase) { _, phase in
            switch phase {
            case .paused:
                // Paused video always shows where it is.
                if !controlsVisible { revealControls() } else { hideTask?.cancel() }
            case .playing:
                scheduleHide()
            default:
                break
            }
        }
        .onChange(of: focus) { _, _ in scheduleHide() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { controller.pause() }
        }
    }

    // MARK: Lifecycle

    private func begin() {
        session.begin()
        controller.onProgress = { [session, modelContext] position, duration in
            session.record(position: position, duration: duration, in: modelContext)
        }
        controller.onEnded = {
            if let onPlayedToEnd { onPlayedToEnd() } else { dismiss() }
        }
        controller.start(url: url, resumeAt: session.resumePosition(in: modelContext))
        focus = .playPause
    }

    private func end() {
        hideTask?.cancel()
        seekFeedbackTask?.cancel()
        if session.tracksProgress, controller.position > 0 {
            session.record(position: controller.position, duration: controller.duration, in: modelContext)
        }
        controller.stop()
        session.end(in: modelContext)
    }

    // MARK: Controls visibility

    private func revealControls() {
        showsSeekFeedback = false
        controlsVisible = true
        focus = .playPause
        scheduleHide()
    }

    private func hideControls() {
        hideTask?.cancel()
        controlsVisible = false
        focus = .catcher
    }

    /// Hides the controls after `controlsTimeout` of inactivity while playing.
    private func scheduleHide() {
        hideTask?.cancel()
        guard controlsVisible, !showingTracks, controller.phase == .playing else { return }
        hideTask = Task {
            try? await Task.sleep(for: Self.controlsTimeout)
            guard !Task.isCancelled, !showingTracks, controller.phase == .playing else { return }
            hideControls()
        }
    }

    private func handleExit() {
        if showingTracks {
            showingTracks = false
            focus = .tracks
            scheduleHide()
        } else if controlsVisible, controller.phase == .playing {
            hideControls()
        } else {
            dismiss()
        }
    }

    private func skip(_ seconds: Double) {
        controller.skip(by: seconds)
        if controlsVisible {
            scheduleHide()
        } else {
            showsSeekFeedback = true
            seekFeedbackTask?.cancel()
            seekFeedbackTask = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                showsSeekFeedback = false
            }
        }
    }

    private func openTracks() {
        hideTask?.cancel()
        showingTracks = true
        if let audio = controller.audioTracks.first(where: { $0.id == controller.selectedAudioTrack }) ?? controller.audioTracks.first {
            focus = .audio(audio.id)
        } else if let subtitle = controller.subtitleTracks.first {
            focus = .subtitle(subtitle.id)
        }
    }

    // MARK: Surfaces

    /// Invisible full-screen focus target while the controls are hidden, so the
    /// remote's presses reach the player.
    private var remoteCatcher: some View {
        Button(action: revealControls) {
            Color.clear
        }
        .buttonStyle(RemoteCatcherButtonStyle())
        .focused($focus, equals: .catcher)
        .defaultFocus($focus, .catcher)
        .onMoveCommand { direction in
            switch direction {
            case .left: skip(-Self.skipSeconds)
            case .right: skip(Self.skipSeconds)
            default: revealControls()
            }
        }
        .ignoresSafeArea()
    }

    private var controlsOverlay: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text(info.title)
                    .font(.displayTitle)
                    .lineLimit(2)
                if let subtitle = info.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.heroSubtitle)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
                if let description = info.description, !description.isEmpty {
                    Text(description)
                        .font(.callout)
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(3)
                        .frame(maxWidth: 1100, alignment: .leading)
                }
            }

            Spacer(minLength: 0)

            VStack(spacing: 28) {
                PlaybackScrubber(position: controller.displayPosition, duration: controller.duration)

                HStack(spacing: 24) {
                    transportButton("gobackward.10", label: "Back 10 Seconds", control: .skipBack) {
                        skip(-Self.skipSeconds)
                    }
                    transportButton(
                        controller.phase == .playing ? "pause.fill" : "play.fill",
                        label: controller.phase == .playing ? "Pause" : "Play",
                        control: .playPause
                    ) {
                        controller.togglePlayPause()
                    }
                    transportButton("goforward.10", label: "Forward 10 Seconds", control: .skipForward) {
                        skip(Self.skipSeconds)
                    }

                    Spacer()

                    if controller.audioTracks.count > 1 || controller.subtitleTracks.count > 1 {
                        Button(action: openTracks) {
                            Label("Audio & Subtitles", systemImage: "captions.bubble")
                                .padding(.horizontal, 8)
                        }
                        .buttonStyle(.glass)
                        .focused($focus, equals: .tracks)
                    }
                }
            }
        }
        .padding(.horizontal, 80)
        .padding(.vertical, 60)
        .background {
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 360)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 420)
            }
            .ignoresSafeArea()
        }
        .defaultFocus($focus, .playPause)
    }

    private func transportButton(
        _ systemImage: String,
        label: LocalizedStringKey,
        control: Control,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title2)
                .frame(width: 56, height: 56)
        }
        .buttonStyle(.glass)
        .focused($focus, equals: control)
        .accessibilityLabel(Text(label))
    }

    private var seekFeedback: some View {
        PlaybackScrubber(position: controller.displayPosition, duration: controller.duration)
            .padding(.horizontal, 80)
            .padding(.bottom, 60)
            .frame(maxHeight: .infinity, alignment: .bottom)
            .background(alignment: .bottom) {
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                    .frame(height: 260)
                    .ignoresSafeArea()
            }
            .allowsHitTesting(false)
    }

    private var trackPanel: some View {
        HStack {
            Spacer()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if !controller.audioTracks.isEmpty {
                        trackSection("Audio") {
                            ForEach(controller.audioTracks) { track in
                                trackButton(track.name, isSelected: track.id == controller.selectedAudioTrack, control: .audio(track.id)) {
                                    controller.selectAudioTrack(track.id)
                                }
                            }
                        }
                    }
                    if !controller.subtitleTracks.isEmpty {
                        trackSection("Subtitles") {
                            ForEach(controller.subtitleTracks) { track in
                                trackButton(track.name, isSelected: track.id == controller.selectedSubtitleTrack, control: .subtitle(track.id)) {
                                    controller.selectSubtitleTrack(track.id)
                                }
                            }
                        }
                    }
                }
                .padding(36)
            }
            .frame(width: 640)
            .glassCard()
        }
        .padding(60)
    }

    private func trackSection<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.cardTitle)
                .foregroundStyle(.white.opacity(0.7))
            content()
        }
    }

    private func trackButton(_ name: String, isSelected: Bool, control: Control, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Text(name).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "checkmark")
                    .opacity(isSelected ? 1 : 0)
                    .accessibilityHidden(!isSelected)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.glass)
        .focused($focus, equals: control)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var failureView: some View {
        VStack(spacing: 22) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 64))
                .foregroundStyle(.white.opacity(0.8))
            Text("This video couldn't be played")
                .font(.sectionTitle)
            Text("The stream may be offline, or the file is damaged or uses a format the player can't decode.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 900)
            Button("Close") { dismiss() }
                .buttonStyle(.glassProminent)
                .focused($focus, equals: .close)
                .padding(.top, 8)
        }
        .padding(60)
        .defaultFocus($focus, .close)
        .onAppear { focus = .close }
    }
}

/// Elapsed / remaining bar shared by the controls and the skip feedback.
private struct PlaybackScrubber: View {
    let position: Double
    let duration: Double

    private var fraction: Double {
        guard duration > 0 else { return 0 }
        return min(max(position / duration, 0), 1)
    }

    var body: some View {
        VStack(spacing: 12) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule()
                        .fill(Color.progressFill)
                        .frame(width: geometry.size.width * fraction)
                }
            }
            .frame(height: 10)

            HStack {
                Text(PlaybackTimecode.string(position))
                Spacer()
                if duration > 0 {
                    Text("-\(PlaybackTimecode.string(max(duration - position, 0)))")
                }
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(.white.opacity(0.8))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Playback position"))
        .accessibilityValue(Text(duration > 0
            ? "\(PlaybackTimecode.string(position)) of \(PlaybackTimecode.string(duration))"
            : PlaybackTimecode.string(position)))
    }
}

/// `m:ss` under an hour, `h:mm:ss` from an hour.
enum PlaybackTimecode {
    static func string(_ seconds: Double) -> String {
        let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

/// No visual or focus effect: the catcher only routes remote presses.
private struct RemoteCatcherButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
    }
}

/// The UIView libVLC renders into.
private struct VLCVideoSurface: UIViewRepresentable {
    let controller: VLCPlayerController

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        controller.attach(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
