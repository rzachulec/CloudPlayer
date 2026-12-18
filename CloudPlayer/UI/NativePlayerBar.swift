import NukeUI
import SwiftUI

/// Nuke-backed cached artwork thumbnail with zero flicker on scroll/recycling.
struct CachedArtwork: View {
    let url: URL?
    let size: CGFloat
    var cornerRadius: CGFloat = 5

    var body: some View {
        LazyImage(url: url) { state in
            if let image = state.image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
                    .overlay(
                        Image(systemName: "music.note")
                            .font(.system(size: max(10, size * 0.34)))
                            .foregroundStyle(.secondary)
                    )
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(.separator, lineWidth: 0.5)
        )
    }
}

/// Apple Music–style floating Liquid Glass capsule player backed by native `AudioEngine`.
struct NativePlayerBar: View {
    @Bindable var app: AppController
    var onMini: () -> Void

    static let height: CGFloat = 46

    var body: some View {
        let audio = app.audio
        let track = audio.currentTrack
        HStack(spacing: 12) {
            transport(audio)
            nowPlaying(audio: audio, track: track)
                .frame(minWidth: 120, maxWidth: .infinity)
            trailing(audio: audio, track: track)
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(height: Self.height)
        .frame(maxWidth: 760)
        .modifier(NativeCapsuleGlass())
        // Glass/material backgrounds aren't hit-testable: without a shape and a handler, clicks between
        // the buttons fell through to the list underneath, and right-clicks never reached the bar.
        .contentShape(Capsule())
        .onTapGesture {}
        .contextMenu {
            NowPlayingContextMenu(app: app, onMini: onMini)
        }
    }

    private func transport(_ audio: AudioEngine) -> some View {
        HStack(spacing: 14) {
            IconButton(
                symbol: "shuffle",
                size: 11,
                active: audio.queue.shuffle,
                help: "Shuffle"
            ) { audio.toggleShuffle() }
                .opacity(audio.queue.shuffle ? 1 : 0.5)

            IconButton(symbol: "backward.fill", size: 14, help: "Previous") { audio.previous() }

            ZStack {
                IconButton(
                    symbol: audio.isPlaying ? "pause.fill" : "play.fill",
                    size: 18,
                    help: audio.isPlaying ? "Pause" : "Play"
                ) { audio.togglePlayPause() }
                    .opacity(audio.isBuffering ? 0.35 : 1)
                if audio.isBuffering {
                    ProgressView().controlSize(.mini)
                }
            }

            IconButton(symbol: "forward.fill", size: 14, help: "Next") { audio.next() }

            IconButton(
                symbol: audio.queue.repeatMode == .one ? "repeat.1" : "repeat",
                size: 11,
                active: audio.queue.repeatMode != .none,
                help: "Repeat: \(audio.queue.repeatMode.rawValue)"
            ) { audio.cycleRepeat() }
                .opacity(audio.queue.repeatMode != .none ? 1 : 0.5)
        }
        .disabled(!audio.hasTrack)
        .fixedSize()
    }

    private func nowPlaying(audio: AudioEngine, track: SCTrack?) -> some View {
        HStack(spacing: 9) {
            Button {
                if let track { app.router.navigate(to: .track(track)) }
            } label: {
                CachedArtwork(url: track?.resolvedArtworkURL(size: .small), size: 32, cornerRadius: 4)
            }
            .buttonStyle(.plain)
            .disabled(track == nil)
            .help("Go to Track")

            NowPlayingInfo(
                audio: audio,
                track: track,
                onOpenTrack: { app.router.navigate(to: .track($0)) },
                onOpenUser: { app.router.navigate(to: .user($0)) }
            )
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
    }

    private func trailing(audio: AudioEngine, track: SCTrack?) -> some View {
        let liked = track.map { app.library.isLiked($0.id) } ?? false
        return HStack(spacing: 12) {
            IconButton(
                symbol: liked ? "heart.fill" : "heart",
                size: 13,
                active: liked,
                help: liked ? "Unlike" : "Like"
            ) { app.toggleLikeCurrentTrack() }
                .disabled(!audio.hasTrack)

            IconButton(
                symbol: "list.bullet",
                size: 13,
                active: audio.queueVisible,
                help: "Up Next"
            ) { audio.queueVisible.toggle() }
                .disabled(!audio.hasTrack)

            IconButton(
                symbol: "arrow.up.left.and.arrow.down.right",
                size: 13,
                active: app.isFocusMode,
                help: "Focus Mode"
            ) {
                if app.isFocusMode {
                    app.exitFocusMode()
                } else {
                    app.enterFocusMode()
                }
            }
            .disabled(!audio.hasTrack)

            IconButton(symbol: "pip.enter", size: 13, help: "Mini Player (⇧⌘M)", action: onMini)

            NativeVolumeButton(audio: audio)
        }
        .fixedSize()
    }
}

/// Right-click menu for the player pill: transport, the current track, and player views.
private struct NowPlayingContextMenu: View {
    @Bindable var app: AppController
    var onMini: () -> Void

    var body: some View {
        let audio = app.audio
        if let track = audio.currentTrack {
            let liked = app.library.isLiked(track.id)
            Button(audio.isPlaying ? "Pause" : "Play", systemImage: audio.isPlaying ? "pause.fill" : "play.fill") {
                audio.togglePlayPause()
            }
            Button("Next", systemImage: "forward.fill") { audio.next() }
            Button("Previous", systemImage: "backward.fill") { audio.previous() }
            Divider()
            Button("Go to Track", systemImage: "waveform") {
                app.router.navigate(to: .track(track))
            }
            if let user = track.user {
                Button("Go to Artist", systemImage: "person.crop.circle") {
                    app.router.navigate(to: .user(user))
                }
            }
            Button(liked ? "Unlike" : "Like", systemImage: liked ? "heart.slash" : "heart") {
                app.toggleLike(track)
            }
            AddToPlaylistMenu(tracks: [track], app: app)
            Divider()
            TrackDownloadMenuItems(track: track, app: app)
            Divider()
            Button(audio.queueVisible ? "Hide Up Next" : "Show Up Next", systemImage: "list.bullet") {
                audio.queueVisible.toggle()
            }
            Button(app.isFocusMode ? "Exit Focus Mode" : "Focus Mode", systemImage: "arrow.up.left.and.arrow.down.right") {
                app.isFocusMode ? app.exitFocusMode() : app.enterFocusMode()
            }
            Button("Mini Player", systemImage: "pip.enter", action: onMini)
            if let url = track.permalinkURL {
                Divider()
                ContextShareSubmenu(url: url) {
                    app.showToast("Copied link")
                }
                Button("Open on SoundCloud", systemImage: "safari") {
                    NSWorkspace.shared.open(url)
                }
            }
        } else {
            Button("Mini Player", systemImage: "pip.enter", action: onMini)
        }
    }
}

/// Title / artist / scrubber stack from the centre of the player pill. Also used as-is in Focus Mode.
struct NowPlayingInfo: View {
    let audio: AudioEngine
    let track: SCTrack?
    var onOpenTrack: (SCTrack) -> Void
    var onOpenUser: (SCUser) -> Void
    /// Focus Mode: swap title/artist for previous / play-pause / next (on pointer movement).
    var showsTransport = false

    /// Pointer is over (or dragging) the scrubber: title/artist blur away to show the times.
    @State private var scrubEngaged = false
    /// Where a drag currently sits, so the elapsed time follows the finger before the seek lands.
    @State private var scrubPreview: Double?

    private var isCurrent: Bool { track?.id == audio.currentTrack?.id }
    /// Scrubbing wins over the transport: the times need the middle row.
    private var transportShown: Bool { showsTransport && !scrubEngaged }
    private var textHidden: Bool { scrubEngaged || showsTransport }

    var body: some View {
        // Three equal rows (title / artist / scrubber), each centred in its third.
        // While scrubbing, title and artist blur away and the times take the middle row.
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if let track { onOpenTrack(track) }
            } label: {
                Text(track?.title ?? "Not Playing")
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(track == nil)
            .modifier(ScrubDimmed(active: textHidden))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

            ZStack {
                Button {
                    if let user = track?.user { onOpenUser(user) }
                } label: {
                    Text(track?.artistName ?? "")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                .disabled(track?.user == nil)
                .modifier(ScrubDimmed(active: textHidden))
                .frame(maxWidth: .infinity, alignment: .leading)

                ScrubTimesLabel(audio: audio, preview: scrubPreview, active: scrubEngaged)
                    .opacity(scrubEngaged ? 1 : 0)
                    // Rise by exactly as much as the scrubber grows upward, keeping the gap constant.
                    .offset(y: scrubEngaged
                        ? -(NativeThinScrubber.activeThickness - NativeThinScrubber.restThickness)
                        : 0)
                    .allowsHitTesting(false)
            }
            .frame(maxHeight: .infinity)

            NativeThinScrubber(audio: audio, engaged: $scrubEngaged, preview: $scrubPreview)
                .frame(maxHeight: .infinity)
                // Only scrub the track that's actually playing (Focus Mode can show another).
                .opacity(isCurrent ? 1 : 0)
                .disabled(!isCurrent)
        }
        .frame(height: 39)
        // Transport spans the title + artist rows (top two thirds).
        .overlay(alignment: .top) {
            transport
                .frame(height: 26)
                .opacity(transportShown ? 1 : 0)
                .allowsHitTesting(transportShown)
        }
        .animation(NativeThinScrubber.growAnimation, value: scrubEngaged)
        .animation(NativeThinScrubber.growAnimation, value: showsTransport)
    }

    private var transport: some View {
        HStack(spacing: 18) {
            // Shuffle / repeat sit back further than in the pill (on 0.6, off 0.3 vs 1 / 0.5)
            // so previous / play / next stay the focus.
            IconButton(
                symbol: "shuffle",
                size: 10,
                active: audio.queue.shuffle,
                help: "Shuffle"
            ) { audio.toggleShuffle() }
                .opacity(audio.queue.shuffle ? 0.6 : 0.3)

            IconButton(symbol: "backward.fill", size: 12, help: "Previous") { audio.previous() }
            ZStack {
                IconButton(
                    symbol: audio.isPlaying ? "pause.fill" : "play.fill",
                    size: 16,
                    help: audio.isPlaying ? "Pause" : "Play"
                ) { audio.togglePlayPause() }
                    .opacity(audio.isBuffering ? 0.35 : 1)
                if audio.isBuffering {
                    ProgressView().controlSize(.mini)
                }
            }
            IconButton(symbol: "forward.fill", size: 12, help: "Next") { audio.next() }

            IconButton(
                symbol: audio.queue.repeatMode == .one ? "repeat.1" : "repeat",
                size: 10,
                active: audio.queue.repeatMode != .none,
                help: "Repeat: \(audio.queue.repeatMode.rawValue)"
            ) { audio.cycleRepeat() }
                .opacity(audio.queue.repeatMode != .none ? 0.6 : 0.3)
        }
        .frame(maxWidth: .infinity)
        .disabled(!audio.hasTrack)
    }
}

/// Elapsed on the left, total on the right, sitting where the title/artist were.
/// Isolated in its own view so `NowPlayingInfo` never re-evaluates on playback ticks, and only
/// observes `audio.position` while the scrubber is engaged in a visible window.
private struct ScrubTimesLabel: View {
    let audio: AudioEngine
    let preview: Double?
    let active: Bool
    @Environment(\.isLivePlaybackVisible) private var isLiveVisible

    var body: some View {
        let duration = audio.duration
        let currentPos = (active && isLiveVisible) ? audio.position : audio.livePosition
        let fraction = min(max(preview ?? (duration > 0 ? currentPos / duration : 0), 0), 1)
        HStack {
            Text(formatTime(fraction * duration))
            Spacer()
            Text(formatTime(duration))
        }
        .font(.system(size: 12, weight: .semibold).monospacedDigit())
    }
}

/// Blurs and fades title/artist out of the way while the scrubber is engaged.
private struct ScrubDimmed: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        content
            .blur(radius: active ? 5 : 0)
            .opacity(active ? 0.3 : 1)
            .allowsHitTesting(!active)
    }
}

struct NativeThinScrubber: View {
    @Bindable var audio: AudioEngine
    @Binding var engaged: Bool
    @Binding var preview: Double?
    @State private var scrub: Double? {
        didSet { preview = scrub }
    }
    /// Hover only counts after the pointer has rested briefly, so sweeping across the line
    /// (e.g. up to the Focus Mode controls) doesn't flash it open. Dragging engages instantly.
    @State private var hovering = false
    @State private var hoverTask: Task<Void, Never>?
    static let hoverDelay: Duration = .milliseconds(180)

    static let rowHeight: CGFloat = 13
    static let restThickness: CGFloat = 4
    static let activeThickness: CGFloat = 12
    /// Shared by the bar so the times rise in step with the line growing.
    static let growAnimation = Animation.spring(response: 0.26, dampingFraction: 0.86)

    /// Rounds the filled capsule width to whole screen pixels so sub-pixel playback ticks don't
    /// trigger unnecessary SwiftUI / AppKit redraws.
    static func quantizedFillWidth(width: CGFloat, fraction: Double, scale: CGFloat) -> CGFloat {
        let clampedFraction = min(max(fraction, 0), 1)
        let s = max(scale, 1)
        return (max(width, 0) * clampedFraction * s).rounded() / s
    }

    var body: some View {
        let enabled = audio.hasTrack && audio.duration > 0
        let active = enabled && (hovering || scrub != nil)
        GeometryReader { geo in
            // The line is drawn as a bottom-aligned overlay so it can't affect layout: growing
            // past the row's free space would otherwise enlarge the frame and push its bottom down.
            Color.clear
                .overlay(alignment: .bottom) {
                    ScrubberBar(audio: audio, scrub: scrub, active: active, width: geo.size.width)
                }
                .contentShape(Rectangle())
            .onHover { inside in
                hoverTask?.cancel()
                if inside {
                    hoverTask = Task { @MainActor in
                        try? await Task.sleep(for: Self.hoverDelay)
                        guard !Task.isCancelled else { return }
                        hovering = true
                    }
                } else {
                    hovering = false
                }
            }
            .onDisappear { hoverTask?.cancel() }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard enabled else { return }
                        scrub = min(max(v.location.x / geo.size.width, 0), 1)
                    }
                    .onEnded { v in
                        guard enabled else { return }
                        let f = min(max(v.location.x / geo.size.width, 0), 1)
                        audio.seek(fraction: f)
                        scrub = nil
                    }
            )
            .animation(Self.growAnimation, value: active)
            .onChange(of: active, initial: true) { _, isActive in engaged = isActive }
        }
        // Full row height so the whole third is grabbable, not just the thin line.
        .frame(height: Self.rowHeight)
    }
}

/// Leaf view that observes `audio.position` (only when its window is visible and not dragging)
/// and quantizes the filled capsule width to whole screen pixels so sub-pixel ticks don't dirty
/// the backing store (especially important inside the translucent floating Mini Player panel).
private struct ScrubberBar: View {
    let audio: AudioEngine
    let scrub: Double?
    let active: Bool
    let width: CGFloat
    @Environment(\.isLivePlaybackVisible) private var isLiveVisible
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let duration = audio.duration
        let currentPos: Double = {
            if scrub != nil { return 0 }
            return isLiveVisible ? audio.position : audio.livePosition
        }()
        let fraction = min(max(scrub ?? (duration > 0 ? currentPos / duration : 0), 0), 1)
        let fillWidth = NativeThinScrubber.quantizedFillWidth(width: width, fraction: fraction, scale: displayScale)
        ScrubberBarVisual(fillWidth: fillWidth, active: active)
            .equatable()
    }
}

private struct ScrubberBarVisual: View, Equatable {
    let fillWidth: CGFloat
    let active: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.primary.opacity(0.25))
            Capsule().fill(.primary.opacity(active ? 0.95 : 0.75))
                .frame(width: fillWidth)
        }
        .frame(height: active ? NativeThinScrubber.activeThickness : NativeThinScrubber.restThickness)
        .padding(.bottom, (NativeThinScrubber.rowHeight - NativeThinScrubber.restThickness) / 2)
    }
}

private struct NativeVolumeButton: View {
    @Bindable var audio: AudioEngine
    @State private var open = false

    var body: some View {
        IconButton(symbol: symbol, size: 13, help: "Volume") { open.toggle() }
            .popover(isPresented: $open, arrowEdge: .top) {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                    Slider(value: $audio.volume, in: 0...1)
                        .controlSize(.small)
                        .frame(width: 140)
                    Image(systemName: "speaker.wave.3.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                .padding(12)
            }
    }

    private var symbol: String {
        switch audio.volume {
        case 0: "speaker.slash.fill"
        case ..<0.34: "speaker.wave.1.fill"
        case ..<0.67: "speaker.wave.2.fill"
        default: "speaker.wave.3.fill"
        }
    }
}

private struct NativeCapsuleGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        }
    }
}

#if DEBUG
#Preview("Player bar") {
    @Previewable @State var app = AppController.preview()
    NativePlayerBar(app: app, onMini: {})
        .padding(20)
        .frame(width: 1000)
}

#Preview("Player bar, narrow") {
    @Previewable @State var app = AppController.preview(nowPlaying: PreviewData.longTrack, position: 1_800)
    NativePlayerBar(app: app, onMini: {})
        .padding(20)
        .frame(width: 640)
}

#Preview("Now playing info") {
    @Previewable @State var app = AppController.preview()
    NowPlayingInfo(audio: app.audio, track: app.audio.currentTrack, onOpenTrack: { _ in }, onOpenUser: { _ in },
                   showsTransport: true)
        .padding(20)
        .frame(width: 420)
}

#Preview("Artwork") {
    HStack(spacing: 12) {
        CachedArtwork(url: PreviewData.track.artworkURL, size: 64, cornerRadius: 8)
        CachedArtwork(url: PreviewData.lineArtTrack.artworkURL, size: 40)
        // No artwork: the placeholder.
        CachedArtwork(url: nil, size: 40)
    }
    .padding(20)
}
#endif
