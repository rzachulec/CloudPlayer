import SwiftUI

/// Native Offline Downloads library screen showing active downloads, downloaded playlists,
/// and downloaded tracks playable completely offline.
struct DownloadsView: View {
    @Bindable var app: AppController

    @State private var filterText = ""
    @State private var confirmClearAll = false

    private let playlistColumns = [GridItem(.adaptive(minimum: 168, maximum: 220), spacing: 18)]

    private var filteredTracks: [DownloadedTrack] {
        let all = app.downloads.sortedDownloadedTracks
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.track.title.lowercased().contains(q)
                || $0.track.artistName.lowercased().contains(q)
                || ($0.track.genre?.lowercased().contains(q) ?? false)
        }
    }

    private var filteredPlaylists: [DownloadedPlaylist] {
        let all = app.downloads.sortedDownloadedPlaylists
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.playlist.title.lowercased().contains(q)
                || ($0.playlist.user?.displayName.lowercased().contains(q) ?? false)
        }
    }

    private var storageSummaryText: String {
        let count = app.downloads.downloadedTracks.count
        let used = ByteCountFormatter.string(fromByteCount: app.downloads.totalBytesUsed, countStyle: .file)
        if let cap = app.downloads.storageLimit.byteCap {
            let capLabel = ByteCountFormatter.string(fromByteCount: cap, countStyle: .file)
            return "\(count) track\(count == 1 ? "" : "s") · \(used) of \(capLabel)"
        }
        return "\(count) track\(count == 1 ? "" : "s") · \(used) used"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header

                if !app.downloads.activeTrackItems.isEmpty {
                    activeSection
                }

                if app.downloads.downloadedTracks.isEmpty && app.downloads.downloadedPlaylists.isEmpty && app.downloads.activeTrackItems.isEmpty {
                    emptyState
                } else {
                    if !filteredPlaylists.isEmpty {
                        playlistsSection
                    }

                    if !filteredTracks.isEmpty {
                        tracksSection
                    } else if !filterText.isEmpty && filteredPlaylists.isEmpty {
                        Text("No downloads match “\(filterText)”.")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 92)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .confirmationDialog("Remove all offline downloads?", isPresented: $confirmClearAll) {
            Button("Remove All Downloads", role: .destructive) {
                app.downloads.removeAllDownloads()
            }
        } message: {
            Text("This deletes all locally stored offline audio files from CloudPlayer. Your SoundCloud library and any files exported to disk are not affected.")
        }
    }

    // MARK: - Header

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            headerRow(compact: false)
            headerRow(compact: true)
        }
    }

    private func headerRow(compact: Bool) -> some View {
        let playableTracks = filteredTracks.map(\.track)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Downloads")
                    .font(.system(size: 24, weight: .bold))
                Text(storageSummaryText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .fixedSize()

            Spacer(minLength: 10)

            if !playableTracks.isEmpty {
                Button {
                    if let first = playableTracks.first {
                        app.audio.play(track: first, inContext: playableTracks, contextTitle: "Downloads")
                    }
                } label: {
                    Label("Play", systemImage: "play.fill")
                        .iconOnly(compact)
                }
                .liquidGlassButton(prominent: true)
                .help("Play All Downloads")

                Button {
                    app.audio.playShuffled(tracks: playableTracks, contextTitle: "Downloads")
                } label: {
                    Label("Shuffle", systemImage: "shuffle")
                        .iconOnly(compact)
                }
                .liquidGlassButton()
                .help("Shuffle Downloads")
            }

            LiquidFilterField(text: $filterText)

            Button {
                app.router.navigate(to: .settings)
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12, weight: .medium))
            }
            .liquidGlassButton()
            .help("Download Settings & Storage Limit")
        }
    }

    // MARK: - Active Downloads

    private var activeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Active Downloads")
                    .font(.system(size: 16, weight: .bold))
                Spacer()
                Button("Cancel All") {
                    app.downloads.cancelAllActive()
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            }

            LazyVStack(spacing: 6) {
                ForEach(app.downloads.activeTrackItems, id: \.track.id) { item in
                    HStack(spacing: 12) {
                        CachedArtwork(url: item.track.resolvedArtworkURL(size: .small), size: 38, cornerRadius: 6)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.track.title)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(1)

                            switch item.state {
                            case .queued:
                                Text("Waiting…")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            case .downloading(let progress):
                                HStack(spacing: 8) {
                                    ProgressView(value: progress)
                                        .frame(maxWidth: 220)
                                    Text("\(Int(progress * 100))%")
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            case .failed(let message):
                                Text(message)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.red)
                                    .lineLimit(1)
                            default:
                                EmptyView()
                            }
                        }

                        Spacer()

                        if case .failed = item.state {
                            Button("Retry") {
                                app.downloads.retry(track: item.track)
                            }
                            .controlSize(.small)
                        }

                        IconButton(symbol: "xmark", size: 11, help: "Cancel") {
                            app.downloads.cancelDownload(trackID: item.track.id)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    // MARK: - Downloaded Playlists

    private var playlistsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Playlists")
                .font(.system(size: 16, weight: .bold))

            LazyVGrid(columns: playlistColumns, spacing: 20) {
                ForEach(filteredPlaylists) { entry in
                    PlaylistCard(playlist: entry.playlist, app: app)
                }
            }
        }
    }

    // MARK: - Downloaded Tracks

    private var tracksSection: some View {
        let playableTracks = filteredTracks.map(\.track)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tracks")
                    .font(.system(size: 16, weight: .bold))
                Spacer()
                if !app.downloads.downloadedTracks.isEmpty {
                    Button("Remove All…", role: .destructive) {
                        confirmClearAll = true
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                }
            }

            LazyVStack(spacing: 2) {
                ForEach(filteredTracks) { item in
                    NativeTrackRow(
                        track: item.track,
                        app: app,
                        mode: .compact,
                        onPlay: {
                            app.audio.play(track: item.track, inContext: playableTracks, contextTitle: "Downloads")
                        },
                        onArtistTap: { user in
                            app.router.navigate(to: .user(user))
                        }
                    )
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
            Text("No Offline Downloads")
                .font(.system(size: 16, weight: .semibold))
            Text("Right-click any track or playlist and choose Download for Offline to listen without an internet connection, or choose Save Audio File… to export files directly to your Mac.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, minHeight: 300)
    }
}
