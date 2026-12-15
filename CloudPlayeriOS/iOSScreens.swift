import NukeUI
import SwiftUI

// MARK: - Home

struct iOSHomeView: View {
    let controller: AppController
    @Bindable var nav: iOSNavCoordinator

    @State private var selections: [SCMixedSelection] = []
    @State private var historyTracks: [SCTrack] = []
    @State private var hasLoadedOnce = false
    @State private var isLoading = false
    @State private var error: String?

    private static let selectionsCacheKey = "ios.home.selections:v1"
    private static let historyCacheKey = "ios.home.history:v1"

    private var recentTracks: [SCTrack] {
        var seen = Set<Int>()
        var merged: [SCTrack] = []
        let live = [controller.audio.currentTrack].compactMap { $0 } + controller.sessionHistory
        for t in live + historyTracks where seen.insert(t.id).inserted {
            merged.append(t)
        }
        return merged
    }

    private var isBootstrapping: Bool {
        !hasLoadedOnce && selections.isEmpty
    }

    var body: some View {
        let recent = recentTracks
        NavigationStack(path: $nav.homePath) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    // Shelf 1: Hero selection (or matching 220×220 skeleton scaffold so lower shelves never jump)
                    if let firstSelection = selections.first {
                        let heroPlaylists = playlists(in: firstSelection)
                        if !heroPlaylists.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(firstSelection.title)
                                    .font(.title2.weight(.bold))
                                    .padding(.horizontal, 16)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 14) {
                                        ForEach(heroPlaylists, id: \.stableID) { playlist in
                                            NavigationLink {
                                                iOSPlaylistDetailView(controller: controller, playlist: playlist, nav: nav)
                                            } label: {
                                                iOSHeroPlaylistCard(playlist: playlist)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            }
                        }
                    } else if isBootstrapping {
                        iOSHomeHeroSkeletonShelf()
                    }

                    // Shelf 2: Recently Played (stays anchored in slot 2; fills remaining slots with skeletons while loading)
                    if !recent.isEmpty || isBootstrapping {
                        VStack(alignment: .leading, spacing: 12) {
                            if !recent.isEmpty {
                                NavigationLink {
                                    iOSHistoryView(controller: controller, nav: nav)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text("Recently Played")
                                            .font(.title2.weight(.bold))
                                            .foregroundStyle(.primary)
                                        Image(systemName: "chevron.right")
                                            .font(.subheadline.weight(.bold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 16)
                                }
                                .buttonStyle(.plain)

                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 14) {
                                        ForEach(recent.prefix(14)) { track in
                                            iOSTrackCard(controller: controller, track: track) {
                                                iOSHaptics.light()
                                                controller.audio.play(track: track, inContext: recent, contextTitle: "Recently Played")
                                            }
                                        }
                                        if isBootstrapping && recent.count < 4 {
                                            ForEach(0..<(4 - recent.count), id: \.self) { _ in
                                                iOSHomeCardSkeleton()
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                }
                            } else {
                                iOSHomeCardSkeletonShelf(titleWidth: 158)
                            }
                        }
                    }

                    // Shelf 3+: Additional discovery selections (or skeleton shelf while bootstrapping)
                    if selections.count > 1 {
                        ForEach(Array(selections.dropFirst())) { selection in
                            let items = playlists(in: selection)
                            if !items.isEmpty {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text(selection.title)
                                        .font(.title2.weight(.bold))
                                        .padding(.horizontal, 16)

                                    ScrollView(.horizontal, showsIndicators: false) {
                                        LazyHStack(alignment: .top, spacing: 14) {
                                            ForEach(items, id: \.stableID) { playlist in
                                                NavigationLink {
                                                    iOSPlaylistDetailView(controller: controller, playlist: playlist, nav: nav)
                                                } label: {
                                                    iOSPlaylistCard(playlist: playlist)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                        .padding(.horizontal, 16)
                                    }
                                }
                            }
                        }
                    } else if isBootstrapping {
                        iOSHomeCardSkeletonShelf(titleWidth: 186)
                    }

                    if let error {
                        Text(error)
                            .foregroundStyle(.red)
                            .font(.footnote)
                            .padding(.horizontal, 16)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 24)
                .animation(.easeOut(duration: 0.25), value: isBootstrapping)
            }
            .scrollDisabled(isBootstrapping && recent.isEmpty)
            .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
            .navigationTitle("Home")
            .iOSRouteDestinations(controller: controller, nav: nav)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        nav.showSettings = true
                    } label: {
                        if let avatarURL = controller.currentUser?.avatarURL(size: .small) {
                            iOSAvatarThumb(url: avatarURL, size: 30)
                        } else {
                            Image(systemName: "person")
                        }
                    }
                }
            }
            .refreshable { await load() }
            .task {
                if !hasLoadedOnce {
                    await loadCachedThenRefresh()
                }
            }
        }
    }

    private func playlists(in selection: SCMixedSelection) -> [SCPlaylist] {
        selection.items?.collection.compactMap { entry in
            if case .playlist(let pl) = entry { return pl }
            return nil
        } ?? []
    }

    private func loadCachedThenRefresh() async {
        async let cachedSelections = controller.cache.load([SCMixedSelection].self, key: Self.selectionsCacheKey)
        async let cachedHistory = controller.cache.load([SCTrack].self, key: Self.historyCacheKey)
        let (diskSelections, diskHistory) = await (cachedSelections, cachedHistory)
        if let diskSelections, !diskSelections.isEmpty, selections.isEmpty {
            selections = diskSelections
        }
        if let diskHistory, !diskHistory.isEmpty, historyTracks.isEmpty {
            historyTracks = diskHistory
        }
        await load()
    }

    private func load() async {
        isLoading = true
        error = nil
        defer {
            isLoading = false
            hasLoadedOnce = true
        }
        async let histTask = try? controller.api.fetchPlayHistory(limit: 20)
        async let mixTask: [SCMixedSelection]? = {
            do {
                return try await controller.api.fetchMixedSelections(limit: 10)
            } catch {
                await MainActor.run { self.error = error.localizedDescription }
                return nil
            }
        }()

        let (hist, mix) = await (histTask, mixTask)

        var newHistory: [SCTrack]?
        if let hist {
            var seen = Set<Int>()
            newHistory = hist.collection.compactMap(\.track).filter { seen.insert($0.id).inserted }
        }

        if let newHistory {
            historyTracks = newHistory
            await controller.cache.save(newHistory, key: Self.historyCacheKey)
        }
        if let mix {
            selections = mix
            await controller.cache.save(mix, key: Self.selectionsCacheKey)
        }
    }
}

private struct iOSSkeletonPulse: ViewModifier {
    @State private var dim = false

    func body(content: Content) -> some View {
        content
            .opacity(dim ? 0.42 : 0.92)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    dim = true
                }
            }
    }
}

private struct iOSHomeHeroSkeletonShelf: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.secondary.opacity(0.18))
                .frame(width: 172, height: 24)
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(.secondary.opacity(0.16))
                            .frame(width: 220, height: 220)
                    }
                }
                .padding(.horizontal, 16)
            }
            .allowsHitTesting(false)
        }
        .modifier(iOSSkeletonPulse())
    }
}

private struct iOSHomeCardSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.secondary.opacity(0.16))
                .frame(width: 152, height: 152)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(.secondary.opacity(0.16))
                .frame(width: 118, height: 13)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(.secondary.opacity(0.12))
                .frame(width: 82, height: 11)
        }
        .frame(width: 152, alignment: .leading)
        .modifier(iOSSkeletonPulse())
    }
}

private struct iOSHomeCardSkeletonShelf: View {
    let titleWidth: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(.secondary.opacity(0.18))
                .frame(width: titleWidth, height: 24)
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    ForEach(0..<4, id: \.self) { _ in
                        iOSHomeCardSkeleton()
                    }
                }
                .padding(.horizontal, 16)
            }
            .allowsHitTesting(false)
        }
    }
}

private struct iOSHeroPlaylistCard: View {
    let playlist: SCPlaylist

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomLeading) {
                iOSArtworkThumb(url: playlist.resolvedArtworkURL(size: .large), size: 220, cornerRadius: 14)

                LinearGradient(
                    colors: [.clear, .black.opacity(0.72)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.title)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(playlist.subtitle)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
                .padding(12)
            }
            .frame(width: 220, height: 220)
            .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
        }
        .frame(width: 220)
    }
}

private struct iOSTrackCard: View {
    let controller: AppController
    let track: SCTrack
    let onPlay: () -> Void

    var body: some View {
        let isCurrent = controller.audio.currentTrack?.id == track.id
        Button(action: onPlay) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottomTrailing) {
                    iOSArtworkThumb(url: track.resolvedArtworkURL(size: .large), size: 152, cornerRadius: 10)
                    if isCurrent {
                        Image(systemName: controller.audio.isPlaying ? "waveform" : "pause.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(6)
                            .background(Color.accentColor, in: Circle())
                            .padding(8)
                    }
                }
                Text(track.title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                    .lineLimit(1)
                Text(track.artistName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 152, alignment: .leading)
        }
        .buttonStyle(.plain)
    }
}

private struct iOSPlaylistCard: View {
    let playlist: SCPlaylist

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            iOSArtworkThumb(url: playlist.resolvedArtworkURL(size: .large), size: 152, cornerRadius: 10)
            Text(playlist.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(playlist.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(width: 152, alignment: .leading)
    }
}

// MARK: - Listening History

struct iOSHistoryView: View {
    let controller: AppController
    let nav: iOSNavCoordinator

    @State private var remoteTracks: [SCTrack] = []
    @State private var nextHref: String?
    @State private var isLoading = false

    private var mergedTracks: [SCTrack] {
        var seen = Set<Int>()
        var result: [SCTrack] = []
        let live = [controller.audio.currentTrack].compactMap { $0 } + controller.sessionHistory
        for t in live + remoteTracks where seen.insert(t.id).inserted {
            result.append(t)
        }
        return result
    }

    var body: some View {
        let tracks = mergedTracks
        List {
            if !tracks.isEmpty {
                iOSPlayShuffleBar(
                    onPlay: {
                        iOSHaptics.light()
                        if let first = tracks.first {
                            controller.audio.play(track: first, inContext: tracks, contextTitle: "Listening History")
                        }
                    },
                    onShuffle: {
                        iOSHaptics.light()
                        controller.audio.playShuffled(tracks: tracks, contextTitle: "Listening History")
                    }
                )
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))
                .listRowSeparator(.hidden)
            }

            ForEach(tracks) { track in
                iOSTrackRow(controller: controller, track: track, nav: nav) {
                    controller.audio.play(track: track, inContext: tracks, contextTitle: "Listening History")
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                .onAppear {
                    if track.id == tracks.last?.id, nextHref != nil, !isLoading {
                        Task { await loadMore() }
                    }
                }
            }
            if isLoading && !tracks.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
        .overlay {
            if isLoading && tracks.isEmpty {
                ProgressView()
            } else if !isLoading && tracks.isEmpty {
                ContentUnavailableView("No Listening History", systemImage: "clock")
            }
        }
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.large)
        .refreshable { await loadInitial() }
        .task {
            await loadInitial()
        }
    }

    private func loadInitial() async {
        isLoading = true
        defer { isLoading = false }
        if let page = try? await controller.api.fetchPlayHistory(limit: 50) {
            remoteTracks = page.collection.compactMap(\.track)
            nextHref = page.nextHref
        }
    }

    private func loadMore() async {
        guard let href = nextHref else { return }
        isLoading = true
        defer { isLoading = false }
        if let page = try? await controller.api.fetchPlayHistory(limit: 50, nextHref: href) {
            remoteTracks.append(contentsOf: page.collection.compactMap(\.track))
            nextHref = page.nextHref
        }
    }
}

// MARK: - Likes

struct iOSLikesView: View {
    let controller: AppController
    @Bindable var nav: iOSNavCoordinator

    @State private var tracks: [SCTrack] = []
    @State private var filterText = ""
    @State private var nextHref: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var error: String?

    private var visibleTracks: [SCTrack] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return tracks }
        return tracks.filter {
            $0.title.lowercased().contains(q) || $0.artistName.lowercased().contains(q)
        }
    }

    private var allLikeIDs: [Int]? {
        let order = controller.library.likedTrackOrder
        guard filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !order.isEmpty else { return nil }
        let removed = controller.library.unlikedTrackIDs
        return removed.isEmpty ? order : order.filter { !removed.contains($0) }
    }

    private func play(_ track: SCTrack) {
        if let ids = allLikeIDs, ids.contains(track.id) {
            controller.audio.play(track: track, inContextIDs: ids, details: tracks, contextTitle: "Likes")
        } else {
            controller.audio.play(track: track, inContext: visibleTracks, contextTitle: "Likes")
        }
    }

    private func shuffleAll() {
        if let ids = allLikeIDs {
            controller.audio.playShuffled(ids: ids, details: tracks, contextTitle: "Likes")
        } else {
            controller.audio.playShuffled(tracks: visibleTracks, contextTitle: "Likes")
        }
    }

    var body: some View {
        let list = visibleTracks
        NavigationStack(path: $nav.likesPath) {
            List {
                if !list.isEmpty {
                    iOSPlayShuffleBar(
                        onPlay: {
                            iOSHaptics.light()
                            if let first = list.first {
                                play(first)
                            }
                        },
                        onShuffle: {
                            iOSHaptics.light()
                            shuffleAll()
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))
                    .listRowSeparator(.hidden)
                }

                ForEach(list) { track in
                    iOSTrackRow(controller: controller, track: track, nav: nav) {
                        play(track)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                    .onAppear {
                        if filterText.isEmpty, track.id == tracks.last?.id, nextHref != nil, !isLoadingMore {
                            Task { await loadMore() }
                        }
                    }
                }

                if isLoadingMore {
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .listRowSeparator(.hidden)
                }

                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                        .font(.footnote)
                        .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
            .overlay {
                if isLoading && tracks.isEmpty {
                    ProgressView()
                } else if !isLoading && list.isEmpty && error == nil {
                    ContentUnavailableView(
                        filterText.isEmpty ? "No Liked Tracks" : "No Matches",
                        systemImage: filterText.isEmpty ? "heart" : "magnifyingglass"
                    )
                }
            }
            .navigationTitle("Likes")
            .iOSRouteDestinations(controller: controller, nav: nav)
            .searchable(text: $filterText, prompt: "Find in Likes")
            .refreshable { await loadInitial() }
            .task {
                if tracks.isEmpty {
                    await loadInitial()
                }
            }
        }
    }

    private func loadInitial() async {
        guard let userID = controller.currentUser?.id ?? controller.sessionStore.session?.userID else {
            await controller.validateSession()
            guard let id = controller.currentUser?.id ?? controller.sessionStore.session?.userID else { return }
            await fetchLikes(userID: id)
            return
        }
        await fetchLikes(userID: userID)
    }

    private func fetchLikes(userID: Int) async {
        isLoading = true
        error = nil
        defer { isLoading = false }
        async let orderTask: Void = controller.library.refreshLikedTrackOrder()
        do {
            let page = try await controller.api.fetchTrackLikes(userID: userID, limit: 50)
            let fetched = page.collection.compactMap(\.track)
            tracks = fetched
            nextHref = page.nextHref
            controller.library.registerLikedTracks(fetched)
        } catch {
            self.error = error.localizedDescription
        }
        await orderTask
    }

    private func loadMore() async {
        guard let href = nextHref,
              let userID = controller.currentUser?.id ?? controller.sessionStore.session?.userID else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await controller.api.fetchTrackLikes(userID: userID, limit: 50, nextHref: href)
            let existing = Set(tracks.map(\.id))
            let added = page.collection.compactMap(\.track).filter { !existing.contains($0.id) }
            tracks.append(contentsOf: added)
            nextHref = page.nextHref
            controller.library.registerLikedTracks(added)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Library & Following

struct iOSLibraryView: View {
    let controller: AppController
    @Bindable var nav: iOSNavCoordinator

    @State private var libraryPlaylists: [SCPlaylist] = []
    @State private var stations: [SCPlaylist] = []
    @State private var isLoading = false

    var body: some View {
        let owned = controller.playlists.owned
        let saved = controller.playlists.applyEdits(to: libraryPlaylists, includeCreated: false)

        NavigationStack(path: $nav.libraryPath) {
            List {
                NavigationLink {
                    iOSHistoryView(controller: controller, nav: nav)
                } label: {
                    Label {
                        Text("Listening History")
                            .font(.body)
                    } icon: {
                        Image(systemName: "clock")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 44 }

                NavigationLink {
                    iOSFollowingView(controller: controller, nav: nav)
                } label: {
                    Label {
                        Text("Following")
                            .font(.body)
                    } icon: {
                        Image(systemName: "person.2")
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 44 }

                if !owned.isEmpty {
                    Section {
                        ForEach(owned, id: \.stableID) { playlist in
                            NavigationLink {
                                iOSPlaylistDetailView(controller: controller, playlist: playlist, nav: nav)
                            } label: {
                                iOSPlaylistRow(playlist: playlist)
                            }
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                        }
                    } header: {
                        iOSSectionHeader(title: "Your Playlists")
                            .padding(.top, 8)
                    }
                }

                if !saved.isEmpty {
                    Section {
                        ForEach(saved, id: \.stableID) { playlist in
                            NavigationLink {
                                iOSPlaylistDetailView(controller: controller, playlist: playlist, nav: nav)
                            } label: {
                                iOSPlaylistRow(playlist: playlist)
                            }
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                        }
                    } header: {
                        iOSSectionHeader(title: "Saved Playlists & Albums")
                            .padding(.top, 8)
                    }
                }

                if !stations.isEmpty {
                    Section {
                        ForEach(stations, id: \.stableID) { station in
                            NavigationLink {
                                iOSPlaylistDetailView(controller: controller, playlist: station, nav: nav)
                            } label: {
                                iOSPlaylistRow(playlist: station)
                            }
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                        }
                    } header: {
                        iOSSectionHeader(title: "Stations")
                            .padding(.top, 8)
                    }
                }
            }
            .listStyle(.plain)
            .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
            .overlay {
                if isLoading && owned.isEmpty && saved.isEmpty {
                    ProgressView()
                }
            }
            .navigationTitle("Library")
            .iOSRouteDestinations(controller: controller, nav: nav)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        controller.playlistEditor = .create(tracks: [])
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .refreshable { await load() }
            .task {
                if libraryPlaylists.isEmpty {
                    await load()
                }
            }
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        if let uid = controller.currentUser?.id ?? controller.sessionStore.session?.userID {
            controller.playlists.reload(userID: uid)
        }
        async let libPage = try? controller.api.fetchLibraryCollections(limit: 50)
        async let stationList = try? controller.api.fetchSavedStations(maxPages: 4)
        if let page = await libPage {
            libraryPlaylists = page.collection.compactMap(\.playlist)
        }
        if let st = await stationList {
            stations = st
        }
    }
}

struct iOSFollowingView: View {
    let controller: AppController
    let nav: iOSNavCoordinator

    @State private var users: [SCUser] = []
    @State private var nextHref: String?
    @State private var isLoading = false

    var body: some View {
        List {
            ForEach(users) { user in
                NavigationLink {
                    iOSProfileView(controller: controller, user: user, nav: nav)
                } label: {
                    iOSUserRow(user: user)
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 56 }
                .onAppear {
                    if user.id == users.last?.id, nextHref != nil, !isLoading {
                        Task { await loadMore() }
                    }
                }
            }
            if isLoading && !users.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
        .overlay {
            if isLoading && users.isEmpty {
                ProgressView()
            } else if !isLoading && users.isEmpty {
                ContentUnavailableView("Not Following Anyone", systemImage: "person.2")
            }
        }
        .navigationTitle("Following")
        .navigationBarTitleDisplayMode(.large)
        .refreshable { await loadInitial() }
        .task {
            if users.isEmpty {
                await loadInitial()
            }
        }
    }

    private func loadInitial() async {
        guard let uid = controller.currentUser?.id ?? controller.sessionStore.session?.userID else { return }
        isLoading = true
        defer { isLoading = false }
        if let page = try? await controller.api.fetchUserFollowings(userID: uid, limit: 50) {
            users = page.collection
            nextHref = page.nextHref
        }
    }

    private func loadMore() async {
        guard let href = nextHref,
              let uid = controller.currentUser?.id ?? controller.sessionStore.session?.userID else { return }
        isLoading = true
        defer { isLoading = false }
        if let page = try? await controller.api.fetchUserFollowings(userID: uid, limit: 50, nextHref: href) {
            let existing = Set(users.map(\.id))
            users.append(contentsOf: page.collection.filter { !existing.contains($0.id) })
            nextHref = page.nextHref
        }
    }
}

// MARK: - Playlist Detail

struct iOSPlaylistDetailView: View {
    let controller: AppController
    let playlist: SCPlaylist
    var nav: iOSNavCoordinator? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var tracks: [SCTrack] = []
    @State private var isLoading = false
    @State private var error: String?
    @State private var showDeleteConfirm = false

    private var currentPlaylist: SCPlaylist {
        controller.playlists.current(playlist)
    }

    private var isOwned: Bool {
        currentPlaylist.isEditable(by: controller.currentUser?.id ?? controller.sessionStore.session?.userID)
    }

    var body: some View {
        let pl = currentPlaylist
        let isLiked = controller.library.isLiked(pl)
        let dlState = controller.downloads.state(for: pl)

        List {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    iOSArtworkThumb(url: pl.resolvedArtworkURL(size: .large), size: 84, cornerRadius: 10)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(pl.title)
                            .font(.title3.weight(.bold))
                            .lineLimit(2)
                        if let creator = pl.user {
                            NavigationLink {
                                iOSProfileView(controller: controller, user: creator, nav: nav)
                            } label: {
                                Text(creator.displayName)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                        Text("\(tracks.isEmpty ? (pl.trackCount ?? 0) : tracks.count) tracks")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !tracks.isEmpty {
                    iOSPlayShuffleBar(
                        onPlay: {
                            iOSHaptics.light()
                            if let first = tracks.first {
                                controller.audio.play(track: first, inContext: tracks, contextTitle: pl.title)
                            }
                        },
                        onShuffle: {
                            iOSHaptics.light()
                            controller.audio.playShuffled(tracks: tracks, contextTitle: pl.title)
                        }
                    )
                }
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 12, trailing: 16))
            .listRowSeparator(.hidden)

            ForEach(tracks) { track in
                iOSTrackRow(
                    controller: controller,
                    track: track,
                    nav: nav,
                    onRemoveFromPlaylist: isOwned ? {
                        controller.playlists.remove(track, from: pl)
                        tracks.removeAll { $0.id == track.id }
                    } : nil
                ) {
                    controller.audio.play(track: track, inContext: tracks, contextTitle: pl.title)
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
            }

            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .font(.footnote)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
        .overlay {
            if isLoading && tracks.isEmpty {
                ProgressView()
            }
        }
        .navigationTitle(pl.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isOwned {
                    Button {
                        iOSHaptics.light()
                        controller.toggleLike(pl)
                    } label: {
                        Image(systemName: isLiked ? "heart.fill" : "heart")
                            .foregroundStyle(isLiked ? Color.accentColor : .primary)
                    }
                }

                Button {
                    if dlState.isDownloaded {
                        controller.downloads.removeDownloadedPlaylist(stableID: pl.stableID)
                    } else if dlState.isActive {
                        controller.downloads.cancelDownload(playlist: pl)
                    } else {
                        controller.downloads.download(playlist: pl, resolvedTracks: tracks.isEmpty ? nil : tracks)
                    }
                } label: {
                    Image(systemName: dlState.isDownloaded ? "checkmark" : (dlState.isActive ? "xmark" : "arrow.down"))
                        .foregroundStyle(dlState.isDownloaded ? .green : .primary)
                }

                if isOwned {
                    Menu {
                        Button {
                            controller.playlistEditor = .edit(pl)
                        } label: {
                            Label("Edit Details", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            Label("Delete Playlist", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                }
            }
        }
        .confirmationDialog("Delete “\(pl.title)”?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Delete Playlist", role: .destructive) {
                Task {
                    try? await controller.playlists.delete(pl)
                    dismiss()
                }
            }
        }
        .task(id: controller.playlists.trackRevision(of: pl)) {
            await loadTracks()
        }
    }

    private func loadTracks() async {
        isLoading = true
        error = nil
        defer { isLoading = false }

        do {
            let fullPlaylist: SCPlaylist
            if let id = playlist.id {
                fullPlaylist = try await controller.api.fetchPlaylist(id: id)
            } else {
                fullPlaylist = playlist
            }

            var resolved = fullPlaylist.hydratedTracks
            let missing = fullPlaylist.missingTrackIDs
            if !missing.isEmpty {
                let fetched = try await controller.api.fetchTracks(ids: missing)
                let byID = Dictionary(uniqueKeysWithValues: (resolved + fetched).map { ($0.id, $0) })
                resolved = fullPlaylist.trackIDs.compactMap { byID[$0] }
            }
            tracks = resolved
        } catch {
            if let offline = controller.downloads.downloadedPlaylists[playlist.stableID] {
                tracks = offline.trackIDs.compactMap { controller.downloads.downloadedTracks[$0]?.track }
            }
            if tracks.isEmpty {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Search

struct iOSSearchView: View {
    let controller: AppController
    @Bindable var nav: iOSNavCoordinator

    enum Scope: String, CaseIterable, Identifiable {
        case all = "All"
        case tracks = "Tracks"
        case playlists = "Playlists"
        case albums = "Albums"
        case users = "People"
        var id: String { rawValue }
    }

    private static let recentKey = "cp.ios.recentSearches"

    @State private var query = ""
    @State private var scope: Scope = .all
    @State private var tracks: [SCTrack] = []
    @State private var tracksNextHref: String?
    @State private var playlists: [SCPlaylist] = []
    @State private var albums: [SCPlaylist] = []
    @State private var users: [SCUser] = []
    @State private var recentSearches: [String] = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
    @State private var isSearching = false
    @State private var isLoadingMore = false
    @State private var hasSearched = false
    @State private var error: String?

    var body: some View {
        NavigationStack(path: $nav.searchPath) {
            List {
                if !hasSearched && query.isEmpty {
                    if !recentSearches.isEmpty {
                        Section {
                            ForEach(recentSearches, id: \.self) { term in
                                Button {
                                    query = term
                                    Task { await runSearch() }
                                } label: {
                                    Label(term, systemImage: "clock.arrow.circlepath")
                                        .foregroundStyle(.primary)
                                }
                                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                            }
                            .onDelete { offsets in
                                recentSearches.remove(atOffsets: offsets)
                                UserDefaults.standard.set(recentSearches, forKey: Self.recentKey)
                            }
                        } header: {
                            iOSSectionHeader(title: "Recent Searches", actionTitle: "Clear") {
                                recentSearches.removeAll()
                                UserDefaults.standard.removeObject(forKey: Self.recentKey)
                            }
                        }
                    }
                } else {
                    Picker("Scope", selection: $scope) {
                        ForEach(Scope.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))
                    .listRowSeparator(.hidden)

                    if (scope == .all || scope == .tracks), !tracks.isEmpty {
                        Section {
                            let items = scope == .all ? Array(tracks.prefix(10)) : tracks
                            ForEach(items) { track in
                                iOSTrackRow(controller: controller, track: track, nav: nav) {
                                    controller.audio.play(track: track, inContext: tracks, contextTitle: "Search: \(query)")
                                }
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                                .onAppear {
                                    if scope == .tracks, track.id == tracks.last?.id, tracksNextHref != nil, !isLoadingMore {
                                        Task { await loadMoreTracks() }
                                    }
                                }
                            }
                            if isLoadingMore {
                                HStack { Spacer(); ProgressView(); Spacer() }
                                    .listRowSeparator(.hidden)
                            }
                        } header: {
                            iOSSectionHeader(title: "Tracks")
                        }
                    }

                    if (scope == .all || scope == .playlists), !playlists.isEmpty {
                        Section {
                            let items = scope == .all ? Array(playlists.prefix(6)) : playlists
                            ForEach(items, id: \.stableID) { playlist in
                                NavigationLink {
                                    iOSPlaylistDetailView(controller: controller, playlist: playlist, nav: nav)
                                } label: {
                                    iOSPlaylistRow(playlist: playlist)
                                }
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                            }
                        } header: {
                            iOSSectionHeader(title: "Playlists")
                        }
                    }

                    if (scope == .all || scope == .albums), !albums.isEmpty {
                        Section {
                            let items = scope == .all ? Array(albums.prefix(6)) : albums
                            ForEach(items, id: \.stableID) { album in
                                NavigationLink {
                                    iOSPlaylistDetailView(controller: controller, playlist: album, nav: nav)
                                } label: {
                                    iOSPlaylistRow(playlist: album)
                                }
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                            }
                        } header: {
                            iOSSectionHeader(title: "Albums")
                        }
                    }

                    if (scope == .all || scope == .users), !users.isEmpty {
                        Section {
                            let items = scope == .all ? Array(users.prefix(6)) : users
                            ForEach(items) { user in
                                NavigationLink {
                                    iOSProfileView(controller: controller, user: user, nav: nav)
                                } label: {
                                    iOSUserRow(user: user)
                                }
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 56 }
                            }
                        } header: {
                            iOSSectionHeader(title: "People")
                        }
                    }

                    if let error {
                        Text(error)
                            .foregroundStyle(.red)
                            .font(.footnote)
                            .listRowSeparator(.hidden)
                    }
                }
            }
            .listStyle(.plain)
            .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
            .overlay {
                if isSearching && tracks.isEmpty && playlists.isEmpty && albums.isEmpty && users.isEmpty {
                    ProgressView()
                } else if !hasSearched && query.isEmpty && recentSearches.isEmpty {
                    ContentUnavailableView("Search SoundCloud", systemImage: "magnifyingglass", description: Text("Find tracks, artists, playlists, and albums"))
                } else if hasSearched && !isSearching && tracks.isEmpty && playlists.isEmpty && albums.isEmpty && users.isEmpty && error == nil {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle("Search")
            .iOSRouteDestinations(controller: controller, nav: nav)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Tracks, artists, playlists, albums")
            .onChange(of: query) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasSearched = false
                    tracks = []
                    playlists = []
                    albums = []
                    users = []
                    error = nil
                }
            }
            .onSubmit(of: .search) {
                Task { await runSearch() }
            }
        }
    }

    private func runSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recordRecentSearch(trimmed)
        isSearching = true
        hasSearched = true
        error = nil
        defer { isSearching = false }

        do {
            async let trackPage = controller.api.searchTracks(query: trimmed, limit: 30)
            async let playlistPage = controller.api.searchPlaylists(query: trimmed, limit: 20)
            async let albumPage = controller.api.searchAlbums(query: trimmed, limit: 20)
            async let userPage = controller.api.searchUsers(query: trimmed, limit: 20)

            let tp = try await trackPage
            tracks = tp.collection
            tracksNextHref = tp.nextHref
            playlists = (try? await playlistPage.collection) ?? []
            albums = (try? await albumPage.collection) ?? []
            users = (try? await userPage.collection) ?? []
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func loadMoreTracks() async {
        guard let href = tracksNextHref else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        if let page = try? await controller.api.searchTracks(query: query, limit: 30, nextHref: href) {
            let existing = Set(tracks.map(\.id))
            tracks.append(contentsOf: page.collection.filter { !existing.contains($0.id) })
            tracksNextHref = page.nextHref
        }
    }

    private func recordRecentSearch(_ term: String) {
        recentSearches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        recentSearches.insert(term, at: 0)
        if recentSearches.count > 10 {
            recentSearches.removeLast(recentSearches.count - 10)
        }
        UserDefaults.standard.set(recentSearches, forKey: Self.recentKey)
    }
}

// MARK: - Downloads

struct iOSDownloadsView: View {
    let controller: AppController
    @Bindable var nav: iOSNavCoordinator

    var body: some View {
        let dl = controller.downloads
        let activeItems = dl.activeTrackItems
        let downloadedPlaylists = dl.sortedDownloadedPlaylists
        let downloadedTracks = dl.sortedDownloadedTracks
        let tracks = downloadedTracks.map(\.track)

        NavigationStack(path: $nav.downloadsPath) {
            List {
                if !tracks.isEmpty || !activeItems.isEmpty || !downloadedPlaylists.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(formatBytes(dl.totalBytesUsed)) of \(dl.storageLimit.label) used")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(tracks.count) tracks")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if dl.storageLimit != .unlimited {
                            ProgressView(value: min(max(dl.storageUsageFraction, 0), 1))
                                .tint(Color.accentColor)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))
                    .listRowSeparator(.hidden)
                }

                if !activeItems.isEmpty {
                    Section {
                        ForEach(activeItems, id: \.track.id) { item in
                            HStack(spacing: 12) {
                                iOSArtworkThumb(url: item.track.resolvedArtworkURL(size: .small), size: 46)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.track.title)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    switch item.state {
                                    case .downloading(let pct):
                                        ProgressView(value: pct)
                                    case .queued:
                                        Text("Queued…").font(.caption2).foregroundStyle(.secondary)
                                    default:
                                        EmptyView()
                                    }
                                }
                                Button {
                                    dl.cancelDownload(trackID: item.track.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.semibold))
                                        .frame(width: 24, height: 24)
                                }
                                .iOSGlassCircleButton(prominent: false)
                                .frame(minWidth: 44, minHeight: 44)
                            }
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                        }
                    } header: {
                        iOSSectionHeader(title: "Downloading (\(activeItems.count))")
                    }
                }

                if !downloadedPlaylists.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Playlists")
                            .font(.title3.weight(.bold))
                            .padding(.horizontal, 16)

                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 14) {
                                ForEach(downloadedPlaylists) { item in
                                    NavigationLink {
                                        iOSPlaylistDetailView(controller: controller, playlist: item.playlist, nav: nav)
                                    } label: {
                                        iOSPlaylistCard(playlist: item.playlist)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 14, trailing: 0))
                    .listRowSeparator(.hidden)
                }

                if !tracks.isEmpty {
                    iOSPlayShuffleBar(
                        onPlay: {
                            iOSHaptics.light()
                            if let first = tracks.first {
                                controller.audio.play(track: first, inContext: tracks, contextTitle: "Downloads")
                            }
                        },
                        onShuffle: {
                            iOSHaptics.light()
                            controller.audio.playShuffled(tracks: tracks, contextTitle: "Downloads")
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 12, trailing: 16))
                    .listRowSeparator(.hidden)

                    ForEach(tracks) { track in
                        iOSTrackRow(controller: controller, track: track, nav: nav) {
                            controller.audio.play(track: track, inContext: tracks, contextTitle: "Downloads")
                        }
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 58 }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            dl.removeDownloadedTrack(id: tracks[idx].id)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .iOSMiniPlayerInset(hasTrack: controller.audio.hasTrack)
            .overlay {
                if tracks.isEmpty && activeItems.isEmpty && downloadedPlaylists.isEmpty {
                    ContentUnavailableView(
                        "No Offline Tracks",
                        systemImage: "arrow.down.circle",
                        description: Text("Long-press any track or tap the download button in Now Playing to save it.")
                    )
                }
            }
            .navigationTitle("Downloads")
            .iOSRouteDestinations(controller: controller, nav: nav)
            .toolbar {
                if dl.hasActiveDownloads {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Cancel All") { dl.cancelAllActive() }
                    }
                }
            }
        }
    }
}

// MARK: - Settings

struct iOSSettingsView: View {
    let controller: AppController
    @Environment(\.dismiss) private var dismiss

    @AppStorage(PlaybackPersistence.resumeWindowKey) private var resumeWindowRaw = ResumeWindow.always.rawValue
    @State private var showSignOutConfirm = false
    @State private var showRemoveDownloadsConfirm = false

    var body: some View {
        NavigationStack {
            Form {
                if let user = controller.currentUser {
                    Section("Account") {
                        HStack(spacing: 12) {
                            iOSAvatarThumb(url: user.avatarURL(size: .small), size: 46)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(user.displayName).font(.headline)
                                Text("@\(user.username)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button("Refresh Session") {
                            Task { await controller.validateSession() }
                        }
                    }
                }

                Section("Playback") {
                    Toggle("Autoplay Related Tracks", isOn: Binding(
                        get: { controller.audio.queue.autoplayEnabled },
                        set: { controller.audio.setAutoplayEnabled($0) }
                    ))

                    Picker("Resume Playback", selection: $resumeWindowRaw) {
                        ForEach(ResumeWindow.allCases) { window in
                            Text(window.label).tag(window.rawValue)
                        }
                    }
                }

                Section("Offline Downloads") {
                    LabeledContent("Used", value: formatBytes(controller.downloads.totalBytesUsed))

                    Picker("Storage Limit", selection: Binding(
                        get: { controller.downloads.storageLimit },
                        set: { controller.downloads.storageLimit = $0 }
                    )) {
                        ForEach(OfflineStorageLimit.allCases) { limit in
                            Text(limit.label).tag(limit)
                        }
                    }

                    Toggle("Auto-Save Played Tracks", isOn: Binding(
                        get: { controller.downloads.autoSaveEnabled },
                        set: { controller.downloads.autoSaveEnabled = $0 }
                    ))

                    if controller.downloads.autoSaveEnabled {
                        Picker("Auto-Save Size Cap", selection: Binding(
                            get: { controller.downloads.autoSaveSizeCap },
                            set: { controller.downloads.autoSaveSizeCap = $0 }
                        )) {
                            ForEach(AutoSaveSizeCap.allCases) { cap in
                                Text(cap.label).tag(cap)
                            }
                        }
                    }
                }

                Section("Storage") {
                    Button("Clear Image & API Cache") {
                        Task { await controller.clearAllCaches() }
                    }
                    if !controller.downloads.downloadedTracks.isEmpty {
                        Button("Remove All Offline Downloads", role: .destructive) {
                            showRemoveDownloadsConfirm = true
                        }
                    }
                }

                Section {
                    Button("Sign Out", role: .destructive) {
                        showSignOutConfirm = true
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .confirmationDialog("Sign out of SoundCloud?", isPresented: $showSignOutConfirm, titleVisibility: .visible) {
                Button("Sign Out", role: .destructive) {
                    controller.signOut()
                    dismiss()
                }
            }
            .confirmationDialog("Remove all downloaded tracks and playlists?", isPresented: $showRemoveDownloadsConfirm, titleVisibility: .visible) {
                Button("Remove All Downloads", role: .destructive) {
                    controller.downloads.removeAllDownloads()
                }
            }
        }
    }
}
