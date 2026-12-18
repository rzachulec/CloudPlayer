#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import Foundation
import Nuke
import Observation
import OSLog

/// What the playlist editor sheet is for: a new playlist (optionally seeded with tracks) or editing one.
enum PlaylistEditorRequest: Identifiable {
    case create(tracks: [SCTrack])
    case edit(SCPlaylist)

    var id: String {
        switch self {
        case .create(let tracks): "create:\(tracks.map(\.id))"
        case .edit(let playlist): "edit:\(playlist.stableID)"
        }
    }
}

struct NativeToast: Identifiable, Equatable, Sendable {
    let id = UUID()
    let text: String
    let artworkURL: URL?
}

/// Central native application controller. Zero WebKit dependency.
@MainActor
@Observable
final class AppController {
    let sessionStore: SessionStore
    let api: SoundCloudAPI
    let cache: APICache
    let audio: AudioEngine
    let library: LibraryStore
    let playlists: PlaylistStore
    let downloads: DownloadStore
    let exporter: TrackExporter
    let router: AppRouter
#if os(macOS)
    let updater: AppUpdater
#endif
    let playbackPersistence: PlaybackPersistence

    private(set) var currentUser: SCUser?
    private(set) var isValidatingSession = false
    private(set) var lastError: String?
    private(set) var toast: NativeToast?
    @ObservationIgnored private let toastTimer = ToastTimer()
    private(set) var sessionHistory: [SCTrack] = []
    /// Set to show the New / Edit Playlist sheet (presented by the root view).
    var playlistEditor: PlaylistEditorRequest?
    /// Set to show the Save Audio File / Export Playlist sheet (presented by the root view).
    var exportRequest: ExportRequest?
    var focusTrack: SCTrack?
    var isFocusVisible = false
    var focusZoomAnimation = false
    /// Whether the main window is currently on screen and unoccluded; playback-driven views
    /// inside it drop their `audio.position` observation while hidden (e.g. in Mini Player).
    var isMainWindowVisible = true
    /// Whether the floating mini player panel is on screen and unoccluded.
    var isMiniPanelVisible = true
    var onFocusOverlayChanged: ((Bool) -> Void)?
    private var focusExitTask: Task<Void, Never>?

    var isFocusMode: Bool { isFocusVisible }

    func enterFocusMode(track: SCTrack? = nil, zoomFromCover: Bool = false) {
        guard let target = track ?? audio.currentTrack else { return }
        focusExitTask?.cancel()
        focusTrack = target
        focusZoomAnimation = zoomFromCover
        isFocusVisible = true
        onFocusOverlayChanged?(true)
    }

    func exitFocusMode(immediate: Bool = false) {
        guard isFocusVisible else { return }
        isFocusVisible = false
        focusExitTask?.cancel()
        focusExitTask = nil
        if immediate {
            focusTrack = nil
            focusZoomAnimation = false
            onFocusOverlayChanged?(false)
            return
        }
        focusExitTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled, let self, !self.isFocusVisible else { return }
            self.focusTrack = nil
            self.focusZoomAnimation = false
            self.onFocusOverlayChanged?(false)
        }
    }

    /// Tight sliding-window cache for timed comments (only keeps [previous, current, next, viewing]).
    private var trackCommentsCache: [Int: [SCComment]] = [:]
    private var trackCommentsInFlight: Set<Int> = []
    private var prefetchedArtURLs: Set<URL> = []
    private let imagePrefetcher: ImagePrefetcher
    private var prefetchTask: Task<Void, Never>?
    private var audioPriorityHandlerID: UUID?
    private var tokenRefreshLoop: Task<Void, Never>?
    private var lifecycleObservers: [NSObjectProtocol] = []

    /// Shared queue controlling network image fetches in `ImagePipeline.shared`; suspended
    /// while audio is actively resolving or buffering so disk/memory-cached artwork still
    /// renders immediately while uncached image downloads yield to the audio stream.
    private static let imageDataLoadingQueue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 3
        return q
    }()
    private static var hasConfiguredImagePipeline = false

    private static func configureImagePipelineIfNeeded() {
        guard !hasConfiguredImagePipeline else { return }
        hasConfiguredImagePipeline = true

        var config = ImagePipeline.Configuration.withDataCache(
            name: "local.cloudplayer.images",
            sizeLimit: 150 * 1024 * 1024
        )
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.networkServiceType = .background
        sessionConfig.httpMaximumConnectionsPerHost = 3
        sessionConfig.urlCache = nil
        config.dataLoader = DataLoader(configuration: sessionConfig)
        config.dataLoadingQueue = imageDataLoadingQueue
        ImagePipeline.shared = ImagePipeline(configuration: config)
    }

    private let logger = Logger(subsystem: "local.cloudplayer", category: "AppController")

    init(
        sessionStore: SessionStore? = nil,
        api: SoundCloudAPI? = nil,
        cache: APICache? = nil
    ) {
        Self.configureImagePipelineIfNeeded()
        let prefetcher = ImagePrefetcher(pipeline: ImagePipeline.shared, maxConcurrentRequestCount: 1)
        prefetcher.priority = .veryLow
        self.imagePrefetcher = prefetcher

        let store = sessionStore ?? SessionStore()
        let client = api ?? SoundCloudAPI()
        self.sessionStore = store
        self.api = client
        self.cache = cache ?? APICache()
        self.audio = AudioEngine(api: client)
        self.library = LibraryStore(api: client)
        self.playlists = PlaylistStore(api: client)
        let audioDownloader = AudioDownloader(api: client)
        self.downloads = DownloadStore(api: client, downloader: audioDownloader)
        self.exporter = TrackExporter(api: client, downloader: audioDownloader)
        self.router = AppRouter(initial: .likes)
#if os(macOS)
        self.updater = AppUpdater()
#endif
        self.playbackPersistence = PlaybackPersistence(audio: audio)
        self.audio.onTrackStarted = { [weak self] track in
            self?.recordTrackPlayed(track)
        }
        self.audio.localAudioURLProvider = { [weak self] trackID in
            self?.downloads.localAudioURL(for: trackID, markPlayed: true)
        }
        self.library.onMutationFailed = { [weak self] message in
            self?.showToast(message)
        }
        self.playlists.onToast = { [weak self] message, artworkURL in
            self?.showToast(message, artworkURL: artworkURL)
        }
        self.downloads.onToast = { [weak self] message, artworkURL in
            self?.showToast(message, artworkURL: artworkURL)
        }
        Task { [weak self] in
            let queue = Self.imageDataLoadingQueue
            let id = await AudioPriorityGate.shared.addStateHandler { prioritizing in
                queue.isSuspended = prioritizing
                prefetcher.isPaused = prioritizing
            }
            await MainActor.run {
                self?.audioPriorityHandlerID = id
            }
        }
    }

    func recordTrackPlayed(_ track: SCTrack) {
        sessionHistory.removeAll { $0.id == track.id }
        sessionHistory.insert(track, at: 0)
        if sessionHistory.count > 100 {
            sessionHistory.removeLast(sessionHistory.count - 100)
        }
        let trackID = track.id
        let playedAt = Date()
        Task(priority: .utility) { [weak self] in
            await AudioPriorityGate.shared.waitUntilAudioReady()
            guard !Task.isCancelled, let self else { return }
            await MainActor.run {
                self.downloads.recordPlayedTrack(track, playedAt: playedAt)
            }
            try? await self.api.recordPlayHistory(trackID: trackID)
        }
    }

    func start() {
        sessionStore.bootstrap()
        if sessionStore.state == .signedIn {
            playbackPersistence.start()
        }
        let store = sessionStore
        Task {
            await api.setOnClientIDUpdated { newID in
                Task { @MainActor in
                    store.updateClientID(newID)
                }
            }
            await api.setOnTokensRefreshed { access, refresh in
                Task { @MainActor in
                    store.updateTokens(accessToken: access, refreshToken: refresh)
                }
            }
            await api.setOnSessionRejected { [weak self] in
                Task { @MainActor in await self?.handleSessionRejected() }
            }
            await api.configure(session: store.session)
            if store.state == .signedIn {
                // fetchCurrentUser refreshes first if the stored token already expired.
                await validateSession()
            }
        }
        installLifecycleObservers()
#if os(macOS)
        updater.start()
#endif
    }

    // MARK: - Background token renewal

    /// SoundCloud access tokens live 24h. Renew ~15 min before expiry so the session never lapses
    /// while the app is running; a wake-from-sleep or app activation re-arms the timer immediately.
    private func scheduleTokenRefresh() {
        tokenRefreshLoop?.cancel()
        guard sessionStore.state == .signedIn else { return }
        tokenRefreshLoop = Task { [weak self] in
            var failureBackoff: TimeInterval = 60
            while !Task.isCancelled {
                guard let self, self.sessionStore.state == .signedIn else { return }
                guard let expiry = await self.api.accessTokenExpiry() else { return }
                let wait = expiry.timeIntervalSinceNow - 15 * 60
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(min(wait, 6 * 3600)))
                    continue
                }
                do {
                    try await self.api.refreshAccessToken()
                    failureBackoff = 60
                } catch SoundCloudAPIError.unauthenticated {
                    if expiry.timeIntervalSinceNow <= 0 {
                        self.logger.warning("Refresh token rejected and access token expired; signing out")
                        self.signOut(reason: SoundCloudAPIError.unauthenticated.localizedDescription)
                        return
                    }
                    // Still valid for a bit: retry later, then sign out when it actually lapses.
                    try? await Task.sleep(for: .seconds(max(60, min(expiry.timeIntervalSinceNow, 300))))
                } catch is CancellationError {
                    return
                } catch {
                    self.logger.notice("Token refresh failed (\(error.localizedDescription, privacy: .public)); retrying in \(Int(failureBackoff))s")
                    try? await Task.sleep(for: .seconds(failureBackoff))
                    failureBackoff = min(failureBackoff * 2, 15 * 60)
                }
            }
        }
    }

    private func installLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let rearm: @Sendable (Notification) -> Void = { [weak self] _ in
            Task { @MainActor in self?.scheduleTokenRefresh() }
        }
#if os(macOS)
        lifecycleObservers = [
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: rearm),
            NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main, using: rearm),
        ]
#elseif os(iOS)
        lifecycleObservers = [
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main, using: rearm),
            NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main, using: rearm),
        ]
#endif
    }

    /// A request got a 401 that token refresh couldn't fix. Confirm against `/me` before signing out,
    /// since a single 401 can also mean a private/removed resource.
    private func handleSessionRejected() async {
        guard sessionStore.state == .signedIn, !isValidatingSession else { return }
        await validateSession()
    }

    func handleAuthenticated(_ session: SoundCloudSession) {
        lastError = nil
        sessionStore.save(session)
        playbackPersistence.start()
        Task {
            await api.configure(session: session)
            await validateSession()
        }
    }

    func validateSession() async {
        guard sessionStore.state == .signedIn else { return }
        isValidatingSession = true
        lastError = nil
        defer { isValidatingSession = false }

        do {
            let user = try await api.fetchCurrentUser()
            currentUser = user
            sessionStore.updateUser(user)
            scheduleTokenRefresh()
            loadFollowedUsers(userID: user.id)
            playlists.reload(userID: user.id)
            loadLikedCollections()
            logger.info("Authenticated as \(user.username, privacy: .public) (id: \(user.id))")
        } catch let err as SoundCloudAPIError where err == .unauthenticated {
            logger.warning("Stored SoundCloud session rejected (401); signing out")
            signOut(reason: err.localizedDescription)
        } catch {
            logger.error("Session validation failed: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            // Offline at launch etc.: keep the session and keep renewing it in the background.
            scheduleTokenRefresh()
        }
    }

    /// Seeds follow state so profile Follow buttons are right without first opening the Following screen.
    private func loadFollowedUsers(userID: Int) {
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await AudioPriorityGate.shared.waitUntilAudioReady()
            guard !Task.isCancelled else { return }
            do {
                let ids = try await self.api.fetchAllFollowingIDs(userID: userID)
                guard self.sessionStore.state == .signedIn else { return }
                self.library.registerFollowedUserIDs(ids)
            } catch {
                self.logger.notice("Couldn't load followed users: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Seeds which playlists / albums / stations are liked, for their Like buttons.
    private func loadLikedCollections() {
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await AudioPriorityGate.shared.waitUntilAudioReady()
            guard !Task.isCancelled else { return }
            do {
                let ids = try await self.api.fetchLikedCollectionIDs()
                guard self.sessionStore.state == .signedIn else { return }
                self.library.registerLikedCollectionIDs(ids)
            } catch {
                self.logger.notice("Couldn't load liked playlists: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func toggleLike(_ playlist: SCPlaylist) {
        let willLike = !library.isLiked(playlist)
        library.toggleLike(playlist: playlist, userID: currentUser?.id ?? sessionStore.session?.userID)
        showToast(
            willLike ? "Saved “\(playlist.title)” to your library" : "Removed “\(playlist.title)” from your library",
            artworkURL: playlist.resolvedArtworkURL(size: .small)
        )
    }

    func toggleLike(_ track: SCTrack) {
        let willLike = !library.isLiked(track.id)
        library.toggleLike(trackID: track.id, userID: currentUser?.id ?? sessionStore.session?.userID)
        showToast(
            willLike ? "Saved “\(track.title)” to Likes" : "Removed “\(track.title)” from Likes",
            artworkURL: track.resolvedArtworkURL(size: .small)
        )
    }

    func toggleLikeCurrentTrack() {
        guard let track = audio.currentTrack else { return }
        toggleLike(track)
    }

    func isCurrentTrackLiked() -> Bool {
        guard let track = audio.currentTrack else { return false }
        return library.isLiked(track.id)
    }

    func showToast(_ text: String, artworkURL: URL? = nil, duration: TimeInterval = 3.2) {
        if UserDefaults.standard.object(forKey: "cp.showToasts") as? Bool == false {
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let t = NativeToast(text: trimmed, artworkURL: artworkURL)
        toast = t
        toastTimer.start(after: duration) { [weak self] in
            if self?.toast?.id == t.id {
                self?.toast = nil
            }
        }
    }

    func dismissToast() {
        toastTimer.cancel()
        toast = nil
    }

    /// Pauses auto-dismiss while the toast is hovered or its context menu is open.
    func setToastHeld(_ held: Bool) {
        if held {
            toastTimer.hold()
        } else {
            toastTimer.release()
        }
    }

    func clearAllCaches() async {
        await cache.clearAll()
        trackCommentsCache.removeAll()
        ImagePipeline.shared.cache.removeAll()
        URLCache.shared.removeAllCachedResponses()
        showToast("Cleared cached data")
    }

    func cachedComments(for trackID: Int) -> [SCComment]? {
        trackCommentsCache[trackID]
    }

    func loadComments(for track: SCTrack, priority: SoundCloudAPI.RequestPriority = .normal) async -> [SCComment] {
        if let existing = trackCommentsCache[track.id] {
            return existing
        }
        let comments = (try? await api.fetchTrackComments(trackID: track.id, limit: 80, priority: priority))?.collection ?? []
        trackCommentsCache[track.id] = comments
        pruneTrackCache()
        let avatarURLs = comments.prefix(34).compactMap { $0.user?.avatarURL(size: .small) }
        if !avatarURLs.isEmpty {
            imagePrefetcher.startPrefetching(with: avatarURLs)
        }
        return comments
    }

    /// Pre-fetches only above-the-fold data (artwork, waveform, timed comments) for [previous, next]
    /// and flushes any older cached tracks outside the active window to keep memory minimal.
    /// Deferred until the current track's audio stream has buffered so prefetches never starve playback.
    func prefetchAdjacentTracks() {
        prefetchTask?.cancel()
        pruneTrackCache()

        prefetchTask = Task(priority: .utility) { [weak self] in
            await AudioPriorityGate.shared.waitUntilAudioReady()
            guard !Task.isCancelled, let self else { return }

            let neighbors = [self.audio.queue.nextUpPreview, self.audio.queue.history.last].compactMap { $0 }

            let nextArtURLs = Set(neighbors.compactMap { $0.resolvedArtworkURL(size: .large) })
            let staleURLs = Array(self.prefetchedArtURLs.subtracting(nextArtURLs))
            if !staleURLs.isEmpty {
                self.imagePrefetcher.stopPrefetching(with: staleURLs)
            }
            let newURLs = Array(nextArtURLs.subtracting(self.prefetchedArtURLs))
            if !newURLs.isEmpty {
                self.imagePrefetcher.startPrefetching(with: newURLs)
            }
            self.prefetchedArtURLs = nextArtURLs

            for track in neighbors {
                if let wfURL = track.waveformURL {
                    Task(priority: .utility) { _ = await WaveformCache.shared.waveform(for: wfURL) }
                }
                if self.trackCommentsCache[track.id] == nil && !self.trackCommentsInFlight.contains(track.id) {
                    self.trackCommentsInFlight.insert(track.id)
                    Task(priority: .utility) { [weak self] in
                        guard let self else { return }
                        _ = await self.loadComments(for: track, priority: .low)
                        self.trackCommentsInFlight.remove(track.id)
                    }
                }
            }
        }
    }

    private func pruneTrackCache() {
        var keep = Set<Int>()
        if let cur = audio.currentTrack?.id { keep.insert(cur) }
        if let next = audio.queue.nextUpPreview?.id { keep.insert(next) }
        if let prev = audio.queue.history.last?.id { keep.insert(prev) }
        if case .track(let viewing) = router.current { keep.insert(viewing.id) }
        trackCommentsCache = trackCommentsCache.filter { keep.contains($0.key) }
    }

    func signOut(reason: String? = nil) {
        tokenRefreshLoop?.cancel()
        tokenRefreshLoop = nil
        prefetchTask?.cancel()
        prefetchTask = nil
        audio.shutdown()
        downloads.cancelAllActive()
        library.reset()
        playlists.reset()
        playlistEditor = nil
        exportRequest = nil
#if os(macOS)
        FollowWebBridge.forgetDeviceCookie()
#endif
        router.reset(to: .likes)
        trackCommentsCache.removeAll()
        trackCommentsInFlight.removeAll()
        if !prefetchedArtURLs.isEmpty {
            imagePrefetcher.stopPrefetching(with: Array(prefetchedArtURLs))
            prefetchedArtURLs.removeAll()
        }
        currentUser = nil
        lastError = reason
        dismissToast()
        playbackPersistence.clear()
        sessionStore.signOut()
        Task {
            await api.configure(session: nil)
            await cache.clearAll()
        }
    }

    func shutdown() {
        prefetchTask?.cancel()
        prefetchTask = nil
        if let id = audioPriorityHandlerID {
            audioPriorityHandlerID = nil
            Task { await AudioPriorityGate.shared.removeStateHandler(id) }
        }
        if sessionStore.state == .signedIn {
            playbackPersistence.saveNow()
        }
        downloads.cancelAllActive()
        audio.shutdown()
    }
}
