import NukeUI
import SwiftUI

// MARK: - Artist / User Profile

struct iOSProfileView: View {
    let controller: AppController
    let initialUser: SCUser
    var nav: iOSNavCoordinator? = nil

    enum Tab: String, CaseIterable, Identifiable {
        case topTracks = "Top"
        case tracks = "Tracks"
        case albums = "Playlists"
        case reposts = "Reposts"
        var id: String { rawValue }
    }

    @State private var user: SCUser
    @State private var selectedTab: Tab = .topTracks
    @State private var topTracks: [SCTrack] = []
    @State private var allTracks: [SCTrack] = []
    @State private var tracksNextHref: String?
    @State private var playlists: [SCPlaylist] = []
    @State private var repostTracks: [SCTrack] = []
    @State private var isLoading = false
    @State private var loadedTabs: Set<Tab> = []

    init(controller: AppController, user: SCUser, nav: iOSNavCoordinator? = nil) {
        self.controller = controller
        self.initialUser = user
        self.nav = nav
        self._user = State(initialValue: user)
    }

    var body: some View {
        let isOwnProfile = controller.currentUser?.id == user.id
        let isFollowing = controller.library.isFollowing(user.id)

        List {
            // Hero Header (full-bleed banner + avatar + identity + actions)
            VStack(alignment: .leading, spacing: 0) {
                if let banner = user.bannerURL {
                    Color.clear
                        .frame(height: 150)
                        .overlay {
                            LazyImage(url: banner) { state in
                                if let image = state.image {
                                    image.resizable().scaledToFill()
                                } else {
                                    Color(.secondarySystemFill)
                                }
                            }
                        }
                        .clipped()
                        .overlay(alignment: .bottom) {
                            LinearGradient(
                                colors: [.clear, Color(.systemBackground)],
                                startPoint: .center,
                                endPoint: .bottom
                            )
                            .frame(height: 60)
                        }
                }

                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .bottom, spacing: 14) {
                        iOSAvatarThumb(url: user.avatarURL(size: .large), size: 78)
                            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 3))
                            .shadow(color: .black.opacity(0.25), radius: 6, y: 2)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Text(user.displayName)
                                    .font(.title2.weight(.bold))
                                    .lineLimit(2)
                                if user.verified == true {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text("@\(user.username)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if let location = locationString {
                                Text(location)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.top, user.bannerURL != nil ? -28 : 8)

                    // Compact stats line
                    HStack(spacing: 14) {
                        if let followers = user.followersCount {
                            statText(value: formatCompactCount(followers), label: "Followers")
                        }
                        if let following = user.followingsCount {
                            statText(value: formatCompactCount(following), label: "Following")
                        }
                        if let trackCount = user.trackCount {
                            statText(value: formatCompactCount(trackCount), label: "Tracks")
                        }
                    }

                    // Action buttons
                    HStack(spacing: 12) {
                        if !activePlayableTracks.isEmpty {
                            Button {
                                iOSHaptics.light()
                                if let first = activePlayableTracks.first {
                                    controller.audio.play(track: first, inContext: activePlayableTracks, contextTitle: user.displayName)
                                }
                            } label: {
                                Label("Play", systemImage: "play.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                            }
                            .iOSGlassPillButton(prominent: true)
                        }

                        if !isOwnProfile {
                            Button {
                                iOSHaptics.light()
                                controller.library.toggleFollow(userID: user.id, profileURL: user.permalinkURL)
                            } label: {
                                Label(isFollowing ? "Following" : "Follow", systemImage: isFollowing ? "checkmark" : "plus")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .iOSGlassPillButton(prominent: false)
                        }
                    }

                    if let desc = user.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                        Text(desc)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }

                    Picker("Section", selection: $selectedTab) {
                        ForEach(Tab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.top, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)

            tabContent
        }
        .listStyle(.plain)
        .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
        .navigationTitle(user.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let url = user.permalinkURL {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .task {
            await loadProfileAndCurrentTab()
        }
        .onChange(of: selectedTab) { _, _ in
            Task { await loadCurrentTabIfNeeded() }
        }
    }

    private var activePlayableTracks: [SCTrack] {
        switch selectedTab {
        case .topTracks: topTracks
        case .tracks: allTracks
        case .reposts: repostTracks
        case .albums: topTracks
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .topTracks:
            trackListSection(tracks: topTracks, contextTitle: "\(user.displayName) · Top Tracks")
        case .tracks:
            trackListSection(tracks: allTracks, contextTitle: "\(user.displayName) · Tracks", canLoadMore: tracksNextHref != nil)
        case .albums:
            if playlists.isEmpty && !isLoading {
                Text("No playlists or albums.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(playlists, id: \.stableID) { playlist in
                    NavigationLink {
                        iOSPlaylistDetailView(controller: controller, playlist: playlist, nav: nav)
                    } label: {
                        iOSPlaylistRow(playlist: playlist)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                }
            }
        case .reposts:
            trackListSection(tracks: repostTracks, contextTitle: "\(user.displayName) · Reposts")
        }
    }

    @ViewBuilder
    private func trackListSection(tracks: [SCTrack], contextTitle: String, canLoadMore: Bool = false) -> some View {
        if isLoading && tracks.isEmpty {
            HStack { Spacer(); ProgressView(); Spacer() }
                .listRowSeparator(.hidden)
        } else if tracks.isEmpty {
            Text("No tracks yet.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .listRowSeparator(.hidden)
        } else {
            ForEach(tracks) { track in
                iOSTrackRow(controller: controller, track: track, nav: nav) {
                    controller.audio.play(track: track, inContext: tracks, contextTitle: contextTitle)
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                .onAppear {
                    if canLoadMore, track.id == tracks.last?.id {
                        Task { await loadMoreTracks() }
                    }
                }
            }
        }
    }

    private func statText(value: String, label: String) -> some View {
        HStack(spacing: 4) {
            Text(value).font(.caption.weight(.semibold))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var locationString: String? {
        let parts = [user.city, user.countryCode].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private func loadProfileAndCurrentTab() async {
        if let fresh = try? await controller.api.fetchUser(id: user.id) {
            user = fresh
        }
        await loadCurrentTabIfNeeded()
    }

    private func loadCurrentTabIfNeeded() async {
        guard !loadedTabs.contains(selectedTab) else { return }
        isLoading = true
        defer { isLoading = false }

        switch selectedTab {
        case .topTracks:
            if let list = try? await controller.api.fetchUserTopTracks(userID: user.id, limit: 30) {
                topTracks = list
            }
        case .tracks:
            if let page = try? await controller.api.fetchUserTracks(userID: user.id, limit: 40) {
                allTracks = page.collection
                tracksNextHref = page.nextHref
            }
        case .albums:
            async let own = try? controller.api.fetchUserOwnPlaylists(userID: user.id, limit: 40)
            async let albums = try? controller.api.fetchUserAlbums(userID: user.id, limit: 40)
            var merged: [SCPlaylist] = []
            var seen = Set<String>()
            for pl in (await albums)?.collection ?? [] where seen.insert(pl.stableID).inserted {
                merged.append(pl)
            }
            for pl in (await own) ?? [] where seen.insert(pl.stableID).inserted {
                merged.append(pl)
            }
            playlists = merged
        case .reposts:
            if let page = try? await controller.api.fetchUserReposts(userID: user.id, limit: 30) {
                repostTracks = page.collection.compactMap(\.track)
            }
        }
        loadedTabs.insert(selectedTab)
    }

    private func loadMoreTracks() async {
        guard let href = tracksNextHref, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        if let page = try? await controller.api.fetchUserTracks(userID: user.id, limit: 40, nextHref: href) {
            let existing = Set(allTracks.map(\.id))
            allTracks.append(contentsOf: page.collection.filter { !existing.contains($0.id) })
            tracksNextHref = page.nextHref
        }
    }
}

// MARK: - Track Detail & Timed Comments

struct iOSTrackDetailView: View {
    let controller: AppController
    let track: SCTrack
    var nav: iOSNavCoordinator? = nil

    @State private var comments: [SCComment] = []
    @State private var related: [SCTrack] = []
    @State private var isLoadingComments = false

    var body: some View {
        let isCurrent = controller.audio.currentTrack?.id == track.id
        let isLiked = controller.library.isLiked(track.id)
        let dlState = controller.downloads.state(forTrackID: track.id)

        List {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    iOSArtworkThumb(url: track.resolvedArtworkURL(size: .large), size: 84, cornerRadius: 10)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(track.title)
                            .font(.headline)
                            .lineLimit(3)
                        if let artist = track.user {
                            NavigationLink {
                                iOSProfileView(controller: controller, user: artist, nav: nav)
                            } label: {
                                Text(artist.displayName)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(track.artistName)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        HStack(spacing: 8) {
                            if let genre = track.genre, !genre.isEmpty {
                                Text("#\(genre)")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.15), in: Capsule())
                            }
                            if let date = track.relativeUploadDate {
                                Text(date)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                iOSTrackDetailWaveform(audio: controller.audio, track: track)

                HStack(spacing: 10) {
                    Button {
                        iOSHaptics.light()
                        if isCurrent {
                            controller.audio.togglePlayPause()
                        } else {
                            controller.audio.play(track: track)
                        }
                    } label: {
                        Label(isCurrent && controller.audio.isPlaying ? "Pause" : "Play", systemImage: isCurrent && controller.audio.isPlaying ? "pause.fill" : "play.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                    }
                    .iOSGlassPillButton(prominent: true)

                    Button {
                        iOSHaptics.light()
                        controller.toggleLike(track)
                    } label: {
                        Image(systemName: isLiked ? "heart.fill" : "heart")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isLiked ? Color.accentColor : .primary)
                            .frame(width: 28, height: 28)
                    }
                    .iOSGlassCircleButton(prominent: false)
                    .frame(minWidth: 44, minHeight: 44)

                    if let nav {
                        Button {
                            nav.addToPlaylistTrack = track
                        } label: {
                            Image(systemName: "text.badge.plus")
                                .font(.body.weight(.semibold))
                                .frame(width: 28, height: 28)
                        }
                        .iOSGlassCircleButton(prominent: false)
                        .frame(minWidth: 44, minHeight: 44)
                    }

                    Button {
                        if dlState.isDownloaded {
                            controller.downloads.removeDownloadedTrack(id: track.id)
                        } else if dlState.isActive {
                            controller.downloads.cancelDownload(trackID: track.id)
                        } else {
                            controller.downloads.download(track: track)
                        }
                    } label: {
                        Image(systemName: dlState.isDownloaded ? "checkmark" : (dlState.isActive ? "xmark" : "arrow.down"))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(dlState.isDownloaded ? .green : .primary)
                            .frame(width: 28, height: 28)
                    }
                    .iOSGlassCircleButton(prominent: false)
                    .frame(minWidth: 44, minHeight: 44)
                }

                HStack(spacing: 16) {
                    if let plays = track.playbackCount {
                        Label(formatCompactCount(plays), systemImage: "play.fill")
                    }
                    if let likes = track.likesCount {
                        Label(formatCompactCount(likes), systemImage: "heart.fill")
                    }
                    if let reposts = track.repostsCount {
                        Label(formatCompactCount(reposts), systemImage: "arrow.2.squarepath")
                    }
                    if let count = track.commentCount {
                        Label(formatCompactCount(count), systemImage: "bubble.left.fill")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if let desc = track.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                    Text(desc)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 14, trailing: 16))
            .listRowSeparator(.hidden)

            Section {
                if isLoadingComments && comments.isEmpty {
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .listRowSeparator(.hidden)
                } else if comments.isEmpty {
                    Text("No comments on this track.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .listRowSeparator(.hidden)
                } else {
                    ForEach(comments) { comment in
                        HStack(alignment: .top, spacing: 10) {
                            iOSAvatarThumb(url: comment.user?.avatarURL(size: .small), size: 32)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(comment.user?.displayName ?? "Listener")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                    if let ts = comment.timestampSeconds {
                                        Button {
                                            iOSHaptics.soft()
                                            if controller.audio.currentTrack?.id != track.id {
                                                controller.audio.play(track: track)
                                            }
                                            controller.audio.seek(seconds: ts)
                                        } label: {
                                            Text(formatDuration(ts))
                                                .font(.caption2.monospacedDigit().weight(.medium))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.15), in: Capsule())
                                                .foregroundStyle(Color.accentColor)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                                Text(comment.body)
                                    .font(.footnote)
                            }
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                    }
                }
            } header: {
                iOSSectionHeader(title: "Timed Comments (\(comments.count))")
            }

            if !related.isEmpty {
                Section {
                    ForEach(related) { relTrack in
                        iOSTrackRow(controller: controller, track: relTrack, nav: nav) {
                            controller.audio.play(track: relTrack, inContext: related, contextTitle: "Related to \(track.title)")
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                    }
                } header: {
                    iOSSectionHeader(title: "More Like This")
                }
            }
        }
        .listStyle(.plain)
        .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
        .navigationTitle("Track Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let url = track.permalinkURL {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                    }
                }
            }
        }
        .task {
            isLoadingComments = true
            async let loadedComments = controller.loadComments(for: track)
            async let loadedRelated = try? controller.api.fetchRelatedTracks(trackID: track.id, limit: 15)
            let fetched = await loadedComments
            comments = fetched.sorted { ($0.timestamp ?? Int.max) < ($1.timestamp ?? Int.max) }
            related = (await loadedRelated) ?? []
            isLoadingComments = false
        }
    }
}

private struct iOSTrackDetailWaveform: View {
    let audio: AudioEngine
    let track: SCTrack

    var body: some View {
        let isCurrent = audio.currentTrack?.id == track.id
        let progress: Double = {
            guard isCurrent, audio.duration > 0 else { return 0 }
            return min(max(audio.position / audio.duration, 0), 1)
        }()

        WaveformView(
            url: track.waveformURL,
            progress: progress,
            isActive: isCurrent,
            height: 44,
            onSeek: { fraction in
                if isCurrent {
                    audio.seek(fraction: fraction)
                } else {
                    audio.play(track: track)
                    audio.seek(seconds: fraction * track.durationSeconds)
                }
            }
        )
    }
}
