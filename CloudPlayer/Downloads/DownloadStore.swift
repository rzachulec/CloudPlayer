import Foundation
import Observation
import OSLog

/// Manages in-app offline downloads of individual tracks and playlists, with atomic manifest
/// persistence, track deduplication, disk space limits, and bounded concurrency.
@MainActor
@Observable
final class DownloadStore {
    static let storageLimitKey = "cp.downloads.storageLimitBytes"
    static let maxConcurrentKey = "cp.downloads.maxConcurrent"
    static let autoSaveEnabledKey = "cp.downloads.autoSaveEnabled"
    static let autoSaveTrackLimitKey = "cp.downloads.autoSaveTrackLimit"
    static let autoSaveSizeCapKey = "cp.downloads.autoSaveSizeCapBytes"

    static let autoSaveTrackLimitOptions = [10, 20, 30, 50, 100, 200]

    /// Persisted offline tracks keyed by `SCTrack.id`.
    private(set) var downloadedTracks: [Int: DownloadedTrack] = [:]
    /// Persisted offline playlists keyed by `SCPlaylist.stableID`.
    private(set) var downloadedPlaylists: [String: DownloadedPlaylist] = [:]

    /// Live active download states (queued / downloading / failed) for tracks not yet complete.
    private(set) var activeStates: [Int: TrackDownloadState] = [:]
    /// Tracks currently in the queue or downloading (for displaying in DownloadsView).
    private(set) var pendingTrackMetadata: [Int: SCTrack] = [:]
    /// Playlists currently resolving their track lists from the API before enqueueing.
    private(set) var resolvingPlaylistIDs: Set<String> = []

    /// Disk space cap (in bytes; 0 = unlimited). Backed by UserDefaults.
    var storageLimit: OfflineStorageLimit {
        didSet {
            defaults.set(storageLimit.rawValue, forKey: Self.storageLimitKey)
        }
    }

    /// Max simultaneous track downloads (1...5). Backed by UserDefaults.
    var maxConcurrentDownloads: Int {
        didSet {
            let clamped = min(max(maxConcurrentDownloads, 1), 5)
            if clamped != maxConcurrentDownloads { maxConcurrentDownloads = clamped; return }
            defaults.set(clamped, forKey: Self.maxConcurrentKey)
            pumpQueue()
        }
    }

    /// Automatically download recently played tracks for offline playback.
    var autoSaveEnabled: Bool {
        didSet {
            defaults.set(autoSaveEnabled, forKey: Self.autoSaveEnabledKey)
        }
    }

    /// Maximum number of recently played tracks kept by auto-save.
    var autoSaveTrackLimit: Int {
        didSet {
            let clamped = min(max(autoSaveTrackLimit, 1), 500)
            if clamped != autoSaveTrackLimit { autoSaveTrackLimit = clamped; return }
            defaults.set(clamped, forKey: Self.autoSaveTrackLimitKey)
            pruneAutoSavedTracks()
        }
    }

    /// Maximum disk space used by auto-saved tracks.
    var autoSaveSizeCap: AutoSaveSizeCap {
        didSet {
            defaults.set(autoSaveSizeCap.rawValue, forKey: Self.autoSaveSizeCapKey)
            pruneAutoSavedTracks()
        }
    }

    /// Optional byte-level override for unit tests (production uses `autoSaveSizeCap.byteCap`).
    var autoSaveByteCapOverride: Int64? {
        didSet { pruneAutoSavedTracks() }
    }

    /// Optional toast callback wired by `AppController`.
    var onToast: ((String, URL?) -> Void)?

    let directory: URL
    let audioDirectory: URL
    private let manifestURL: URL
    private let api: SoundCloudAPI
    private let downloader: AudioDownloader
    private let defaults: UserDefaults
    private let fileManager: FileManager
    private let logger = Logger(subsystem: "local.cloudplayer", category: "DownloadStore")

    /// FIFO queue of track IDs waiting for a download slot.
    private var downloadQueue: [Int] = []
    /// Tracks that should be marked `isStandalone = true` when finished.
    private var standaloneIntent: Set<Int> = []
    /// Tracks that were queued by the auto-save recently played feature (with play timestamp).
    private var autoSaveIntent: [Int: Date] = [:]
    /// Active download tasks keyed by track ID.
    private var inFlightTasks: [Int: Task<Void, Never>] = [:]
    /// Playlist resolution tasks keyed by playlist `stableID`.
    private var playlistTasks: [String: Task<Void, Never>] = [:]

    init(
        api: SoundCloudAPI,
        downloader: AudioDownloader? = nil,
        directory: URL? = nil,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) {
        self.api = api
        self.downloader = downloader ?? AudioDownloader(api: api)
        self.defaults = defaults
        self.fileManager = fileManager

        if let directory {
            self.directory = directory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = appSupport.appendingPathComponent("CloudPlayer/Downloads", isDirectory: true)
        }
        self.audioDirectory = self.directory.appendingPathComponent("audio", isDirectory: true)
        self.manifestURL = self.directory.appendingPathComponent("manifest.json")

        if let savedLimit = defaults.object(forKey: Self.storageLimitKey) as? Int64,
           let parsed = OfflineStorageLimit(rawValue: savedLimit) {
            self.storageLimit = parsed
        } else if let savedInt = defaults.object(forKey: Self.storageLimitKey) as? Int,
                  let parsed = OfflineStorageLimit(rawValue: Int64(savedInt)) {
            self.storageLimit = parsed
        } else {
            self.storageLimit = .gb5
        }

        let savedConcurrency = defaults.integer(forKey: Self.maxConcurrentKey)
        self.maxConcurrentDownloads = savedConcurrency > 0 ? min(max(savedConcurrency, 1), 5) : 3

        self.autoSaveEnabled = defaults.bool(forKey: Self.autoSaveEnabledKey)
        let savedAutoLimit = defaults.integer(forKey: Self.autoSaveTrackLimitKey)
        self.autoSaveTrackLimit = savedAutoLimit > 0 ? min(max(savedAutoLimit, 1), 500) : 25
        if let savedAutoCap = defaults.object(forKey: Self.autoSaveSizeCapKey) as? Int64,
           let parsedCap = AutoSaveSizeCap(rawValue: savedAutoCap) {
            self.autoSaveSizeCap = parsedCap
        } else if let savedAutoCapInt = defaults.object(forKey: Self.autoSaveSizeCapKey) as? Int,
                  let parsedCap = AutoSaveSizeCap(rawValue: Int64(savedAutoCapInt)) {
            self.autoSaveSizeCap = parsedCap
        } else {
            self.autoSaveSizeCap = .mb500
        }

        loadManifest()
    }

    // MARK: - Computed Properties

    var totalBytesUsed: Int64 {
        downloadedTracks.values.reduce(0) { $0 + $1.fileSize }
    }

    /// Tracks that exist solely because of auto-save (not standalone and not in any downloaded playlist).
    var autoSavedOnlyTracks: [DownloadedTrack] {
        downloadedTracks.values
            .filter { $0.isAutoSaved && !$0.isStandalone && !isReferencedByAnyPlaylist(trackID: $0.id) }
            .sorted { ($0.lastPlayedAt ?? $0.downloadedAt) > ($1.lastPlayedAt ?? $1.downloadedAt) }
    }

    var autoSavedBytesUsed: Int64 {
        autoSavedOnlyTracks.reduce(0) { $0 + $1.fileSize }
    }

    private var effectiveAutoSaveByteCap: Int64? {
        autoSaveByteCapOverride ?? autoSaveSizeCap.byteCap
    }

    var storageUsageFraction: Double {
        guard let cap = storageLimit.byteCap, cap > 0 else { return 0 }
        return min(max(Double(totalBytesUsed) / Double(cap), 0), 1)
    }

    var isStorageLimitReached: Bool {
        guard let cap = storageLimit.byteCap else { return false }
        return totalBytesUsed >= cap
    }

    var activeDownloadCount: Int {
        activeStates.values.filter(\.isActive).count + resolvingPlaylistIDs.count
    }

    var hasActiveDownloads: Bool {
        activeDownloadCount > 0
    }

    /// All downloaded tracks sorted newest-downloaded first.
    var sortedDownloadedTracks: [DownloadedTrack] {
        downloadedTracks.values.sorted { $0.downloadedAt > $1.downloadedAt }
    }

    /// All downloaded playlists sorted newest-downloaded first.
    var sortedDownloadedPlaylists: [DownloadedPlaylist] {
        downloadedPlaylists.values.sorted { $0.downloadedAt > $1.downloadedAt }
    }

    /// Tracks that are currently queued, downloading, or failed.
    var activeTrackItems: [(track: SCTrack, state: TrackDownloadState)] {
        activeStates.compactMap { id, state in
            guard let track = pendingTrackMetadata[id] else { return nil }
            return (track, state)
        }
        .sorted { lhs, rhs in
            // Downloading first, then queued, then failed
            rank(lhs.state) < rank(rhs.state)
        }
    }

    private func rank(_ state: TrackDownloadState) -> Int {
        switch state {
        case .downloading: 0
        case .queued: 1
        case .failed: 2
        default: 3
        }
    }

    // MARK: - Querying State

    func state(forTrackID id: Int) -> TrackDownloadState {
        if let active = activeStates[id] {
            return active
        }
        if let entry = downloadedTracks[id], fileExists(for: entry) {
            return .downloaded(fileSize: entry.fileSize)
        }
        return .notDownloaded
    }

    func isTrackDownloaded(_ id: Int) -> Bool {
        if let entry = downloadedTracks[id] {
            return fileExists(for: entry)
        }
        return false
    }

    func state(for playlist: SCPlaylist) -> PlaylistDownloadState {
        let stableID = playlist.stableID
        if resolvingPlaylistIDs.contains(stableID) {
            return .resolving
        }
        guard let saved = downloadedPlaylists[stableID] else {
            return .notDownloaded
        }
        let ids = saved.trackIDs
        guard !ids.isEmpty else { return .downloaded(trackCount: 0) }

        var completedCount = 0
        var activeCount = 0
        var totalProgress = 0.0

        for id in ids {
            switch state(forTrackID: id) {
            case .downloaded:
                completedCount += 1
                totalProgress += 1.0
            case .downloading(let p):
                activeCount += 1
                totalProgress += p
            case .queued:
                activeCount += 1
            case .notDownloaded, .failed:
                break
            }
        }

        if activeCount > 0 {
            return .downloading(
                completed: completedCount,
                total: ids.count,
                progress: totalProgress / Double(ids.count)
            )
        }
        if completedCount == ids.count {
            return .downloaded(trackCount: ids.count)
        }
        if completedCount > 0 {
            return .partial(downloaded: completedCount, total: ids.count)
        }
        return .notDownloaded
    }

    /// Returns the local audio file URL if the track is downloaded and present on disk.
    func localAudioURL(for trackID: Int, markPlayed: Bool = false) -> URL? {
        guard var entry = downloadedTracks[trackID] else { return nil }
        let url = audioDirectory.appendingPathComponent(entry.fileName)
        guard fileManager.fileExists(atPath: url.path) else {
            // File was removed externally; clean up stale manifest entry.
            downloadedTracks[trackID] = nil
            saveManifest()
            return nil
        }
        if markPlayed {
            entry.lastPlayedAt = Date()
            downloadedTracks[trackID] = entry
            saveManifest()
        }
        return url
    }

    /// Returns the ordered downloaded `SCTrack` objects for an offline playlist.
    func offlineTracks(for playlist: SCPlaylist) -> [SCTrack] {
        guard let saved = downloadedPlaylists[playlist.stableID] else { return [] }
        return saved.trackIDs.compactMap { downloadedTracks[$0]?.track }
    }

    // MARK: - Enqueue Downloads

    func download(track: SCTrack) {
        if let existing = downloadedTracks[track.id], fileExists(for: existing) {
            if !existing.isStandalone {
                var updated = existing
                updated.isStandalone = true
                downloadedTracks[track.id] = updated
                saveManifest()
            }
            return
        }

        if let cap = storageLimit.byteCap, totalBytesUsed >= cap {
            let err = AudioDownloadError.storageLimitExceeded(used: totalBytesUsed, limit: cap)
            activeStates[track.id] = .failed(err.localizedDescription)
            pendingTrackMetadata[track.id] = track
            onToast?(err.localizedDescription, track.resolvedArtworkURL(size: .small))
            return
        }

        standaloneIntent.insert(track.id)
        enqueueTrack(track)
        onToast?("Downloading “\(track.title)”", track.resolvedArtworkURL(size: .small))
        pumpQueue()
    }

    /// Called whenever playback starts for `track`. Updates its recency timestamp and, when
    /// `autoSaveEnabled` is on, silently downloads it in the background within the auto-save cap.
    func recordPlayedTrack(_ track: SCTrack, playedAt: Date = Date()) {
        if var existing = downloadedTracks[track.id], fileExists(for: existing) {
            existing.lastPlayedAt = playedAt
            downloadedTracks[track.id] = existing
            saveManifest()
            return
        }

        guard autoSaveEnabled, !track.isBlocked else { return }

        autoSaveIntent[track.id] = playedAt
        enqueueTrack(track)
        pumpQueue()
    }

    /// Removes only tracks that were saved by auto-save (preserving standalone and playlist downloads).
    func clearAutoSavedTracks() {
        let victims = autoSavedOnlyTracks
        guard !victims.isEmpty else { return }
        for entry in victims {
            deleteAudioFile(for: entry)
            downloadedTracks[entry.id] = nil
        }
        saveManifest()
        onToast?("Cleared \(victims.count) auto-saved track\(victims.count == 1 ? "" : "s")", nil)
    }

    func download(playlist: SCPlaylist, resolvedTracks: [SCTrack]? = nil) {
        let stableID = playlist.stableID
        if let cap = storageLimit.byteCap, totalBytesUsed >= cap {
            let err = AudioDownloadError.storageLimitExceeded(used: totalBytesUsed, limit: cap)
            onToast?(err.localizedDescription, playlist.resolvedArtworkURL(size: .small))
            return
        }

        if let resolvedTracks, !resolvedTracks.isEmpty {
            beginPlaylistDownload(playlist: playlist, tracks: resolvedTracks)
            return
        }

        guard !resolvingPlaylistIDs.contains(stableID) else { return }
        resolvingPlaylistIDs.insert(stableID)

        playlistTasks[stableID]?.cancel()
        playlistTasks[stableID] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.resolvingPlaylistIDs.remove(stableID)
                self.playlistTasks[stableID] = nil
            }
            do {
                let tracks = try await self.api.resolveTracks(for: playlist)
                guard !Task.isCancelled else { return }
                if tracks.isEmpty {
                    self.onToast?("No tracks found in “\(playlist.title)”", playlist.resolvedArtworkURL(size: .small))
                    return
                }
                self.beginPlaylistDownload(playlist: playlist, tracks: tracks)
            } catch is CancellationError {
                return
            } catch {
                self.logger.error("Failed to resolve playlist \(stableID, privacy: .public) for download: \(error.localizedDescription, privacy: .public)")
                self.onToast?("Couldn't download “\(playlist.title)”: \(error.localizedDescription)", playlist.resolvedArtworkURL(size: .small))
            }
        }
    }

    private func beginPlaylistDownload(playlist: SCPlaylist, tracks: [SCTrack]) {
        let stableID = playlist.stableID
        let entry = DownloadedPlaylist(
            playlist: playlist,
            trackIDs: tracks.map(\.id),
            downloadedAt: downloadedPlaylists[stableID]?.downloadedAt ?? Date()
        )
        downloadedPlaylists[stableID] = entry
        saveManifest()

        var newlyQueued = 0
        for track in tracks {
            if !isTrackDownloaded(track.id) {
                enqueueTrack(track)
                newlyQueued += 1
            }
        }

        if newlyQueued > 0 {
            onToast?(
                "Downloading “\(playlist.title)” (\(newlyQueued) track\(newlyQueued == 1 ? "" : "s"))",
                playlist.resolvedArtworkURL(size: .small)
            )
            pumpQueue()
        } else {
            onToast?("“\(playlist.title)” is already downloaded", playlist.resolvedArtworkURL(size: .small))
        }
    }

    func retry(trackID: Int) {
        guard let track = pendingTrackMetadata[trackID] else {
            activeStates[trackID] = nil
            return
        }
        retry(track: track)
    }

    func retry(track: SCTrack) {
        let trackID = track.id
        pendingTrackMetadata[trackID] = track
        if let cap = storageLimit.byteCap, totalBytesUsed >= cap, autoSavedOnlyTracks.isEmpty {
            let err = AudioDownloadError.storageLimitExceeded(used: totalBytesUsed, limit: cap)
            activeStates[trackID] = .failed(err.localizedDescription)
            onToast?(err.localizedDescription, track.resolvedArtworkURL(size: .small))
            return
        }
        inFlightTasks[trackID]?.cancel()
        inFlightTasks[trackID] = nil
        if !isReferencedByAnyPlaylist(trackID: trackID) {
            standaloneIntent.insert(trackID)
        }
        activeStates[trackID] = .queued
        if !downloadQueue.contains(trackID) {
            downloadQueue.append(trackID)
        }
        pumpQueue()
    }

    // MARK: - Cancel & Remove

    func cancelDownload(trackID: Int) {
        inFlightTasks[trackID]?.cancel()
        inFlightTasks[trackID] = nil
        downloadQueue.removeAll { $0 == trackID }
        activeStates[trackID] = nil
        pendingTrackMetadata[trackID] = nil
        standaloneIntent.remove(trackID)
        autoSaveIntent[trackID] = nil
        pumpQueue()
    }

    func cancelDownload(playlist: SCPlaylist) {
        let stableID = playlist.stableID
        playlistTasks[stableID]?.cancel()
        playlistTasks[stableID] = nil
        resolvingPlaylistIDs.remove(stableID)

        if let saved = downloadedPlaylists[stableID] {
            for id in saved.trackIDs {
                if !isTrackDownloaded(id) && !isReferencedByOtherPlaylist(trackID: id, excluding: stableID) && !standaloneIntent.contains(id) {
                    cancelDownload(trackID: id)
                }
            }
            // If zero tracks finished, remove the playlist entry too.
            let anyDownloaded = saved.trackIDs.contains { isTrackDownloaded($0) }
            if !anyDownloaded {
                downloadedPlaylists[stableID] = nil
                saveManifest()
            }
        }
    }

    func cancelAllActive() {
        for task in playlistTasks.values { task.cancel() }
        playlistTasks.removeAll()
        resolvingPlaylistIDs.removeAll()

        for task in inFlightTasks.values { task.cancel() }
        inFlightTasks.removeAll()
        downloadQueue.removeAll()
        activeStates.removeAll()
        pendingTrackMetadata.removeAll()
        standaloneIntent.removeAll()
        autoSaveIntent.removeAll()
    }

    /// Removes a single downloaded track. If it's also part of a downloaded playlist,
    /// passing `forceDeleteFile: true` removes the audio file immediately; otherwise it only
    /// clears `isStandalone` if another playlist still references it.
    func removeDownloadedTrack(id: Int, forceDeleteFile: Bool = true) {
        cancelDownload(trackID: id)
        guard let entry = downloadedTracks[id] else { return }

        if !forceDeleteFile && isReferencedByAnyPlaylist(trackID: id) {
            var updated = entry
            updated.isStandalone = false
            downloadedTracks[id] = updated
            saveManifest()
            return
        }

        deleteAudioFile(for: entry)
        downloadedTracks[id] = nil
        saveManifest()
        onToast?("Removed “\(entry.track.title)” from Downloads", entry.track.resolvedArtworkURL(size: .small))
    }

    /// Removes a downloaded playlist and deletes any tracks that are not standalone and not
    /// referenced by another downloaded playlist.
    func removeDownloadedPlaylist(stableID: String) {
        playlistTasks[stableID]?.cancel()
        playlistTasks[stableID] = nil
        resolvingPlaylistIDs.remove(stableID)

        guard let removed = downloadedPlaylists.removeValue(forKey: stableID) else { return }

        for trackID in removed.trackIDs {
            if !isReferencedByAnyPlaylist(trackID: trackID) {
                if !standaloneIntent.contains(trackID) && activeStates[trackID] != nil {
                    cancelDownload(trackID: trackID)
                }
                if let entry = downloadedTracks[trackID], !entry.isStandalone {
                    deleteAudioFile(for: entry)
                    downloadedTracks[trackID] = nil
                }
            }
        }

        saveManifest()
        onToast?("Removed “\(removed.playlist.title)” from Downloads", removed.playlist.resolvedArtworkURL(size: .small))
    }

    func removeAllDownloads() {
        cancelAllActive()
        downloadedTracks.removeAll()
        downloadedPlaylists.removeAll()
        try? fileManager.removeItem(at: audioDirectory)
        saveManifest()
        onToast?("Removed all offline downloads", nil)
    }

    // MARK: - Queue Execution

    private func enqueueTrack(_ track: SCTrack) {
        let id = track.id
        pendingTrackMetadata[id] = track
        if case .downloading = activeStates[id] { return }
        if case .queued = activeStates[id] { return }
        activeStates[id] = .queued
        if !downloadQueue.contains(id) {
            downloadQueue.append(id)
        }
    }

    private func pumpQueue() {
        while inFlightTasks.count < maxConcurrentDownloads, !downloadQueue.isEmpty {
            let nextID = downloadQueue.removeFirst()
            guard let track = pendingTrackMetadata[nextID] else {
                activeStates[nextID] = nil
                continue
            }

            if let cap = storageLimit.byteCap, totalBytesUsed >= cap, autoSavedOnlyTracks.isEmpty {
                let err = AudioDownloadError.storageLimitExceeded(used: totalBytesUsed, limit: cap)
                let wasAutoOnly = autoSaveIntent.removeValue(forKey: nextID) != nil
                    && !standaloneIntent.contains(nextID)
                    && !isReferencedByAnyPlaylist(trackID: nextID)
                if wasAutoOnly {
                    activeStates[nextID] = nil
                    pendingTrackMetadata[nextID] = nil
                } else {
                    activeStates[nextID] = .failed(err.localizedDescription)
                }
                continue
            }

            activeStates[nextID] = .downloading(progress: 0)
            let audioDir = audioDirectory
            let downloader = self.downloader

            inFlightTasks[nextID] = Task { [weak self] in
                guard let self else { return }
                do {
                    let result = try await downloader.downloadTrack(
                        track,
                        toDirectory: audioDir,
                        baseName: String(track.id),
                        preferredFormat: .original,
                        overwriteExisting: true
                    ) { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, case .downloading = self.activeStates[nextID] else { return }
                            self.activeStates[nextID] = .downloading(progress: progress)
                        }
                    }

                    guard !Task.isCancelled else {
                        try? self.fileManager.removeItem(at: result.url)
                        return
                    }

                    // Enforce storage limit after measuring final file size.
                    // Evict oldest auto-saved-only tracks first if that frees enough space.
                    if let cap = self.storageLimit.byteCap, self.totalBytesUsed + result.fileSize > cap {
                        self.evictAutoSavedToFit(incomingBytes: result.fileSize, withinOverallCap: cap)
                    }

                    if let cap = self.storageLimit.byteCap, self.totalBytesUsed + result.fileSize > cap {
                        try? self.fileManager.removeItem(at: result.url)
                        let err = AudioDownloadError.storageLimitExceeded(used: self.totalBytesUsed, limit: cap)
                        let wasAutoOnly = self.autoSaveIntent.removeValue(forKey: nextID) != nil
                            && !self.standaloneIntent.contains(nextID)
                            && !self.isReferencedByAnyPlaylist(trackID: nextID)
                        if wasAutoOnly {
                            // Fail silently for background auto-save when overall cap is full of explicit downloads.
                            self.activeStates[nextID] = nil
                            self.pendingTrackMetadata[nextID] = nil
                        } else {
                            self.activeStates[nextID] = .failed(err.localizedDescription)
                            self.onToast?(err.localizedDescription, track.resolvedArtworkURL(size: .small))
                        }
                        self.inFlightTasks[nextID] = nil
                        self.pumpQueue()
                        return
                    }

                    let isStandalone = self.standaloneIntent.remove(nextID) != nil
                        || (self.downloadedTracks[nextID]?.isStandalone ?? false)
                    let autoPlayedAt = self.autoSaveIntent.removeValue(forKey: nextID)
                    let isAutoSaved = autoPlayedAt != nil || (self.downloadedTracks[nextID]?.isAutoSaved ?? false)
                    let entry = DownloadedTrack(
                        track: track,
                        fileName: result.url.lastPathComponent,
                        fileExtension: result.fileExtension,
                        fileSize: result.fileSize,
                        downloadedAt: Date(),
                        lastPlayedAt: autoPlayedAt ?? self.downloadedTracks[nextID]?.lastPlayedAt,
                        isStandalone: isStandalone,
                        isAutoSaved: isAutoSaved
                    )
                    self.downloadedTracks[nextID] = entry
                    self.activeStates[nextID] = nil
                    self.pendingTrackMetadata[nextID] = nil
                    self.inFlightTasks[nextID] = nil
                    self.pruneAutoSavedTracks(saveAfter: false)
                    self.saveManifest()
                    self.pumpQueue()
                } catch is CancellationError {
                    self.inFlightTasks[nextID] = nil
                    return
                } catch let urlError as URLError where urlError.code == .cancelled {
                    self.inFlightTasks[nextID] = nil
                    return
                } catch {
                    if Task.isCancelled {
                        self.inFlightTasks[nextID] = nil
                        return
                    }
                    self.logger.error("Download failed for track \(nextID): \(error.localizedDescription, privacy: .public)")
                    let wasAutoOnly = self.autoSaveIntent.removeValue(forKey: nextID) != nil
                        && !self.standaloneIntent.contains(nextID)
                        && !self.isReferencedByAnyPlaylist(trackID: nextID)
                    if wasAutoOnly {
                        self.activeStates[nextID] = nil
                        self.pendingTrackMetadata[nextID] = nil
                    } else {
                        self.activeStates[nextID] = .failed(error.localizedDescription)
                    }
                    self.inFlightTasks[nextID] = nil
                    self.pumpQueue()
                }
            }
        }
    }

    // MARK: - Auto-Save Pruning

    /// Enforces `autoSaveTrackLimit` and `autoSaveSizeCap` on auto-saved-only tracks,
    /// keeping the most recently played tracks and never touching standalone or playlist downloads.
    func pruneAutoSavedTracks(saveAfter: Bool = true) {
        let candidates = autoSavedOnlyTracks // already sorted newest-played first
        guard !candidates.isEmpty else { return }

        let maxCount = autoSaveTrackLimit
        let byteCap = effectiveAutoSaveByteCap

        var keptCount = 0
        var keptBytes: Int64 = 0
        var removedAny = false

        for entry in candidates {
            let fitsCount = keptCount < maxCount
            let fitsSize = byteCap.map { keptBytes + entry.fileSize <= $0 } ?? true
            if fitsCount && fitsSize {
                keptCount += 1
                keptBytes += entry.fileSize
            } else {
                deleteAudioFile(for: entry)
                downloadedTracks[entry.id] = nil
                removedAny = true
            }
        }

        if removedAny && saveAfter {
            saveManifest()
        }
    }

    private func evictAutoSavedToFit(incomingBytes: Int64, withinOverallCap cap: Int64) {
        // Evict oldest auto-saved-only tracks first until there is room.
        let oldestFirst = autoSavedOnlyTracks.reversed()
        for entry in oldestFirst {
            guard totalBytesUsed + incomingBytes > cap else { break }
            deleteAudioFile(for: entry)
            downloadedTracks[entry.id] = nil
        }
    }

    // MARK: - Helpers & Persistence

    private func fileExists(for entry: DownloadedTrack) -> Bool {
        fileManager.fileExists(atPath: audioDirectory.appendingPathComponent(entry.fileName).path)
    }

    private func deleteAudioFile(for entry: DownloadedTrack) {
        let url = audioDirectory.appendingPathComponent(entry.fileName)
        try? fileManager.removeItem(at: url)
    }

    private func isReferencedByAnyPlaylist(trackID: Int) -> Bool {
        downloadedPlaylists.values.contains { $0.trackIDs.contains(trackID) }
    }

    private func isReferencedByOtherPlaylist(trackID: Int, excluding stableID: String) -> Bool {
        downloadedPlaylists.values.contains { $0.id != stableID && $0.trackIDs.contains(trackID) }
    }

    private func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: data) else {
            return
        }
        // Reconcile against files actually present on disk.
        var validTracks: [Int: DownloadedTrack] = [:]
        for (id, entry) in manifest.tracks where fileExists(for: entry) {
            validTracks[id] = entry
        }
        self.downloadedTracks = validTracks
        self.downloadedPlaylists = manifest.playlists
    }

    private func saveManifest() {
        let manifest = DownloadManifest(
            version: 1,
            tracks: downloadedTracks,
            playlists: downloadedPlaylists
        )
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(manifest)
            try data.write(to: manifestURL, options: .atomic)
        } catch {
            logger.error("Failed to save download manifest: \(error.localizedDescription, privacy: .public)")
        }
    }
}
