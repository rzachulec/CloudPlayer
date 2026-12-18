import AppKit
import NukeUI
import SwiftUI

private enum TrackDetailPane: String, CaseIterable, Identifiable {
    case comments = "Comments"
    case related = "Related Tracks"
    var id: Self { self }
}

private enum CommentSort: String, CaseIterable, Identifiable {
    case newest = "Newest"
    case trackTime = "Track Time"
    var id: Self { self }
}

/// Native Track Detail screen:
/// - Full-viewport blurred artwork hero with large interactive Canvas waveform and timed waveform comments
/// - Smoothly scrolls down into About, Comments (with Newest / Track Time sort), and Related Tracks.
struct TrackDetailView: View {
    let track: SCTrack
    @Bindable var app: AppController

    @State private var comments: [SCComment]
    @State private var related: [SCTrack] = []
    @State private var isLoadingComments = false
    @State private var isLoadingRelated = false
    @State private var hasLoadedRelated = false
    @State private var narrowPane: TrackDetailPane = .comments
    @State private var commentSort: CommentSort = .newest
    @State private var descriptionExpanded = false

    init(track: SCTrack, app: AppController) {
        self.track = track
        self.app = app
        self._comments = State(initialValue: app.cachedComments(for: track.id) ?? [])
    }

    private var isCurrent: Bool { app.audio.currentTrack?.id == track.id }
    private var isPlayingThis: Bool { isCurrent && app.audio.isPlaying }
    private var isLiked: Bool { app.library.isLiked(track.id) }

    private var sortedComments: [SCComment] {
        switch commentSort {
        case .newest:
            comments
        case .trackTime:
            comments.sorted { ($0.timestamp ?? Int.max) < ($1.timestamp ?? Int.max) }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width >= 780

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    heroCard(containerWidth: geo.size.width)

                    if isWide {
                        HStack(alignment: .top, spacing: 24) {
                            VStack(alignment: .leading, spacing: 18) {
                                aboutSection
                                commentsSection
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            relatedSection
                                .frame(width: min(max(geo.size.width * 0.38, 300), 420), alignment: .leading)
                        }
                    } else {
                        aboutSection
                        LiquidSegmentedPicker(
                            options: TrackDetailPane.allCases,
                            selection: $narrowPane,
                            title: \.rawValue
                        )

                        switch narrowPane {
                        case .comments: commentsSection
                        case .related: relatedSection
                        }
                    }
                }
                .padding(.horizontal, 22)
                .padding(.top, 14)
                .padding(.bottom, 96)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: track.id) {
            await loadComments()
        }
    }

    // MARK: - Blurred Hero + Waveform Comments

    private func heroCard(containerWidth: CGFloat) -> some View {
        let duration = isCurrent && app.audio.duration > 0 ? app.audio.duration : track.durationSeconds
        let isCompact = containerWidth < 640
        let artSize = min(max(containerWidth * 0.22, 132), 220)

        return VStack(alignment: .leading, spacing: isCompact ? 14 : 18) {
            HStack(alignment: .center, spacing: isCompact ? 16 : 22) {
                Button {
                    app.enterFocusMode(track: track, zoomFromCover: true)
                } label: {
                    CachedArtwork(
                        url: track.resolvedArtworkURL(size: .large),
                        size: artSize,
                        cornerRadius: isCompact ? 12 : 14
                    )
                    .shadow(color: .black.opacity(0.42), radius: 18, y: 8)
                }
                .buttonStyle(.plain)
                .help("Enter Focus Mode")

                VStack(alignment: .leading, spacing: isCompact ? 6 : 8) {
                    HStack(spacing: 6) {
                        if let genre = track.genre, !genre.isEmpty {
                            HashtagButton(tag: genre, style: .banner) { tag in
                                app.router.search(tag)
                            }
                        }
                        if track.isPreviewOnly {
                            Text("Go+ Preview")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.bannerInk.opacity(0.92))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(.orange.opacity(0.45), in: Capsule())
                        }
                    }

                    Text(track.title)
                        .font(.system(size: isCompact ? 20 : 25, weight: .bold))
                        .foregroundStyle(.bannerInk)
                        .lineLimit(2)

                    Button {
                        if let user = track.user {
                            app.router.navigate(to: .user(user))
                        }
                    } label: {
                        Text(track.artistName)
                            .font(.system(size: isCompact ? 13.5 : 15, weight: .medium))
                            .foregroundStyle(.bannerInk.opacity(0.84))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 14) {
                        if let plays = track.playbackCount {
                            Label(formatCompactCount(plays), systemImage: "play.fill")
                        }
                        if let likes = track.likesCount {
                            Label(formatCompactCount(likes), systemImage: "heart.fill")
                        }
                        if let reposts = track.repostsCount {
                            Label(formatCompactCount(reposts), systemImage: "arrow.2.squarepath")
                        }
                        Label(formatTime(duration), systemImage: "clock")
                        if let uploaded = track.relativeUploadDate {
                            Label(uploaded, systemImage: "calendar")
                                .help(track.formattedUploadDate.map { "Uploaded \($0)" } ?? "")
                        }
                    }
                    .font(.system(size: isCompact ? 11 : 12).monospacedDigit())
                    .foregroundStyle(.bannerInk.opacity(0.76))

                    let isTightButtons = containerWidth < 740
                    HStack(spacing: 8) {
                        Button {
                            app.audio.play(track: track, inContext: [track] + related, contextTitle: track.title)
                        } label: {
                            Label(isPlayingThis ? "Pause" : "Play", systemImage: isPlayingThis ? "pause.fill" : "play.fill")
                        }
                        .liquidGlassButton(prominent: true)
                        .controlSize(isCompact ? .regular : .large)

                        Button {
                            app.toggleLike(track)
                        } label: {
                            Label(isLiked ? "Liked" : "Like", systemImage: isLiked ? "heart.fill" : "heart")
                        }
                        .liquidGlassButton()
                        .controlSize(isCompact ? .regular : .large)
                        .tint(isLiked ? .accentColor : .bannerInk)

                        AddToPlaylistButton(tracks: [track], app: app)
                            .liquidGlassButton()
                            .controlSize(isCompact ? .regular : .large)
                            .tint(.bannerInk)

                        TrackDownloadActionButton(
                            track: track,
                            app: app,
                            compact: isTightButtons,
                            controlSize: isCompact ? .regular : .large
                        )
                        .tint(app.downloads.isTrackDownloaded(track.id) ? .accentColor : .bannerInk)

                        if let url = track.permalinkURL {
                            NativeShareButton(url: url, iconOnly: isTightButtons)
                                .liquidGlassButton()
                                .controlSize(isCompact ? .regular : .large)
                                .tint(.bannerInk)
                        }
                    }
                    .padding(.top, 4)
                }
                Spacer(minLength: 0)
            }

            // Interactive waveform + timed avatar comment pins (isolated so playback ticks
            // don't re-evaluate the hero blur, buttons, or below-the-fold lists).
            TrackDetailWaveformSection(
                track: track,
                app: app,
                comments: comments,
                related: related,
                fallbackDuration: duration,
                isCompact: isCompact
            )
        }
        .padding(isCompact ? 18 : 24)
        .transaction(value: track.id) { $0.animation = nil }
        .background {
            LazyImage(url: track.resolvedArtworkURL(size: .large)) { state in
                if let image = state.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color.accentColor.opacity(0.28)
                }
            }
            .blur(radius: 48)
            .scaleEffect(1.25)
            .overlay(BannerWash(top: 0.32, bottom: 0.62))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.bannerInk.opacity(0.10), lineWidth: 0.5)
        )
    }

    // MARK: - Below-the-Fold Sections

    @ViewBuilder
    private var aboutSection: some View {
        if let desc = track.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                Text("About")
                    .font(.system(size: 14, weight: .semibold))
                Text(desc)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(descriptionExpanded ? nil : 3)
                    .textSelection(.enabled)
                if desc.count > 160 {
                    Button(descriptionExpanded ? "Show less" : "Show more") {
                        withAnimation(.easeOut(duration: 0.16)) { descriptionExpanded.toggle() }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11.5))
                }
            }
        }
    }

    private var commentsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Comments")
                    .font(.system(size: 16, weight: .bold))
                if let count = track.commentCount, count > 0 {
                    Text("\(count)")
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(.quaternary.opacity(0.7), in: Capsule())
                }
                Spacer()
                if comments.count > 1 {
                    LiquidSegmentedPicker(
                        options: CommentSort.allCases,
                        selection: $commentSort,
                        title: \.rawValue,
                        compact: true
                    )
                }
            }

            if isLoadingComments && comments.isEmpty {
                LazyVStack(spacing: 8) {
                    ForEach(0..<5, id: \.self) { _ in TrackRowSkeleton() }
                }
            } else if comments.isEmpty {
                Text("No comments yet.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(sortedComments) { comment in
                        commentRow(comment)
                    }
                }
            }
        }
    }

    private var relatedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Related Tracks")
                .font(.system(size: 16, weight: .bold))
            if (isLoadingRelated || !hasLoadedRelated) && related.isEmpty {
                LazyVStack(spacing: 4) {
                    ForEach(0..<6, id: \.self) { _ in TrackRowSkeleton() }
                }
            } else if related.isEmpty {
                Text("No related tracks found.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 12)
            } else {
                LazyVStack(spacing: 2) {
                    ForEach(related) { rel in
                        NativeTrackRow(
                            track: rel,
                            app: app,
                            mode: .compact,
                            onPlay: {
                                app.audio.play(track: rel, inContext: related, contextTitle: "Related to \(track.title)")
                            },
                            onArtistTap: { user in
                                app.router.navigate(to: .user(user))
                            }
                        )
                    }
                }
            }
        }
        .onAppear {
            guard !hasLoadedRelated && !isLoadingRelated else { return }
            Task { await loadRelatedTracks() }
        }
    }

    private func commentRow(_ comment: SCComment) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Button {
                if let u = comment.user { app.router.navigate(to: .user(u)) }
            } label: {
                LazyImage(url: comment.user?.avatarURL(size: .small)) { state in
                    if let image = state.image {
                        image.resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Circle().fill(.quaternary)
                    }
                }
                .frame(width: 30, height: 30)
                .clipShape(Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Button {
                        if let u = comment.user { app.router.navigate(to: .user(u)) }
                    } label: {
                        Text(comment.user?.displayName ?? "Listener")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .buttonStyle(.plain)

                    if let secs = comment.timestampSeconds {
                        Button("at \(formatTime(secs))") {
                            if !isCurrent {
                                app.audio.play(track: track, inContext: [track] + related, contextTitle: track.title)
                            }
                            app.audio.seek(seconds: secs)
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11).monospacedDigit())
                    }
                }
                Text(comment.body)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.primary.opacity(0.9))
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 3)
    }

    private func loadComments() async {
        if let cached = app.cachedComments(for: track.id) {
            comments = cached
            app.prefetchAdjacentTracks()
            return
        }
        isLoadingComments = true
        defer { isLoadingComments = false }
        comments = await app.loadComments(for: track)
        app.prefetchAdjacentTracks()
    }

    private func loadRelatedTracks() async {
        isLoadingRelated = true
        defer {
            isLoadingRelated = false
            hasLoadedRelated = true
        }
        if let fetched = try? await app.api.fetchRelatedTracks(trackID: track.id, limit: 15) {
            related = fetched
        }
    }
}

// MARK: - Isolated Waveform + Timed Comments Section

/// The only subview in `TrackDetailView` that observes `app.audio.position`, and only while the
/// hosting window is visible and this track is currently playing.
private struct TrackDetailWaveformSection: View {
    let track: SCTrack
    let app: AppController
    let comments: [SCComment]
    let related: [SCTrack]
    let fallbackDuration: Double
    let isCompact: Bool

    @Environment(\.isLivePlaybackVisible) private var isLiveVisible

    private var isCurrent: Bool { app.audio.currentTrack?.id == track.id }
    private var isPlayingThis: Bool { isCurrent && app.audio.isPlaying }

    var body: some View {
        let currentPos = isCurrent ? (isLiveVisible ? app.audio.position : app.audio.livePosition) : 0
        let progress = isCurrent && app.audio.duration > 0 ? currentPos / app.audio.duration : 0

        VStack(alignment: .leading, spacing: 0) {
            WaveformView(
                url: track.waveformURL,
                progress: progress,
                isActive: isCurrent,
                height: isCompact ? 56 : 72
            ) { fraction in
                if isCurrent {
                    app.audio.seek(fraction: fraction)
                } else {
                    // Play from where the waveform was clicked.
                    app.audio.play(track: track, inContext: [track] + related, contextTitle: track.title)
                    app.audio.seek(fraction: fraction)
                }
            }

            WaveformCommentsStrip(
                comments: comments,
                duration: track.durationSeconds > 0 ? track.durationSeconds : fallbackDuration,
                currentTime: isCurrent ? currentPos : nil,
                isPlaying: isPlayingThis,
                onSelectTimestamp: { secs in
                    if !isCurrent {
                        app.audio.play(track: track, inContext: [track] + related, contextTitle: track.title)
                    }
                    app.audio.seek(seconds: secs)
                },
                onSelectUser: { user in
                    app.router.navigate(to: .user(user))
                }
            )
        }
    }
}

// MARK: - Timed Waveform Comments Strip

struct PinnedWaveformComment: Identifiable, Equatable {
    let comment: SCComment
    let fraction: Double
    var id: Int { comment.id }
}

enum WaveformCommentPins {
    /// Buckets timed comments into evenly spaced slots so avatars never pile on top of each other.
    static func bucket(comments: [SCComment], duration: Double, slots: Int = 34) -> [PinnedWaveformComment] {
        guard duration > 0, slots > 0 else { return [] }
        var buckets: [Int: PinnedWaveformComment] = [:]
        for c in comments {
            guard let secs = c.timestampSeconds, secs >= 0, secs <= duration else { continue }
            let frac = min(max(secs / duration, 0), 1)
            let slot = min(Int(frac * Double(slots)), slots - 1)
            if buckets[slot] == nil {
                buckets[slot] = PinnedWaveformComment(comment: c, fraction: frac)
            }
        }
        return buckets.values.sorted { $0.fraction < $1.fraction }
    }

    static func activeComment(
        in pins: [PinnedWaveformComment],
        hoveredID: Int?,
        currentTime: Double?,
        isPlaying: Bool
    ) -> PinnedWaveformComment? {
        if let hoveredID, let match = pins.first(where: { $0.id == hoveredID }) {
            return match
        }
        guard isPlaying, let t = currentTime else { return nil }
        return pins.min(by: {
            abs(($0.comment.timestampSeconds ?? -999) - t) < abs(($1.comment.timestampSeconds ?? -999) - t)
        }).flatMap { nearest in
            guard let ts = nearest.comment.timestampSeconds, abs(ts - t) <= 2.5 else { return nil }
            return nearest
        }
    }
}

/// Renders SoundCloud's signature timed comment avatars pinned along the waveform,
/// plus a live pop-up comment bubble on hover or as playback crosses a comment's timestamp.
private struct WaveformCommentsStrip: View {
    let comments: [SCComment]
    let duration: Double
    let currentTime: Double?
    let isPlaying: Bool
    var onSelectTimestamp: (Double) -> Void
    var onSelectUser: (SCUser) -> Void

    @State private var pinnedComments: [PinnedWaveformComment]
    @State private var hoveredCommentID: Int?
    @State private var pillWidth: CGFloat = 220

    init(
        comments: [SCComment],
        duration: Double,
        currentTime: Double?,
        isPlaying: Bool,
        onSelectTimestamp: @escaping (Double) -> Void,
        onSelectUser: @escaping (SCUser) -> Void
    ) {
        self.comments = comments
        self.duration = duration
        self.currentTime = currentTime
        self.isPlaying = isPlaying
        self.onSelectTimestamp = onSelectTimestamp
        self.onSelectUser = onSelectUser
        self._pinnedComments = State(initialValue: WaveformCommentPins.bucket(comments: comments, duration: duration))
    }

    var body: some View {
        let pins = pinnedComments
        let active = WaveformCommentPins.activeComment(
            in: pins,
            hoveredID: hoveredCommentID,
            currentTime: currentTime,
            isPlaying: isPlaying
        )
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let w = max(geo.size.width - 20, 1)
                ZStack(alignment: .leading) {
                    ForEach(pins) { pin in
                        let isHighlighted = active?.id == pin.id
                        Button {
                            if let secs = pin.comment.timestampSeconds {
                                onSelectTimestamp(secs)
                            }
                        } label: {
                            LazyImage(url: pin.comment.user?.avatarURL(size: .small)) { state in
                                if let image = state.image {
                                    image.resizable().aspectRatio(contentMode: .fill)
                                } else {
                                    Circle().fill(.white.opacity(0.25))
                                }
                            }
                            .frame(width: isHighlighted ? 22 : 18, height: isHighlighted ? 22 : 18)
                            .clipShape(Circle())
                            .overlay(
                                Circle().strokeBorder(
                                    isHighlighted ? Color.accentColor : Color.white.opacity(0.55),
                                    lineWidth: isHighlighted ? 1.5 : 0.8
                                )
                            )
                            .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                        }
                        .buttonStyle(.plain)
                        .offset(x: pin.fraction * w)
                        .transaction { $0.animation = nil }
                        .zIndex(isHighlighted ? 5 : 1)
                        .onHover { over in
                            withAnimation(.easeOut(duration: 0.14)) {
                                if over {
                                    hoveredCommentID = pin.id
                                } else if hoveredCommentID == pin.id {
                                    hoveredCommentID = nil
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
            .frame(height: 24)
            .padding(.top, 5)

            // Live comment bubble centered under its active avatar pin (clamped to container width)
            GeometryReader { geo in
                let totalW = geo.size.width
                let trackW = max(totalW - 20, 1)
                ZStack(alignment: .leading) {
                    if let active {
                        let pinCenterX = active.fraction * trackW + 10
                        let clampedX = min(max(pinCenterX - pillWidth / 2, 0), max(totalW - pillWidth, 0))

                        HStack(spacing: 8) {
                            Button {
                                if let u = active.comment.user { onSelectUser(u) }
                            } label: {
                                Text(active.comment.user?.displayName ?? "Listener")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)

                            Text(active.comment.body)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.white.opacity(0.88))
                                .lineLimit(1)

                            if let secs = active.comment.timestampSeconds {
                                Text(formatTime(secs))
                                    .font(.system(size: 10.5).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.55))
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.38), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                        .frame(maxWidth: min(totalW, 440))
                        .fixedSize(horizontal: true, vertical: false)
                        .background(
                            GeometryReader { pillGeo in
                                Color.clear
                                    .onAppear {
                                        if abs(pillGeo.size.width - pillWidth) > 2 {
                                            pillWidth = pillGeo.size.width
                                        }
                                    }
                                    .onChange(of: pillGeo.size.width) { _, newW in
                                        if abs(newW - pillWidth) > 2 {
                                            pillWidth = newW
                                        }
                                    }
                            }
                        )
                        .offset(x: clampedX)
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .animation(.easeOut(duration: 0.2), value: active?.id)
            }
            .frame(height: 28)
        }
        .onChange(of: comments) { _, newComments in
            pinnedComments = WaveformCommentPins.bucket(comments: newComments, duration: duration)
        }
        .onChange(of: duration) { _, newDuration in
            pinnedComments = WaveformCommentPins.bucket(comments: comments, duration: newDuration)
        }
    }
}

#if DEBUG
/// Comments and related tracks load from the account, so the canvas shows them loading.
#Preview("Track", traits: .fixedLayout(width: 960, height: 720)) {
    @Previewable @State var app = AppController.preview()
    TrackDetailView(track: PreviewData.track, app: app)
}

#Preview("Comments on the waveform") {
    WaveformCommentsStrip(
        comments: PreviewData.comments,
        duration: PreviewData.track.durationSeconds,
        currentTime: 95,
        isPlaying: true,
        onSelectTimestamp: { _ in },
        onSelectUser: { _ in }
    )
    .padding(20)
    .frame(width: 720)
}
#endif
