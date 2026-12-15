import NukeUI
import SwiftUI
import UIKit

struct iOSNowPlayingSheet: View {
    let controller: AppController
    let nav: iOSNavCoordinator

    @State private var showQueue = false
    @State private var showAddToPlaylist = false
    @State private var artworkDragOffset: CGFloat = 0
    @State private var comments: [SCComment] = []
    @State private var timedComments: [SCComment] = []
    @State private var expandWaveform = false

    var body: some View {
        let audio = controller.audio
        Group {
            if let track = audio.currentTrack {
                content(track: track, audio: audio)
            } else {
                ContentUnavailableView("Nothing Playing", systemImage: "music.note")
                    .foregroundStyle(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            iOSNowPlayingBackdrop(artworkURL: audio.currentTrack?.resolvedArtworkURL(size: .large))
        }
        .sheet(isPresented: $showQueue) {
            iOSQueueSheet(controller: controller, nav: nav)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = audio.currentTrack {
                iOSAddToPlaylistSheet(controller: controller, track: track)
            }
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

    private func content(track: SCTrack, audio: AudioEngine) -> some View {
        let isLiked = controller.library.isLiked(track.id)
        let dlState = controller.downloads.state(forTrackID: track.id)

        return VStack(spacing: 0) {
            if let ctx = audio.queue.contextTitle, !ctx.isEmpty {
                Text(ctx)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                    .padding(.top, 18)
            } else {
                Spacer().frame(height: 18)
            }

            Spacer(minLength: 14)

            // Artwork
            LazyImage(url: track.resolvedArtworkURL(size: .large)) { state in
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
            .frame(maxWidth: 330, maxHeight: 330)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(audio.isPlaying ? 0.42 : 0.24), radius: audio.isPlaying ? 26 : 14, y: 12)
            .scaleEffect(audio.isPlaying ? 1.0 : 0.86)
            .animation(.spring(response: 0.42, dampingFraction: 0.78), value: audio.isPlaying)
            .offset(x: artworkDragOffset * 0.45)
            .gesture(
                DragGesture(minimumDistance: 30)
                    .onChanged { value in
                        if abs(value.translation.width) > abs(value.translation.height) {
                            artworkDragOffset = value.translation.width
                        }
                    }
                    .onEnded { value in
                        let dx = value.translation.width
                        withAnimation(.spring(duration: 0.25)) { artworkDragOffset = 0 }
                        if dx < -65 {
                            iOSHaptics.medium()
                            audio.next()
                        } else if dx > 65 {
                            iOSHaptics.medium()
                            audio.previous()
                        }
                    }
            )

            Spacer(minLength: 22)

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

            // Isolated scrubber + live timed comment subview so playback ticks don't re-render the rest of Now Playing
            iOSNowPlayingScrubberSection(
                audio: audio,
                track: track,
                comments: comments,
                timedComments: timedComments,
                expandWaveform: expandWaveform,
                onOpenComments: { nav.openTrackDetail(track) }
            )
            .padding(.top, 18)

            // Transport Controls
            HStack(spacing: 52) {
                Button {
                    iOSHaptics.light()
                    audio.previous()
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)

                Button {
                    iOSHaptics.medium()
                    audio.togglePlayPause()
                } label: {
                    Group {
                        if audio.isBuffering {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(1.3)
                                .frame(width: 52, height: 52)
                        } else {
                            Image(systemName: audio.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 46, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 52, height: 52)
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
                        .font(.system(size: 32, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 20)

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
            .padding(.top, 22)

            if let error = audio.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .padding(.top, 6)
            }

            Spacer(minLength: 10)
        }
        .padding(.horizontal, 24)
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

private struct iOSNowPlayingBackdrop: View, Equatable {
    let artworkURL: URL?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color(white: 0.08)

                if let url = artworkURL {
                    LazyImage(url: url) { state in
                        if let image = state.image {
                            image
                                .resizable()
                                .scaledToFill()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        }
                    }
                    .blur(radius: 75)
                    .saturation(1.35)
                    .scaleEffect(1.25)
                    .opacity(0.65)
                    .animation(.easeInOut(duration: 0.6), value: artworkURL)
                }

                LinearGradient(
                    colors: [
                        Color.black.opacity(0.28),
                        Color.black.opacity(0.45),
                        Color.black.opacity(0.68),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .drawingGroup()
        }
        .ignoresSafeArea()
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
            VStack(spacing: 6) {
                WaveformView(
                    url: track.waveformURL,
                    progress: progress,
                    isActive: true,
                    height: expandWaveform ? 92 : 46,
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
                .animation(.easeInOut(duration: 0.25), value: currentComment?.id)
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
            .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
        } else {
            iOSTrackRow(controller: controller, track: track, nav: nav, onPlay: onPlay)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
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
