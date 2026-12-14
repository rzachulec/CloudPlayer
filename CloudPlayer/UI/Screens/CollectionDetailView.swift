import NukeUI
import SwiftUI

/// Native Playlist / Album / Station detail screen with blurred artwork hero banner,
/// clickable creator, total runtime, native ShareLink, and numbered tracklist.
struct CollectionDetailView: View {
    let playlist: SCPlaylist
    @Bindable var app: AppController

    @State private var tracks: [SCTrack] = []
    /// Which playlist `tracks` belongs to (the view is reused when navigating between playlists).
    @State private var tracksOwnerID: String?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var descriptionExpanded = false
    /// Shared by every album / playlist / station page, like the Likes view mode.
    @AppStorage("cp.viewMode.collection") private var viewModeRaw: String = TrackListDisplayMode.compact.rawValue

    private var viewMode: Binding<TrackListDisplayMode> {
        Binding(
            get: {
                let mode = TrackListDisplayMode(rawValue: viewModeRaw) ?? .compact
                return mode == .tiles ? .compact : mode
            },
            set: { viewModeRaw = $0.rawValue }
        )
    }

    /// The route's playlist with this session's edits (title, privacy, tracks) applied.
    private var shown: SCPlaylist { app.playlists.current(playlist) }

    private var isEditable: Bool { shown.isEditable(by: app.currentUser?.id) }

    /// Someone else's playlist / album, or a station: can be liked into the library.
    private var isLikeable: Bool {
        guard let me = app.currentUser?.id else { return false }
        return shown.user?.id != me
    }

    private var totalDurationSeconds: Double {
        if !tracks.isEmpty {
            return tracks.reduce(0) { $0 + $1.durationSeconds }
        }
        return Double(shown.duration ?? 0) / 1000.0
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                heroCard
                trackList
            }
            .padding(.horizontal, 22)
            .padding(.top, 14)
            .padding(.bottom, 96)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: "\(playlist.stableID)|\(app.playlists.trackRevision(of: playlist))") {
            await loadTracks()
        }
    }

    private var heroCard: some View {
        HStack(alignment: .bottom, spacing: 22) {
            CachedArtwork(url: playlist.resolvedArtworkURL(size: .large), size: 186, cornerRadius: 13)
                .shadow(color: .black.opacity(0.40), radius: 18, y: 7)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    if shown.isPrivate {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.bannerInk.opacity(0.9))
                            .help("Private")
                    }
                    Text(playlist.isAlbum == true ? "ALBUM" : "PLAYLIST")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(.bannerInk.opacity(0.9))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(.bannerInk.opacity(0.16), in: Capsule())

                    if let genre = playlist.genre, !genre.isEmpty {
                        HashtagButton(tag: genre, style: .bannerCompact) { tag in
                            app.router.search(tag)
                        }
                    }
                }

                Text(shown.title)
                    .font(.system(size: 27, weight: .bold))
                    .foregroundStyle(.bannerInk)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    if let user = playlist.user {
                        Button {
                            app.router.navigate(to: .user(user))
                        } label: {
                            Text(user.displayName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.bannerInk.opacity(0.92))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .buttonStyle(.plain)
                        Text("·").foregroundStyle(.bannerInk.opacity(0.5))
                    }

                    let count = tracks.isEmpty ? (shown.trackCount ?? 0) : tracks.count
                    if count > 0 {
                        Text("\(count) tracks")
                    }
                    if totalDurationSeconds > 0 {
                        Text("· \(formatTotalRuntime(totalDurationSeconds))")
                    }
                }
                .font(.system(size: 12.5))
                .foregroundStyle(.bannerInk.opacity(0.76))

                if let desc = shown.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                    Text(desc)
                        .font(.system(size: 12))
                        .foregroundStyle(.bannerInk.opacity(0.75))
                        .lineLimit(descriptionExpanded ? nil : 2)
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.15)) { descriptionExpanded.toggle() }
                        }
                }

                // Play / Shuffle drop to icons when the row doesn't fit (like the Likes header).
                // The window's minimum width keeps the icon row on one line.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { playButtons(compact: false); moreButtons(compact: false) }
                    HStack(spacing: 10) { playButtons(compact: true); moreButtons(compact: true) }
                }
                .padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .background {
            LazyImage(url: playlist.resolvedArtworkURL(size: .large)) { state in
                if let image = state.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else {
                    Color.accentColor.opacity(0.28)
                }
            }
            .blur(radius: 44)
            .scaleEffect(1.25)
            .overlay(BannerWash(top: 0.32, bottom: 0.68))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.bannerInk.opacity(0.10), lineWidth: 0.5)
        )
    }

    @ViewBuilder
    private func playButtons(compact: Bool) -> some View {
        Button {
            if let first = tracks.first {
                app.audio.play(track: first, inContext: tracks, contextTitle: shown.title)
            }
        } label: {
            Label("Play", systemImage: "play.fill")
                .iconOnly(compact)
        }
        .liquidGlassButton(prominent: true)
        .help("Play")
        .controlSize(.large)
        .disabled(tracks.isEmpty)

        Button {
            app.audio.playShuffled(tracks: tracks, contextTitle: shown.title)
        } label: {
            Label("Shuffle", systemImage: "shuffle")
                .iconOnly(compact)
        }
        .liquidGlassButton()
        .help("Shuffle")
        .controlSize(.large)
        .disabled(tracks.isEmpty)
    }

    @ViewBuilder
    private func moreButtons(compact: Bool) -> some View {
        if isLikeable {
            let liked = app.library.isLiked(shown)
            Button {
                app.toggleLike(shown)
            } label: {
                Label(liked ? "Liked" : "Like", systemImage: liked ? "heart.fill" : "heart")
                    .iconOnly(compact)
            }
            .liquidGlassButton()
            .controlSize(.large)
            .help(liked ? "Remove from Library" : "Save to Library")
        }

        if isEditable {
            Button {
                app.playlistEditor = .edit(shown)
            } label: {
                Image(systemName: "pencil")
            }
            .liquidGlassButton()
            .controlSize(.large)
            .help("Edit Playlist")
        }

        AddToPlaylistButton(tracks: tracks, app: app, title: "Add All to Playlist", label: compact ? nil : "Add")
            .liquidGlassButton()
            .controlSize(.large)

        PlaylistDownloadActionButton(playlist: shown, tracks: tracks, app: app, compact: compact)

        if let url = shown.permalinkURL {
            NativeShareButton(url: url, iconOnly: compact)
                .liquidGlassButton()
                .controlSize(.large)
        }

        LiquidIconPicker(
            options: [.compact, .waveform],
            selection: viewMode,
            symbol: \.symbol,
            label: \.label
        )
    }

    @ViewBuilder
    private var trackList: some View {
        if isLoading && tracks.isEmpty {
            LazyVStack(spacing: 4) {
                ForEach(0..<10, id: \.self) { _ in TrackRowSkeleton() }
            }
        } else if let errorMessage, tracks.isEmpty {
            VStack(spacing: 10) {
                Text(errorMessage).font(.system(size: 13)).foregroundStyle(.secondary)
                Button("Retry") { Task { await loadTracks() } }.liquidGlassButton(prominent: true)
            }
            .frame(maxWidth: .infinity, minHeight: 200)
        } else if tracks.isEmpty && isEditable {
            Text("This playlist is empty. Right-click any track and choose Add to Playlist.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 160)
        } else {
            LazyVStack(spacing: 2) {
                ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                    HStack(spacing: 6) {
                        Text("\(index + 1)")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .frame(width: 24, alignment: .trailing)

                        NativeTrackRow(
                            track: track,
                            app: app,
                            mode: viewMode.wrappedValue,
                            onPlay: {
                                app.audio.play(track: track, inContext: tracks, contextTitle: shown.title)
                            },
                            onArtistTap: { user in
                                app.router.navigate(to: .user(user))
                            },
                            onRemoveFromPlaylist: isEditable ? { remove(track, at: index) } : nil
                        )
                    }
                }
            }
        }
    }

    /// Drops the row at once; the store re-reads the playlist, saves it, and bumps its revision
    /// (which reloads this list). If saving fails, reload to put the row back.
    private func remove(_ track: SCTrack, at index: Int) {
        if tracks.indices.contains(index), tracks[index].id == track.id {
            tracks.remove(at: index)
        }
        app.playlists.remove(track, from: shown) { removed in
            if !removed { Task { await loadTracks() } }
        }
    }

    private func loadTracks() async {
        let playlist = shown
        if tracksOwnerID != playlist.stableID {
            tracks = []
            tracksOwnerID = playlist.stableID
        }
        let initial = playlist.hydratedTracks
        let offline = app.downloads.offlineTracks(for: playlist)
        // After an edit the playlist may hold only a few full tracks plus ID stubs: keep showing the
        // current list until the full one resolves rather than flashing a partial one.
        if !initial.isEmpty, tracks.isEmpty || playlist.missingTrackIDs.isEmpty {
            tracks = initial
        } else if tracks.isEmpty && !offline.isEmpty {
            tracks = offline
        }
        guard playlist.missingTrackIDs.isEmpty == false || initial.isEmpty else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let resolved = try await app.api.resolveTracks(for: playlist)
            tracks = resolved
        } catch {
            if tracks.isEmpty && !offline.isEmpty {
                tracks = offline
            } else if tracks.isEmpty {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func formatTotalRuntime(_ seconds: Double) -> String {
        let mins = Int(seconds / 60)
        if mins >= 60 {
            let h = mins / 60
            let m = mins % 60
            return m > 0 ? "\(h) hr \(m) min" : "\(h) hr"
        }
        return "\(max(mins, 1)) min"
    }
}

#if DEBUG
#Preview(traits: .fixedLayout(width: 960, height: 720)) {
    @Previewable @State var app = AppController.preview()
    CollectionDetailView(playlist: PreviewData.playlist, app: app)
}
#endif
