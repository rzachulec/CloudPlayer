import Nuke
import NukeUI
import SwiftUI
import UIKit

struct iOSNowPlayingSheet: View {
    let controller: AppController
    let nav: iOSNavCoordinator

    @Environment(\.dismiss) private var dismiss

    @State private var showQueue = false
    @State private var showAddToPlaylist = false
    @State private var artworkDragOffset: CGFloat = 0
    @State private var dismissDragOffset: CGFloat = 0
    @State private var isSheetDismissDragging = false
    @State private var activeArtworkDragAxis: DragAxis?
    @State private var comments: [SCComment] = []
    @State private var timedComments: [SCComment] = []
    @State private var expandWaveform = false
    /// Visual zoom state for the cover + backdrop. Starts in the playing (`1.0×`) state so opening
    /// Now Playing or skipping tracks never dips to paused during HLS stream setup; debounces back
    /// to paused if genuinely paused or stalled on network errors.
    @State private var visualPlaying = true

    private enum DragAxis { case horizontal, vertical }

    private struct VisualPlayState: Equatable {
        let trackID: Int?
        let isPlaying: Bool
        let isBuffering: Bool
        let hasError: Bool
    }

    private static let pausedZoom: CGFloat = 0.82

    var body: some View {
        let audio = controller.audio
        let dragCornerRadius: CGFloat = dismissDragOffset > 0 ? min(44, dismissDragOffset * 0.25) : 0
        GeometryReader { rootGeo in
            let safeTop = rootGeo.safeAreaInsets.top
            let safeBottom = rootGeo.safeAreaInsets.bottom
            let safeLeading = rootGeo.safeAreaInsets.leading
            let safeTrailing = rootGeo.safeAreaInsets.trailing
            let fullWidth = rootGeo.size.width + safeLeading + safeTrailing
            let fullHeight = rootGeo.size.height + safeTop + safeBottom
            let fullSize = CGSize(width: fullWidth, height: fullHeight)
            let isLandscape = fullWidth > fullHeight

            // Deterministic cover frame in full-screen coordinates (0…fullWidth, 0…fullHeight).
            // Never depends on async `onGeometryChange`, so rotation portrait ↔ landscape is
            // mathematically exact on frame 0 with zero stale offset.
            let coverRect: CGRect = {
                guard fullWidth > 1, fullHeight > 1 else {
                    return CGRect(x: 0, y: 100, width: 360, height: 360)
                }
                if isLandscape {
                    let topBarH: CGFloat = 28
                    let hPad: CGFloat = 24
                    let colGap: CGFloat = 28
                    let colTop = safeTop + topBarH
                    let colH = max(120, fullHeight - safeBottom - colTop)
                    let usableW = max(120, fullWidth - safeLeading - safeTrailing - hPad * 2 - colGap)
                    let side = max(120, min(colH - 24, usableW * 0.44))
                    let x = safeLeading + hPad
                    let y = colTop + (colH - side) * 0.5
                    return CGRect(x: x, y: y, width: side, height: side)
                } else {
                    let topBarH: CGFloat = 44
                    let artBandTop = safeTop + topBarH
                    let artBandBottom = fullHeight - safeBottom - 314
                    let side = min(fullWidth, max(240, artBandBottom - artBandTop - 8))
                    let x = (fullWidth - side) * 0.5
                    let y = (artBandTop + artBandBottom - side) * 0.5
                    return CGRect(x: x, y: y, width: side, height: side)
                }
            }()

            ZStack {
                iOSNowPlayingVisualLayer(
                    artworkURL: audio.currentTrack?.resolvedArtworkURL(size: .large),
                    fullSize: fullSize,
                    coverRect: coverRect,
                    isLandscape: isLandscape,
                    artworkDragOffset: artworkDragOffset,
                    isPlaying: visualPlaying,
                    pausedZoom: Self.pausedZoom
                )
                .frame(width: fullWidth, height: fullHeight)

                Group {
                    if let track = audio.currentTrack {
                        if isLandscape {
                            landscapeContent(track: track, audio: audio, artworkSide: coverRect.width)
                        } else {
                            content(track: track, audio: audio, artworkSide: coverRect.width)
                        }
                    } else {
                        ContentUnavailableView("Nothing Playing", systemImage: "music.note")
                            .foregroundStyle(.white)
                    }
                }
                .padding(.top, safeTop)
                .padding(.bottom, safeBottom)
                .padding(.leading, safeLeading)
                .padding(.trailing, safeTrailing)
                .frame(width: fullWidth, height: fullHeight)
            }
            .frame(width: fullWidth, height: fullHeight)
            .clipShape(RoundedRectangle(cornerRadius: dragCornerRadius, style: .continuous))
            .offset(y: dismissDragOffset)
            .position(x: fullWidth * 0.5 - safeLeading, y: fullHeight * 0.5 - safeTop)
        }
        .gesture(
            DragGesture(minimumDistance: 8, coordinateSpace: .global)
                .onChanged { value in
                    let dy = value.translation.height
                    let dx = abs(value.translation.width)
                    if !isSheetDismissDragging {
                        guard dy > 0, dy > dx else { return }
                        isSheetDismissDragging = true
                    }
                    dismissDragOffset = max(0, dy)
                }
                .onEnded { value in
                    let wasDragging = isSheetDismissDragging
                    isSheetDismissDragging = false
                    if wasDragging && shouldDismiss(for: value) {
                        iOSHaptics.soft()
                        dismiss()
                    } else {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                            dismissDragOffset = 0
                        }
                    }
                }
        )
        .sheet(isPresented: $showQueue) {
            iOSQueueSheet(controller: controller, nav: nav)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = audio.currentTrack {
                iOSAddToPlaylistSheet(controller: controller, track: track)
            }
        }
        .task(id: VisualPlayState(
            trackID: audio.currentTrack?.id,
            isPlaying: audio.isPlaying,
            isBuffering: audio.isBuffering,
            hasError: audio.errorMessage != nil
        )) {
            if audio.isPlaying {
                visualPlaying = true
                return
            }
            if audio.errorMessage != nil {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, !controller.audio.isPlaying else { return }
                visualPlaying = false
                return
            }
            if audio.isBuffering {
                // Hold playing zoom while stream resolves; revert to paused if network stalls.
                try? await Task.sleep(for: .milliseconds(3500))
                guard !Task.isCancelled, !controller.audio.isPlaying else { return }
                visualPlaying = false
                return
            }
            // Brief debounce absorbs transient `.paused` KVO ticks on open or track handoff.
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, !controller.audio.isPlaying, !controller.audio.isBuffering else { return }
            visualPlaying = false
        }
        .task(id: audio.currentTrack?.id) {
            guard let track = audio.currentTrack else {
                comments = []
                timedComments = []
                expandWaveform = false
                return
            }
            if let cached = controller.cachedComments(for: track.id) {
                let sorted = cached.sorted { ($0.timestamp ?? Int.max) < ($1.timestamp ?? Int.max) }
                comments = sorted
                timedComments = sorted.filter { $0.timestampSeconds != nil }
                expandWaveform = sorted.isEmpty
            } else {
                comments = []
                timedComments = []
                expandWaveform = false
                let loaded = await controller.loadComments(for: track)
                guard !Task.isCancelled, controller.audio.currentTrack?.id == track.id else { return }
                let sorted = loaded.sorted { ($0.timestamp ?? Int.max) < ($1.timestamp ?? Int.max) }
                comments = sorted
                timedComments = sorted.filter { $0.timestampSeconds != nil }
                if sorted.isEmpty {
                    try? await Task.sleep(for: .milliseconds(280))
                    guard !Task.isCancelled, controller.audio.currentTrack?.id == track.id, comments.isEmpty else { return }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        expandWaveform = true
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func content(track: SCTrack, audio: AudioEngine, artworkSide: CGFloat) -> some View {
        VStack(spacing: 0) {
            // Grabber pill (tap or drag down to dismiss full-screen Now Playing)
            VStack(spacing: 6) {
                Capsule()
                    .fill(.white.opacity(0.38))
                    .frame(width: 38, height: 5)

                if let ctx = audio.queue.contextTitle, !ctx.isEmpty {
                    Text(ctx)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .padding(.horizontal, 24)
            .contentShape(Rectangle())
            .onTapGesture {
                iOSHaptics.soft()
                dismiss()
            }

            Spacer(minLength: 4)

            // Transparent layout slot + swipe-to-skip / swipe-down-to-dismiss target; the visual
            // artwork lives inside `iOSNowPlayingVisualLayer` so cover + folds zoom as ONE layer.
            artworkSlot(side: artworkSide, audio: audio)

            Spacer(minLength: 10)

            // Lower controls container (anchored cleanly near the bottom; padded horizontally while artwork stays full-bleed)
            controlsStack(track: track, audio: audio, compact: false)
                .padding(.horizontal, 24)
                .padding(.bottom, 2)
        }
    }

    private func landscapeContent(track: SCTrack, audio: AudioEngine, artworkSide: CGFloat) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Capsule()
                    .fill(.white.opacity(0.38))
                    .frame(width: 36, height: 4)
                if let ctx = audio.queue.contextTitle, !ctx.isEmpty {
                    Text(ctx)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.78))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .contentShape(Rectangle())
            .onTapGesture {
                iOSHaptics.soft()
                dismiss()
            }

            HStack(alignment: .center, spacing: 28) {
                artworkSlot(side: artworkSide, audio: audio)
                    .frame(maxHeight: .infinity)

                controlsStack(track: track, audio: audio, compact: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 24)
        }
    }

    private func shouldDismiss(for value: DragGesture.Value) -> Bool {
        let dy = value.translation.height
        let predicted = value.predictedEndTranslation.height
        let velocityY = value.velocity.height
        return dy > 75 || (dy > 16 && (predicted > 150 || velocityY > 420))
    }

    private func artworkSlot(side: CGFloat, audio: AudioEngine) -> some View {
        Color.clear
            .frame(width: side, height: side)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .global)
                    .onChanged { value in
                        let tx = value.translation.width
                        let ty = value.translation.height
                        if activeArtworkDragAxis == nil {
                            if abs(tx) > abs(ty) * 1.15 {
                                activeArtworkDragAxis = .horizontal
                            } else if ty > 0 {
                                activeArtworkDragAxis = .vertical
                            }
                        }
                        switch activeArtworkDragAxis {
                        case .horizontal:
                            artworkDragOffset = tx
                        case .vertical:
                            dismissDragOffset = max(0, ty)
                        case nil:
                            break
                        }
                    }
                    .onEnded { value in
                        let axis = activeArtworkDragAxis
                        activeArtworkDragAxis = nil
                        switch axis {
                        case .horizontal:
                            let dx = value.translation.width
                            withAnimation(.spring(duration: 0.25)) { artworkDragOffset = 0 }
                            if dx < -65 {
                                iOSHaptics.medium()
                                audio.next()
                            } else if dx > 65 {
                                iOSHaptics.medium()
                                audio.previous()
                            }
                        case .vertical:
                            if shouldDismiss(for: value) {
                                iOSHaptics.soft()
                                dismiss()
                            } else {
                                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
                                    dismissDragOffset = 0
                                }
                            }
                        case nil:
                            break
                        }
                    }
            )
    }

    private func controlsStack(track: SCTrack, audio: AudioEngine, compact: Bool) -> some View {
        let isLiked = controller.library.isLiked(track.id)
        let dlState = controller.downloads.state(forTrackID: track.id)

        return VStack(spacing: 0) {
            // Track Title, Artist & Like
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Button {
                        nav.openTrackDetail(track)
                    } label: {
                        Text(track.title)
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)

                    if let artist = track.user {
                        Button {
                            nav.openProfile(artist)
                        } label: {
                            Text(track.artistName)
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text(track.artistName)
                            .font(.body)
                            .foregroundStyle(.white.opacity(0.72))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    iOSHaptics.light()
                    controller.toggleLike(track)
                } label: {
                    Image(systemName: isLiked ? "heart.fill" : "heart")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isLiked ? Color.accentColor : .white.opacity(0.9))
                        .frame(width: 28, height: 28)
                }
                .iOSGlassCircleButton(prominent: false)
                .frame(minWidth: 44, minHeight: 44)
            }

            // Isolated live timed comment + scrubber subview so playback ticks don't re-render the rest of Now Playing
            iOSNowPlayingScrubberSection(
                audio: audio,
                track: track,
                comments: comments,
                timedComments: timedComments,
                expandWaveform: expandWaveform,
                onOpenComments: { nav.openTrackDetail(track) }
            )
            .padding(.top, compact ? 8 : 10)

            // Transport Controls
            HStack(spacing: compact ? 44 : 52) {
                Button {
                    iOSHaptics.light()
                    audio.previous()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: compact ? 28 : 32, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    iOSHaptics.medium()
                    let willPlay = !audio.isPlaying
                    visualPlaying = willPlay
                    audio.togglePlayPause()
                } label: {
                    Group {
                        if audio.isBuffering {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(1.3)
                                .frame(width: compact ? 46 : 52, height: compact ? 46 : 52)
                        } else {
                            Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: compact ? 40 : 46, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: compact ? 46 : 52, height: compact ? 46 : 52)
                                .contentTransition(.symbolEffect(.replace))
                        }
                    }
                }
                .buttonStyle(.plain)

                Button {
                    iOSHaptics.light()
                    audio.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: compact ? 28 : 32, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, compact ? 10 : 14)

            // Bottom 3-icon Utility Bar (More · AirPlay · Queue)
            HStack {
                Menu {
                    Button {
                        showAddToPlaylist = true
                    } label: {
                        Label("Add to Playlist…", systemImage: "text.badge.plus")
                    }

                    Button {
                        nav.openTrackDetail(track)
                    } label: {
                        Label("Track Details & Comments", systemImage: "bubble.left.and.text.bubble.right")
                    }

                    if let artist = track.user {
                        Button {
                            nav.openProfile(artist)
                        } label: {
                            Label("Go to Artist", systemImage: "person.circle")
                        }
                    }

                    if dlState.isDownloaded {
                        Button(role: .destructive) {
                            controller.downloads.removeDownloadedTrack(id: track.id)
                        } label: {
                            Label("Remove Download", systemImage: "trash")
                        }
                    } else if dlState.isActive {
                        Button {
                            controller.downloads.cancelDownload(trackID: track.id)
                        } label: {
                            Label("Cancel Download", systemImage: "xmark.circle")
                        }
                    } else {
                        Button {
                            controller.downloads.download(track: track)
                        } label: {
                            Label("Download for Offline", systemImage: "arrow.down.circle")
                        }
                    }

                    Divider()

                    Button {
                        audio.toggleShuffle()
                    } label: {
                        Label(audio.queue.shuffle ? "Shuffle: On" : "Shuffle: Off", systemImage: "shuffle")
                    }

                    Button {
                        audio.cycleRepeat()
                    } label: {
                        Label(repeatLabel(audio.queue.repeatMode), systemImage: repeatIcon(audio.queue.repeatMode))
                    }

                    if let url = track.permalinkURL {
                        ShareLink(item: url) {
                            Label("Share Track", systemImage: "square.and.arrow.up")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }

                iOSAirPlayButton(tintColor: UIColor.white.withAlphaComponent(0.78), activeTintColor: .tintColor)
                    .frame(maxWidth: .infinity, maxHeight: 44)

                Button {
                    showQueue = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                        if audio.queue.shuffle || audio.queue.repeatMode != .none {
                            Image(systemName: audio.queue.shuffle ? "shuffle" : repeatIcon(audio.queue.repeatMode))
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(.white.opacity(0.25), in: Circle())
                                .offset(x: 10, y: -8)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, compact ? 6 : 12)

            if let error = audio.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .padding(.top, 6)
            }
        }
    }

    private func repeatIcon(_ mode: PlaybackRepeatMode) -> String {
        switch mode {
        case .one: "repeat.1"
        case .none, .all: "repeat"
        }
    }

    private func repeatLabel(_ mode: PlaybackRepeatMode) -> String {
        switch mode {
        case .none: "Repeat: Off"
        case .all: "Repeat: All"
        case .one: "Repeat: One"
        }
    }
}

/// Unified backdrop + progressively-feathered artwork layer.
/// Both the overscanned folds backdrop and the artwork live inside ONE `ZStack` scaled by a
/// single `.scaleEffect(zoom, anchor: anchor)`, guaranteeing pixel-locked 120fps pause/play zoom
/// with zero desync, zero corner-topology snap, and zero hard edges.
private struct iOSNowPlayingVisualLayer: View, Equatable {
    let artworkURL: URL?
    let fullSize: CGSize
    let coverRect: CGRect
    let isLandscape: Bool
    let artworkDragOffset: CGFloat
    let isPlaying: Bool
    let pausedZoom: CGFloat

    /// Overscan factor so zooming the unified scene out to `pausedZoom` (including spring bounce)
    /// keeps 100% of the screen covered on all 4 sides.
    private static let overscan: CGFloat = 1.26

    @State private var rendered: iOSFoldBackdropRenderer.Rendered?
    @State private var renderedKey: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.artworkURL == rhs.artworkURL
            && lhs.fullSize == rhs.fullSize
            && lhs.coverRect == rhs.coverRect
            && lhs.isLandscape == rhs.isLandscape
            && lhs.artworkDragOffset == rhs.artworkDragOffset
            && lhs.isPlaying == rhs.isPlaying
    }

    private struct RenderTrigger: Equatable {
        let url: URL?
        let widthBucket: Int
        let heightBucket: Int
        let coverWidthBucket: Int
        let xBucket: Int
        let yBucket: Int
        let recoveryGeneration: Int
    }

    var body: some View {
        let tracker = ShaderLifecycleTracker.shared
        let zoom: CGFloat = isPlaying ? 1.0 : pausedZoom
        let w = max(fullSize.width, 1)
        let h = max(fullSize.height, 1)

        let coverCenterX = coverRect.midX
        let coverCenterY = coverRect.midY
        let anchorX = min(max(coverCenterX / w, 0.1), 0.9)
        let anchorY = min(max(coverCenterY / h, 0.1), 0.9)
        let anchor = UnitPoint(x: anchorX, y: anchorY)

        let overscanW = w * Self.overscan
        let overscanH = h * Self.overscan
        let ox = coverCenterX * (1 - Self.overscan)
        let oy = coverCenterY * (1 - Self.overscan)
        let canvasCenterX = ox + overscanW * 0.5
        let canvasCenterY = oy + overscanH * 0.5

        // Synchronous cache hit on frame 0 (exact-key cache, or portrait prewarmed URL fallback).
        let exactKey = Self.cacheKey(url: artworkURL, coverRect: coverRect, fullSize: fullSize)
        let syncCached: iOSFoldBackdropRenderer.Rendered? = {
            if let exactKey, let hit = iOSFoldBackdropRenderer.shared.cached(for: exactKey) {
                return hit
            }
            if let rendered, renderedKey == exactKey { return rendered }
            if !isLandscape, let urlKey = artworkURL?.absoluteString,
               let hit = iOSFoldBackdropRenderer.shared.cachedFallback(for: urlKey) {
                return hit
            }
            return rendered
        }()
        let activeKey = (exactKey != nil && iOSFoldBackdropRenderer.shared.cached(for: exactKey!) != nil)
            ? exactKey
            : (renderedKey ?? exactKey ?? artworkURL?.absoluteString)
        let luma = syncCached?.meanLuma ?? 0.35

        let trigger = RenderTrigger(
            url: artworkURL,
            widthBucket: Int((w / 8).rounded()),
            heightBucket: Int((h / 8).rounded()),
            coverWidthBucket: Int((coverRect.width / 8).rounded()),
            xBucket: Int((coverRect.minX / 8).rounded()),
            yBucket: Int((coverRect.minY / 8).rounded()),
            recoveryGeneration: tracker.recoveryGeneration
        )

        ZStack {
            Color(white: 0.08)

            // ONE single zooming container holding both the overscanned folds backdrop and
            // the sharp artwork with progressive-blur edge feathering.
            ZStack {
                if syncCached == nil, let url = artworkURL {
                    LazyImage(url: url) { state in
                        if let image = state.image {
                            image
                                .resizable()
                                .scaledToFill()
                                .frame(width: 48, height: 96)
                                .clipped()
                                .blur(radius: 8)
                                .saturation(1.25)
                                .drawingGroup(opaque: true)
                                .scaleEffect(x: overscanW / 48, y: overscanH / 96)
                                .opacity(0.75)
                        }
                    }
                    .position(x: canvasCenterX, y: canvasCenterY)
                    .transition(.opacity)
                }

                if let display = syncCached, let key = activeKey {
                    Image(uiImage: display.image)
                        .resizable()
                        .frame(width: overscanW, height: overscanH)
                        .position(x: canvasCenterX, y: canvasCenterY)
                        .id(key)
                        .transition(.opacity)
                }

                if artworkURL != nil {
                    artworkView(size: coverRect.size)
                        .offset(x: artworkDragOffset * 0.45)
                        .position(x: coverCenterX, y: coverCenterY)
                }
            }
            .frame(width: w, height: h)
            .animation(.easeInOut(duration: 0.45), value: renderedKey)
            .scaleEffect(zoom, anchor: anchor)
            .animation(.spring(response: 0.48, dampingFraction: 0.88), value: isPlaying)

            // Adaptive readability scrim: horizontal in landscape (clear over left artwork,
            // shaded behind right controls) and vertical in portrait (clear over top artwork).
            if isLandscape {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.0), location: 0.00),
                        .init(color: .black.opacity(0.0), location: 0.42),
                        .init(color: .black.opacity(0.14 + 0.18 * luma), location: 0.58),
                        .init(color: .black.opacity(0.24 + 0.22 * luma), location: 1.00),
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            } else {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.16 + 0.16 * luma), location: 0.00),
                        .init(color: .black.opacity(0.0), location: 0.14),
                        .init(color: .black.opacity(0.0), location: 0.54),
                        .init(color: .black.opacity(0.08 + 0.16 * luma), location: 0.69),
                        .init(color: .black.opacity(0.18 + 0.22 * luma), location: 0.86),
                        .init(color: .black.opacity(0.24 + 0.22 * luma), location: 1.00),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        }
        .frame(width: w, height: h)
        .clipped()
        .allowsHitTesting(false)
        .task(id: trigger) {
            await loadFoldFrame(for: artworkURL)
        }
    }

    /// Sharp Retina artwork whose top & bottom edges progressively dissolve into the exact-aligned
    /// blurred cover rendered underneath, plus a gentle side feather for the zoomed-out pause state.
    private func artworkView(size: CGSize) -> some View {
        LazyImage(url: artworkURL) { state in
            if let image = state.image {
                image.resizable().scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.08)
                    Image(systemName: "music.note")
                        .font(.system(size: 52))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .mask {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.00),
                    .init(color: .white.opacity(0.42), location: 0.045),
                    .init(color: .white, location: 0.125),
                    .init(color: .white, location: 0.86),
                    .init(color: .white.opacity(0.42), location: 0.945),
                    .init(color: .clear, location: 1.00),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .mask {
            let sideMid: CGFloat = isLandscape ? 0.045 : 0.02
            let sideFull: CGFloat = isLandscape ? 0.11 : 0.055
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.00),
                    .init(color: .white.opacity(0.5), location: sideMid),
                    .init(color: .white, location: sideFull),
                    .init(color: .white, location: 1.0 - sideFull),
                    .init(color: .white.opacity(0.5), location: 1.0 - sideMid),
                    .init(color: .clear, location: 1.00),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }

    private static func cacheKey(url: URL?, coverRect: CGRect, fullSize: CGSize) -> String? {
        guard let url, fullSize.width > 1, fullSize.height > 1,
              coverRect.width > 1, coverRect.height > 1 else {
            return nil
        }
        let overscanW = fullSize.width * Self.overscan
        let overscanH = fullSize.height * Self.overscan
        let ox = coverRect.midX * (1 - Self.overscan)
        let oy = coverRect.midY * (1 - Self.overscan)
        let normMinX = (coverRect.minX - ox) / overscanW
        let normMinY = (coverRect.minY - oy) / overscanH
        let normWidth = coverRect.width / overscanW
        let aspect = overscanH / overscanW
        return "\(url.absoluteString)#os4_\(Int((normMinX * 100).rounded()))_\(Int((normMinY * 100).rounded()))x\(Int((normWidth * 100).rounded()))x\(Int((aspect * 100).rounded()))"
    }

    @MainActor
    private func loadFoldFrame(for url: URL?) async {
        guard let url else {
            rendered = nil
            renderedKey = nil
            return
        }
        guard fullSize.width > 1, fullSize.height > 1,
              coverRect.width > 1, coverRect.height > 1 else { return }

        let overscanW = fullSize.width * Self.overscan
        let overscanH = fullSize.height * Self.overscan
        let ox = coverRect.midX * (1 - Self.overscan)
        let oy = coverRect.midY * (1 - Self.overscan)

        let aspect = overscanH / overscanW
        let normalizedCover = CGRect(
            x: (coverRect.minX - ox) / overscanW,
            y: (coverRect.minY - oy) / overscanH,
            width: coverRect.width / overscanW,
            height: coverRect.height / overscanH
        )
        let normalizedRadius = 12.0 / overscanW
        let urlKey = url.absoluteString
        let cacheKey = Self.cacheKey(url: url, coverRect: coverRect, fullSize: fullSize)
            ?? "\(urlKey)#os4"

        if let hit = iOSFoldBackdropRenderer.shared.cached(for: cacheKey) {
            rendered = hit
            renderedKey = cacheKey
            ShaderLifecycleTracker.shared.markReady()
            return
        }
        guard ShaderLifecycleTracker.isGPUAllowed else {
            ShaderLifecycleTracker.shared.markDeferredInBackground(reason: "nowplaying-bg")
            return
        }

        let sourceImage: UIImage?
        if let cached = ImagePipeline.shared.cache.cachedImage(for: ImageRequest(url: url))?.image {
            sourceImage = cached
        } else {
            sourceImage = try? await ImagePipeline.shared.image(for: url)
        }
        guard !Task.isCancelled, let sourceImage else { return }

        let result = await Task.detached(priority: .userInitiated) {
            iOSFoldBackdropRenderer.shared.render(
                from: sourceImage,
                cacheKey: cacheKey,
                urlKey: isLandscape ? nil : urlKey,
                aspectRatio: aspect,
                normalizedCoverRect: normalizedCover,
                normalizedCoverRadius: normalizedRadius
            )
        }.value

        guard !Task.isCancelled, let result else { return }
        rendered = result
        renderedKey = cacheKey
    }
}

private struct iOSNowPlayingScrubberSection: View {
    let audio: AudioEngine
    let track: SCTrack
    let comments: [SCComment]
    let timedComments: [SCComment]
    let expandWaveform: Bool
    let onOpenComments: () -> Void

    @State private var scrubFraction: Double?
    @State private var lastScrubCommentID: Int?
    @State private var lastCommentHapticTime: TimeInterval = 0

    private func activeComment(at position: Double) -> SCComment? {
        guard !comments.isEmpty else { return nil }
        guard !timedComments.isEmpty else { return comments.first }
        if let match = timedComments.last(where: { ($0.timestampSeconds ?? 0) <= position + 1.5 }) {
            return match
        }
        return timedComments.first
    }

    var body: some View {
        let duration = max(audio.duration, track.durationSeconds, 1)
        let currentPos = scrubFraction.map { $0 * duration } ?? audio.position
        let progress = min(max(currentPos / duration, 0), 1)
        let currentComment = activeComment(at: currentPos)
        let commentFractions: [Double] = timedComments.compactMap { c in
            guard let ts = c.timestampSeconds, duration > 0 else { return nil }
            return min(max(ts / duration, 0), 1)
        }
        let activeCommentFraction: Double? = currentComment?.timestampSeconds.map { min(max($0 / duration, 0), 1) }

        VStack(spacing: 0) {
            if !expandWaveform {
                ZStack {
                    if let comment = currentComment {
                        Button(action: onOpenComments) {
                            HStack(spacing: 10) {
                                iOSAvatarThumb(url: comment.user?.avatarURL(size: .small), size: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 5) {
                                        Text(comment.user?.displayName ?? "Listener")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.white.opacity(0.65))
                                            .lineLimit(1)
                                        if let ts = comment.timestampSeconds {
                                            Text(formatDuration(ts))
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.white.opacity(0.4))
                                        }
                                    }
                                    Text(comment.body)
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.9))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(comment.id)
                        .transition(.opacity)
                    }
                }
                .frame(height: 46, alignment: .center)
                .clipped()
                .padding(.bottom, 6)
                .animation(.easeInOut(duration: 0.25), value: currentComment?.id)
            }

            VStack(spacing: 6) {
                WaveformView(
                    url: track.waveformURL,
                    progress: progress,
                    isActive: true,
                    height: expandWaveform ? 98 : 46,
                    playedColor: .white,
                    unplayedColor: .white.opacity(0.24),
                    commentFractions: commentFractions,
                    activeCommentFraction: activeCommentFraction,
                    onScrubChange: { f in
                        scrubFraction = f
                        guard let f else {
                            lastScrubCommentID = nil
                            return
                        }
                        let scrubPos = f * duration
                        let hit = activeComment(at: scrubPos)
                        if let hit, hit.id != lastScrubCommentID {
                            let isFirstTouch = (lastScrubCommentID == nil)
                            lastScrubCommentID = hit.id
                            if !isFirstTouch {
                                let now = CACurrentMediaTime()
                                if now - lastCommentHapticTime >= 0.085 {
                                    lastCommentHapticTime = now
                                    iOSHaptics.selection()
                                }
                            }
                        }
                    },
                    onSeek: { fraction in
                        iOSHaptics.soft()
                        audio.seek(fraction: fraction)
                    }
                )

                HStack {
                    Text(formatDuration(currentPos))
                    Spacer()
                    Text("-\(formatDuration(max(duration - currentPos, 0)))")
                }
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.white.opacity(0.55))
            }
        }
    }
}

private struct QueueRowItem: Identifiable {
    let id: String
    let index: Int
    let track: SCTrack

    static func build(from tracks: [SCTrack]) -> [QueueRowItem] {
        var counts: [Int: Int] = [:]
        return tracks.enumerated().map { idx, track in
            let n = counts[track.id, default: 0]
            counts[track.id] = n + 1
            return QueueRowItem(id: "\(track.id)#\(n)", index: idx, track: track)
        }
    }
}

struct iOSQueueSheet: View {
    let controller: AppController
    let nav: iOSNavCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.editMode) private var editMode

    private var isEditing: Bool {
        editMode?.wrappedValue.isEditing == true
    }

    var body: some View {
        let audio = controller.audio
        let upNextItems = QueueRowItem.build(from: audio.queue.userUpNext)
        let contextItems = QueueRowItem.build(from: Array(audio.queue.contextQueue.prefix(60)))
        let autoplayItems = QueueRowItem.build(from: audio.queue.autoplayQueue)

        NavigationStack {
            ZStack {
                iOSQueueBackdrop(artworkURL: audio.currentTrack?.resolvedArtworkURL(size: .large))

                List {
                    if let current = audio.currentTrack {
                        HStack(spacing: 12) {
                            iOSArtworkThumb(url: current.resolvedArtworkURL(size: .small), size: 50, cornerRadius: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(current.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                Text(current.artistName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button {
                                iOSHaptics.light()
                                audio.togglePlayPause()
                            } label: {
                                Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                                    .font(.body.weight(.semibold))
                                    .frame(width: 24, height: 24)
                            }
                            .iOSGlassCircleButton(prominent: false)
                            .frame(minWidth: 44, minHeight: 44)
                        }
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .moveDisabled(true)
                        .deleteDisabled(true)
                    }

                    // Shuffle · Repeat · Autoplay controls
                    HStack(spacing: 10) {
                        queueToggleButton(
                            title: "Shuffle",
                            systemImage: "shuffle",
                            isActive: audio.queue.shuffle
                        ) {
                            iOSHaptics.soft()
                            audio.toggleShuffle()
                        }

                        queueToggleButton(
                            title: repeatTitle(audio.queue.repeatMode),
                            systemImage: audio.queue.repeatMode == .one ? "repeat.1" : "repeat",
                            isActive: audio.queue.repeatMode != .none
                        ) {
                            iOSHaptics.soft()
                            audio.cycleRepeat()
                        }

                        queueToggleButton(
                            title: "Autoplay",
                            systemImage: "infinity",
                            isActive: audio.queue.autoplayEnabled
                        ) {
                            iOSHaptics.soft()
                            audio.setAutoplayEnabled(!audio.queue.autoplayEnabled)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 14, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
                    .moveDisabled(true)
                    .deleteDisabled(true)

                    if !upNextItems.isEmpty {
                        Section {
                            ForEach(upNextItems) { item in
                                queueRow(item.track) {
                                    audio.playQueued(.init(section: .userUpNext, index: item.index))
                                }
                            }
                            .onMove { source, dest in
                                iOSHaptics.soft()
                                audio.moveUserUpNext(fromOffsets: source, toOffset: dest)
                            }
                            .onDelete { offsets in
                                audio.removeUserUpNext(at: offsets)
                            }
                        } header: {
                            iOSSectionHeader(title: "Next in Queue")
                        }
                    }

                    if !contextItems.isEmpty {
                        Section {
                            ForEach(contextItems) { item in
                                queueRow(item.track) {
                                    audio.playQueued(.init(section: .context, index: item.index))
                                }
                            }
                            .onMove { source, dest in
                                iOSHaptics.soft()
                                audio.moveQueued(in: .context, fromOffsets: source, toOffset: dest)
                            }
                            .onDelete { offsets in
                                audio.removeFromContext(at: offsets)
                            }
                        } header: {
                            iOSSectionHeader(
                                title: audio.queue.contextTitle ?? "Up Next",
                                actionTitle: audio.queue.upcomingCount > 0 ? "Clear" : nil,
                                onAction: audio.queue.upcomingCount > 0 ? { audio.clearUpcoming() } : nil
                            )
                        }
                    }

                    if !autoplayItems.isEmpty {
                        Section {
                            ForEach(autoplayItems) { item in
                                queueRow(item.track) {
                                    audio.playQueued(.init(section: .autoplay, index: item.index))
                                }
                            }
                            .onMove { source, dest in
                                iOSHaptics.soft()
                                audio.moveQueued(in: .autoplay, fromOffsets: source, toOffset: dest)
                            }
                            .onDelete { offsets in
                                let slots = Set(offsets.map { PlaybackQueue.Slot(section: .autoplay, index: $0) })
                                audio.removeQueued(slots)
                            }
                        } header: {
                            iOSSectionHeader(title: "Autoplay")
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Playing Next")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func queueRow(_ track: SCTrack, onPlay: @escaping () -> Void) -> some View {
        if isEditing {
            HStack(spacing: 12) {
                iOSArtworkThumb(url: track.resolvedArtworkURL(size: .small), size: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.subheadline)
                        .lineLimit(1)
                    Text(track.artistName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            .listRowBackground(Color.clear)
            .listRowSeparatorTint(.white.opacity(0.14))
            .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
        } else {
            iOSTrackRow(controller: controller, track: track, nav: nav, onPlay: onPlay)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .listRowBackground(Color.clear)
                .listRowSeparatorTint(.white.opacity(0.14))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
        }
    }

    private func queueToggleButton(
        title: String,
        systemImage: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.subheadline.weight(.semibold))
                Text(title)
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isActive ? Color.white : Color.primary)
            .frame(maxWidth: .infinity)
        }
        .iOSGlassPillButton(prominent: isActive)
    }

    private func repeatTitle(_ mode: PlaybackRepeatMode) -> String {
        switch mode {
        case .none: "Repeat"
        case .all: "Repeat All"
        case .one: "Repeat One"
        }
    }
}

/// Reuses the already-cached blurred folds cover backdrop behind the Playing Next queue sheet
/// (0 ms on open, 0% steady-state CPU), with a dark readability wash for crisp track rows.
private struct iOSQueueBackdrop: View, Equatable {
    let artworkURL: URL?

    @State private var rendered: iOSFoldBackdropRenderer.Rendered?
    @State private var renderedKey: String?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.artworkURL == rhs.artworkURL
    }

    private struct LoadTrigger: Equatable {
        let url: URL?
        let recoveryGeneration: Int
    }

    var body: some View {
        let tracker = ShaderLifecycleTracker.shared
        let urlKey = artworkURL?.absoluteString
        let syncCached: iOSFoldBackdropRenderer.Rendered? = {
            if let rendered, renderedKey == urlKey { return rendered }
            if let urlKey, let hit = iOSFoldBackdropRenderer.shared.cachedFallback(for: urlKey) {
                return hit
            }
            return rendered
        }()
        let activeKey = (syncCached != nil ? (urlKey ?? renderedKey) : nil)
        let luma = syncCached?.meanLuma ?? 0.35

        GeometryReader { geo in
            ZStack {
                Color(white: 0.08)

                if let display = syncCached, let key = activeKey {
                    Image(uiImage: display.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(1.12)
                        .clipped()
                        .id(key)
                        .transition(.opacity)
                } else if let url = artworkURL {
                    LazyImage(url: url) { state in
                        if let image = state.image {
                            image
                                .resizable()
                                .scaledToFill()
                                .frame(width: 48, height: 96)
                                .clipped()
                                .blur(radius: 8)
                                .saturation(1.25)
                                .drawingGroup(opaque: true)
                                .scaleEffect(x: max(geo.size.width, 1) / 48, y: max(geo.size.height, 1) / 96)
                        }
                    }
                    .transition(.opacity)
                }

                // Soft dark wash so track titles, subtitles, and separators stay crisp over bright covers.
                LinearGradient(
                    colors: [
                        Color.black.opacity(0.36 + 0.22 * luma),
                        Color.black.opacity(0.48 + 0.22 * luma),
                        Color.black.opacity(0.58 + 0.18 * luma),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .animation(.easeInOut(duration: 0.4), value: activeKey)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .task(id: LoadTrigger(url: artworkURL, recoveryGeneration: tracker.recoveryGeneration)) {
            guard let url = artworkURL else {
                rendered = nil
                renderedKey = nil
                return
            }
            let key = url.absoluteString
            if let hit = iOSFoldBackdropRenderer.shared.cachedFallback(for: key) {
                rendered = hit
                renderedKey = key
                ShaderLifecycleTracker.shared.markReady()
                return
            }
            guard ShaderLifecycleTracker.isGPUAllowed else {
                ShaderLifecycleTracker.shared.markDeferredInBackground(reason: "queue-bg")
                return
            }
            let sourceImage: UIImage?
            if let cached = ImagePipeline.shared.cache.cachedImage(for: ImageRequest(url: url))?.image {
                sourceImage = cached
            } else {
                sourceImage = try? await ImagePipeline.shared.image(for: url)
            }
            guard !Task.isCancelled, let sourceImage else { return }
            let result = await Task.detached(priority: .userInitiated) {
                iOSFoldBackdropRenderer.shared.render(
                    from: sourceImage,
                    cacheKey: "\(key)#prewarm",
                    urlKey: key,
                    aspectRatio: iOSFoldBackdropRenderer.defaultPrewarmAspect,
                    normalizedCoverRect: iOSFoldBackdropRenderer.defaultPrewarmCoverRect,
                    normalizedCoverRadius: iOSFoldBackdropRenderer.defaultPrewarmCoverRadius
                )
            }.value
            guard !Task.isCancelled, let result else { return }
            rendered = result
            renderedKey = key
        }
    }
}
