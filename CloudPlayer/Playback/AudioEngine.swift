import AVFoundation
import Foundation
import Observation
import OSLog

enum TrackTransitionDirection: Equatable, Sendable {
    case next
    case previous
}

/// Native macOS audio playback engine backed by `AVPlayer` + `PlaybackQueue` + `NowPlayingBridge`.
@MainActor
@Observable
final class AudioEngine {
    private(set) var queue = PlaybackQueue() {
        didSet {
            onStateChanged?()
            if let preloadedID = preloadedTrackID, queue.nextUpPreview?.id != preloadedID {
                cancelPreloadedAudio()
            }
            loadDetailsAhead()
        }
    }
    private(set) var currentTrack: SCTrack?
    private(set) var lastTransitionDirection: TrackTransitionDirection = .next
    private(set) var isPlaying = false {
        didSet { if oldValue != isPlaying { onStateChanged?() } }
    }
    /// Called when the queue or play/pause state changes (used to persist the session).
    var onStateChanged: (() -> Void)?
    private(set) var isBuffering = false
    private(set) var isPrioritizingAudio = false
    private(set) var position: Double = 0 {
        didSet { latestPosition = position }
    }
    private(set) var duration: Double = 0
    private(set) var errorMessage: String?
    var queueVisible = false
    var volume: Double {
        didSet {
            let clamped = min(max(volume, 0), 1)
            if clamped != volume { volume = clamped; return }
            player.volume = Float(clamped)
            UserDefaults.standard.set(clamped, forKey: "volume")
        }
    }

    var hasTrack: Bool { currentTrack != nil }

    private let api: SoundCloudAPI
    private let resolver: StreamResolver
    private let audioPriorityGate: AudioPriorityGate
    private let nowPlaying = NowPlayingBridge()
    private var player = AVPlayer()
    /// Paused, muted standby player used to pre-buffer the first seconds of the next track
    /// when bandwidth allows, then swapped in instantaneously on track transition.
    private var standbyPlayer = AVPlayer()
    private let logger = Logger(subsystem: "local.cloudplayer", category: "AudioEngine")

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
#if os(iOS)
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
#endif
    private var statusObservation: NSKeyValueObservation?
    private var likelyToKeepUpObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var bufferFullObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var loadTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?
    private var relatedTask: Task<Void, Never>?
    /// Loads details for the context's next tracks (see `loadDetailsAhead`).
    private var detailsTask: Task<Void, Never>?
    /// How many of the context's next tracks to keep loaded.
    static let detailsWindow = 50
    /// How often the observable `position` ticks during playback (5 Hz, matching iOS).
    static let positionUpdateInterval: TimeInterval = 0.2
    /// How often the periodic observer re-checks buffer health and next-track preloading.
    /// KVO observers already fire immediately on buffer empty/full/keep-up transitions.
    static let bufferHealthCheckInterval: TimeInterval = 1.0
    /// Target forward audio buffer so slow/flaky connections absorb throughput dips without stalling.
    static let preferredForwardBufferDuration: TimeInterval = 45
    /// Minimum buffered audio ahead of the playhead before non-audio traffic competes for bandwidth.
    static let safeBufferAheadSeconds: Double = 8.0
    /// Minimum forward buffer on the current track before prefetching the next track's opening audio.
    static let prefetchCurrentBufferThresholdSeconds: Double = 20.0
    /// Minimum observed bitrate (bps) required to prefetch next-track audio (~2x SoundCloud's stream rate).
    static let prefetchMinObservedBitrate: Double = 256_000
    /// Opening audio duration (seconds) to pre-buffer on the standby player for the next track.
    static let nextTrackPrefetchBufferDuration: TimeInterval = 8.0
    /// Maximum age for a pre-buffered next track (kept well under SoundCloud CDN URL expiry).
    static let preloadedItemMaxAge: TimeInterval = 180
    /// Maximum age before a paused remote `AVPlayerItem` (with no embedded expiry query param)
    /// is proactively re-resolved when resuming playback.
    static let maxPausedRemoteItemAge: TimeInterval = 10 * 60
    private var preloadedTrackID: Int?
    private var preloadedItem: (trackID: Int, item: AVPlayerItem, loadedAt: Date)?
    private var currentItemLoadedAt: Date?
    private var streamRecoveryAttemptedTrackID: Int?
    @ObservationIgnored private var latestPosition: Double = 0
    @ObservationIgnored private var lastBufferHealthCheck: ContinuousClock.Instant?
    private var isResolvingStream = false
    private var isScrubbing = false
    /// A seek requested while a new track's stream is still resolving; applied once its item loads.
    private var pendingStartPosition: Double?

    /// Live playhead in seconds read directly from `AVPlayer` without registering an `@Observable`
    /// dependency on `position`. Used by Focus Mode's 30 fps `TimelineView` and scrub fade-outs.
    var livePosition: Double {
        guard !isScrubbing, let item = player.currentItem, item.status == .readyToPlay else {
            return latestPosition
        }
        let secs = player.currentTime().seconds
        return (secs.isFinite && secs >= 0) ? secs : latestPosition
    }

    init(api: SoundCloudAPI, audioPriorityGate: AudioPriorityGate = .shared) {
        self.api = api
        self.resolver = StreamResolver(api: api)
        self.audioPriorityGate = audioPriorityGate
        let savedVol = UserDefaults.standard.object(forKey: "volume") as? Double ?? 1.0
        self.volume = min(max(savedVol, 0), 1)
        if let savedAutoplay = UserDefaults.standard.object(forKey: "cp.autoplayEnabled") as? Bool {
            self.queue.autoplayEnabled = savedAutoplay
        }
        self.player.volume = Float(self.volume)
        self.player.automaticallyWaitsToMinimizeStalling = true
        self.standbyPlayer.isMuted = true
        self.standbyPlayer.automaticallyWaitsToMinimizeStalling = true

        setupObservers()
#if os(iOS)
        configureAudioSession()
#endif
        nowPlaying.registerCommands(
            onPlay: { [weak self] in self?.play() },
            onPause: { [weak self] in self?.pause() },
            onToggle: { [weak self] in self?.togglePlayPause() },
            onNext: { [weak self] in self?.next() },
            onPrevious: { [weak self] in self?.previous() },
            onSeek: { [weak self] seconds in self?.seek(seconds: seconds) }
        )
    }

    private func setupObservers() {
        attachPlayerObservers()

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.next(manual: false)
            }
        }
#if os(iOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let typeValue = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
                switch type {
                case .began:
                    self.pause()
                case .ended:
                    let optionsValue = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsValue)
                    if options.contains(.shouldResume) {
                        self.play()
                    }
                @unknown default:
                    break
                }
            }
        }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self,
                      let reasonValue = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
                      reason == .oldDeviceUnavailable else { return }
                self.pause()
            }
        }
#endif
    }

#if os(iOS)
    private static let audioSessionQueue = DispatchQueue(label: "local.cloudplayer.audiosession", qos: .userInitiated)

    private func configureAudioSession() {
        let log = logger
        Self.audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
            } catch {
                log.error("AVAudioSession setup failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func activateAudioSessionAsync() {
        Self.audioSessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }
#endif

    private func attachPlayerObservers() {
        let interval = CMTime(seconds: Self.positionUpdateInterval, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing else { return }
                let secs = time.seconds
                if secs.isFinite, secs >= 0, abs(self.position - secs) >= 0.01 {
                    self.position = secs
                }
                if let itemDur = self.player.currentItem?.duration.seconds,
                   itemDur.isFinite, itemDur > 0,
                   abs(self.duration - itemDur) >= 0.05 {
                    self.duration = itemDur
                }
                let now = ContinuousClock.now
                let shouldCheckHealth = self.lastBufferHealthCheck.map {
                    $0.duration(to: now) >= .seconds(Self.bufferHealthCheckInterval)
                } ?? true
                if shouldCheckHealth {
                    self.lastBufferHealthCheck = now
                    self.updateAudioPriority()
                    self.maybePreloadNext()
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            MainActor.assumeIsolated {
                guard let self, p === self.player else { return }
                switch p.timeControlStatus {
                case .playing:
                    self.isPlaying = true
                    self.isBuffering = false
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                @unknown default:
                    break
                }
                self.updateAudioPriority()
                self.syncNowPlaying()
            }
        }
    }

    private func detachPlayerObservers() {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        timeControlObservation = nil
    }

    // MARK: - Playback Commands

    func play(track: SCTrack, inContext context: [SCTrack] = [], contextTitle: String? = nil) {
        play(track: track, inContextIDs: context.map(\.id), details: context, contextTitle: contextTitle)
    }

    /// Plays `track` within a context given as IDs (every like, say), with the details at hand;
    /// the rest load as playback nears them.
    func play(track: SCTrack, inContextIDs context: [Int], details: [SCTrack], contextTitle: String? = nil) {
        if currentTrack?.id == track.id {
            // Includes a restored session whose stream hasn't been loaded yet: resume, don't restart.
            togglePlayPause()
            return
        }
        queue.play(track: track, inContextIDs: context, details: details, contextTitle: contextTitle)
        lastTransitionDirection = .next
        startTrack(track)
    }

    func playShuffled(tracks: [SCTrack], contextTitle: String? = nil) {
        playShuffled(ids: tracks.map(\.id), details: tracks, contextTitle: contextTitle)
    }

    /// Shuffles a context given as IDs, opening with one whose details are at hand.
    func playShuffled(ids: [Int], details: [SCTrack], contextTitle: String? = nil) {
        queue.playShuffled(ids: ids, details: details, contextTitle: contextTitle)
        if let track = queue.current {
            startTrack(track)
        }
    }

    func togglePlayPause() {
        guard currentTrack != nil else { return }
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard let track = currentTrack else { return }
#if os(iOS)
        activateAudioSessionAsync()
#endif
        if player.currentItem == nil, !isBuffering {
            // Restored session: refresh track metadata and resolve a fresh stream URL on play.
            startTrack(track, at: position, recordHistory: false, preferFreshMetadata: true)
            return
        }
        if let item = player.currentItem {
            if item.status == .failed {
                // Failed item (e.g. expired CDN link): re-resolve from fresh track metadata.
                startTrack(track, at: max(position, 0), recordHistory: false, preferFreshMetadata: true)
                return
            }
            if let assetURL = (item.asset as? AVURLAsset)?.url,
               Self.shouldRefreshPausedRemoteItem(url: assetURL, loadedAt: currentItemLoadedAt) {
                logger.info("Refreshing potentially expired stream URL for track \(track.id) before resuming")
                startTrack(track, at: max(position, 0), recordHistory: false, preferFreshMetadata: true)
                return
            }
        }
        isPlaying = true
        player.play()
        updateAudioPriority()
        syncNowPlaying()
    }

    func pause() {
        isPlaying = false
        player.pause()
        updateAudioPriority()
        syncNowPlaying()
    }

    func next(manual: Bool = true) {
        // The next context track isn't loaded yet (playback outran loading, or a fresh Repeat All
        // round): load it, then go on. A track that turns out not to exist leaves the queue, so
        // this ends.
        if !(manual == false && queue.repeatMode == .one), queue.nextContextIDNeedingDetails != nil {
            detailsTask?.cancel()
            detailsTask = Task { [weak self] in
                guard let self else { return }
                let wanted = self.queue.idsNeedingDetails(window: Self.detailsWindow)
                do {
                    let fetched = try await self.api.fetchTracks(ids: wanted, priority: .high)
                    guard !Task.isCancelled else { return }
                    self.detailsTask = nil
                    self.queue.addDetails(fetched, requested: wanted)
                    self.next(manual: manual)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.detailsTask = nil
                    self.logger.error("Loading the next tracks failed: \(error.localizedDescription, privacy: .public)")
                    self.errorMessage = error.localizedDescription
                    self.pause()
                }
            }
            return
        }
        if let nextTrack = queue.advance(manual: manual) {
            if nextTrack.id == currentTrack?.id && !manual {
                seek(seconds: 0)
                play()
            } else {
                lastTransitionDirection = .next
                startTrack(nextTrack)
            }
        } else {
            pause()
            seek(seconds: 0)
        }
    }

    func previous() {
        switch queue.previous(currentPosition: position) {
        case .none:
            break
        case .restartCurrent:
            seek(seconds: 0)
        case .switchTo(let prev):
            lastTransitionDirection = .previous
            startTrack(prev)
        }
    }

    func seek(fraction: Double) {
        guard duration > 0 else { return }
        seek(seconds: min(max(fraction, 0), 1) * duration)
    }

    func seek(seconds: Double) {
        guard duration > 0 else { return }
        let clamped = min(max(seconds, 0), duration)
        if player.currentItem == nil, !isBuffering {
            // Restored but not loaded yet: remember where to start.
            position = clamped
            syncNowPlaying()
            onStateChanged?()
            return
        }
        if pendingStartPosition != nil {
            // New track still resolving: seeking now would hit the previous item, so start
            // the new one from here once it loads (e.g. clicking into a waveform to play).
            pendingStartPosition = clamped
            position = clamped
            syncNowPlaying()
            return
        }
        isScrubbing = true
        position = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.isScrubbing = false
                self?.syncNowPlaying()
            }
        }
    }

    func toggleShuffle() {
        queue.toggleShuffle()
    }

    func cycleRepeat() {
        queue.cycleRepeat()
    }

    func enqueueNext(_ track: SCTrack) {
        queue.enqueueNext(track)
    }

    func enqueueLater(_ track: SCTrack) {
        queue.enqueueLater(track)
    }

    func moveUserUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        queue.moveUserUpNext(fromOffsets: source, toOffset: destination)
    }

    func removeUserUpNext(at offsets: IndexSet) {
        queue.removeUserUpNext(at: offsets)
    }

    func removeFromContext(at offsets: IndexSet) {
        queue.removeFromContext(at: offsets)
    }

    func clearUpcoming() {
        queue.clearUpcoming()
    }

    func moveQueued(in section: PlaybackQueue.Section, fromOffsets source: IndexSet, toOffset destination: Int) {
        queue.move(in: section, fromOffsets: source, toOffset: destination)
    }

    func removeQueued(_ slots: Set<PlaybackQueue.Slot>) {
        queue.remove(slots)
    }

    func moveQueuedToUpNext(_ slots: Set<PlaybackQueue.Slot>, atFront: Bool) {
        queue.moveToUpNext(slots, atFront: atFront)
    }

    /// Plays a track from the Up Next drawer, skipping what was queued ahead of it in its section.
    func playQueued(_ slot: PlaybackQueue.Slot) {
        guard let track = queue.jump(to: slot) else { return }
        lastTransitionDirection = .next
        startTrack(track)
    }

    func setAutoplayEnabled(_ enabled: Bool) {
        queue.autoplayEnabled = enabled
    }

    /// Restores a saved session paused at `position`, without loading the stream until Play.
    func restore(_ snapshot: PlaybackQueue.Snapshot, position savedPosition: Double) {
        loadTask?.cancel()
        loadTask = nil
        cancelPreloadedAudio()
        clearItemObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
        isResolvingStream = false
        currentItemLoadedAt = nil
        streamRecoveryAttemptedTrackID = nil
        errorMessage = nil
        isBuffering = false
        isPlaying = false
        updateAudioPriority()
        queue = PlaybackQueue(snapshot: snapshot, autoplayEnabled: queue.autoplayEnabled)
        currentTrack = queue.current
        duration = currentTrack?.durationSeconds ?? 0
        position = currentTrack == nil ? 0 : min(max(savedPosition, 0), max(duration - 1, 0))
        syncNowPlaying()
    }

    func shutdown() {
        loadTask?.cancel()
        cancelPreloadedAudio()
        relatedTask?.cancel()
        detailsTask?.cancel()
        clearItemObservers()
        isResolvingStream = false
        currentItemLoadedAt = nil
        streamRecoveryAttemptedTrackID = nil
        isPlaying = false
        isBuffering = false
        updateAudioPriority()
        player.pause()
        player.replaceCurrentItem(with: nil)
        nowPlaying.clear()
    }

    // MARK: - Audio Priority & Buffer Health

    static func shouldPrioritizeAudio(
        isResolvingStream: Bool,
        isPlaying: Bool,
        isBuffering: Bool,
        isBufferEmpty: Bool,
        isLikelyToKeepUp: Bool,
        isBufferFull: Bool,
        bufferedAhead: Double,
        remainingDuration: Double
    ) -> Bool {
        if isResolvingStream { return true }
        guard isPlaying || isBuffering else { return false }
        if isBuffering || isBufferEmpty { return true }
        if isBufferFull { return false }
        if !isLikelyToKeepUp { return true }
        let targetBuffer = min(safeBufferAheadSeconds, max(remainingDuration - 1.0, 0))
        return bufferedAhead < targetBuffer
    }

    /// Returns true when the current track has enough forward buffer and observed bandwidth
    /// to pre-buffer the opening seconds of the next track without risking a stall.
    static func shouldPrefetchNextTrackAudio(
        isPrioritizingAudio: Bool,
        isPlaying: Bool,
        bufferedAhead: Double,
        remainingDuration: Double,
        isBufferFull: Bool,
        observedBitrate: Double?
    ) -> Bool {
        guard isPlaying, !isPrioritizingAudio else { return false }
        let currentTrackComfortablyBuffered = isBufferFull
            || bufferedAhead >= prefetchCurrentBufferThresholdSeconds
            || (remainingDuration > 0 && bufferedAhead >= remainingDuration - 1.0)
        guard currentTrackComfortablyBuffered else { return false }
        if let bitrate = observedBitrate, bitrate > 0, bitrate < prefetchMinObservedBitrate {
            return false
        }
        return true
    }

    /// Returns true if a paused remote `AVPlayerItem` should be proactively re-resolved before
    /// calling `player.play()` because its SoundCloud CDN link has likely expired.
    static func shouldRefreshPausedRemoteItem(
        url: URL,
        loadedAt: Date?,
        now: Date = Date(),
        maxAge: TimeInterval = maxPausedRemoteItemAge
    ) -> Bool {
        guard !url.isFileURL else { return false }
        if StreamResolver.isURLExpired(url, now: now) {
            return true
        }
        if let loadedAt, now.timeIntervalSince(loadedAt) >= maxAge {
            return true
        }
        return false
    }

    private func cancelPreloadedAudio() {
        preloadTask?.cancel()
        preloadTask = nil
        preloadedTrackID = nil
        preloadedItem = nil
        standbyPlayer.pause()
        standbyPlayer.replaceCurrentItem(with: nil)
    }

    private static func bufferedAheadSeconds(for item: AVPlayerItem, currentPosition: Double) -> Double {
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = (range.start + range.duration).seconds
            guard start.isFinite, end.isFinite else { continue }
            if currentPosition >= start - 0.5 && currentPosition <= end {
                return max(0, end - currentPosition)
            }
        }
        return 0
    }

    private func updateAudioPriority() {
        let item = player.currentItem
        let bufferedAhead = item.map { Self.bufferedAheadSeconds(for: $0, currentPosition: position) } ?? 0
        let remaining = max(duration - position, 0)
        let shouldPrioritize = Self.shouldPrioritizeAudio(
            isResolvingStream: isResolvingStream,
            isPlaying: isPlaying,
            isBuffering: isBuffering,
            isBufferEmpty: item?.isPlaybackBufferEmpty ?? false,
            isLikelyToKeepUp: item?.isPlaybackLikelyToKeepUp ?? false,
            isBufferFull: item?.isPlaybackBufferFull ?? false,
            bufferedAhead: bufferedAhead,
            remainingDuration: remaining
        )
        guard isPrioritizingAudio != shouldPrioritize else { return }
        isPrioritizingAudio = shouldPrioritize
        if shouldPrioritize {
            // Stop any next-track audio prefetch immediately so the current track gets full bandwidth.
            cancelPreloadedAudio()
        }
        let gate = audioPriorityGate
        Task { await gate.setPrioritizingAudio(shouldPrioritize) }
    }

    private func clearItemObservers() {
        statusObservation = nil
        likelyToKeepUpObservation = nil
        bufferEmptyObservation = nil
        bufferFullObservation = nil
    }

    private func installItem(
        _ item: AVPlayerItem,
        for track: SCTrack,
        startPosition: Double,
        alreadyInstalled: Bool = false
    ) {
        let trackID = track.id
        item.preferredForwardBufferDuration = Self.preferredForwardBufferDuration
        currentItemLoadedAt = Date()

        clearItemObservers()
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            MainActor.assumeIsolated {
                guard let self, observed === self.player.currentItem else { return }
                if observed.status == .failed {
                    let assetURL = (observed.asset as? AVURLAsset)?.url
                    let isRemote = assetURL.map { !$0.isFileURL } ?? false
                    if isRemote, self.streamRecoveryAttemptedTrackID != trackID {
                        self.streamRecoveryAttemptedTrackID = trackID
                        let resumeAt = max(self.latestPosition, 0)
                        let reason = observed.error?.localizedDescription ?? "unknown error"
                        self.logger.notice("AVPlayerItem failed for track \(trackID) (\(reason, privacy: .public)); attempting stream recovery at \(resumeAt, format: .fixed(precision: 1))s")
                        self.recoverExpiredStream(for: track, at: resumeAt)
                        return
                    }
                    let msg = observed.error?.localizedDescription ?? "Playback failed."
                    self.logger.error("AVPlayerItem failed for track \(trackID): \(msg, privacy: .public)")
                    self.errorMessage = msg
                    self.isBuffering = false
                    self.isPlaying = false
                    self.updateAudioPriority()
                }
            }
        }
        likelyToKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] observed, _ in
            MainActor.assumeIsolated {
                guard let self, observed === self.player.currentItem else { return }
                self.updateAudioPriority()
            }
        }
        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] observed, _ in
            MainActor.assumeIsolated {
                guard let self, observed === self.player.currentItem else { return }
                self.updateAudioPriority()
            }
        }
        bufferFullObservation = item.observe(\.isPlaybackBufferFull, options: [.new]) { [weak self] observed, _ in
            MainActor.assumeIsolated {
                guard let self, observed === self.player.currentItem else { return }
                self.updateAudioPriority()
            }
        }

        let start = pendingStartPosition ?? startPosition
        pendingStartPosition = nil
        if !alreadyInstalled {
            player.replaceCurrentItem(with: item)
        }
        player.isMuted = false
        player.volume = Float(volume)
        if start > 0 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        }
        player.play()
        updateAudioPriority()
        syncNowPlaying()
        ensureAutoplayPopulatedIfNeeded(for: track)
    }

    // MARK: - Internal Stream Loading & Preloading

    /// Invoked whenever a new track begins playback (used to record play history).
    var onTrackStarted: ((SCTrack) -> Void)?
    /// Returns a local file URL when a track is available offline (bypasses stream resolution).
    var localAudioURLProvider: (@MainActor (Int) -> URL?)?

    private func startTrack(
        _ track: SCTrack,
        at startPosition: Double = 0,
        recordHistory: Bool = true,
        preferFreshMetadata: Bool = false
    ) {
        loadTask?.cancel()
        preloadTask?.cancel()
        preloadTask = nil
        player.pause()
        errorMessage = nil
        preloadedTrackID = nil
        lastBufferHealthCheck = nil
        streamRecoveryAttemptedTrackID = nil

        // Capture any fresh pre-buffered standby item for this track BEFORE `updateAudioPriority()`
        // clears standby prefetching.
        let matchingPreloaded: AVPlayerItem?
        if !preferFreshMetadata,
           let preloaded = preloadedItem,
           preloaded.trackID == track.id,
           preloaded.item === standbyPlayer.currentItem,
           preloaded.item.status != .failed,
           Date().timeIntervalSince(preloaded.loadedAt) < Self.preloadedItemMaxAge,
           !((preloaded.item.asset as? AVURLAsset).map { StreamResolver.isURLExpired($0.url) } ?? false) {
            matchingPreloaded = preloaded.item
            preloadedItem = nil
        } else {
            matchingPreloaded = nil
            cancelPreloadedAudio()
        }

        // Prioritize audio BEFORE notifying observers/UI so prefetches & artwork defer immediately.
        isResolvingStream = (matchingPreloaded == nil)
        isPlaying = true
        isBuffering = true
        updateAudioPriority()

        if recordHistory { onTrackStarted?(track) }

        // Optimistic immediate UI update for instant perceived response
        currentTrack = track
        position = startPosition
        pendingStartPosition = startPosition
        duration = track.durationSeconds
        syncNowPlaying()

        // Prefer a local offline download when available: instant start and works completely offline.
        if let localURL = localAudioURLProvider?(track.id) {
            if matchingPreloaded != nil {
                standbyPlayer.pause()
                standbyPlayer.replaceCurrentItem(with: nil)
            }
            isResolvingStream = false
            installItem(AVPlayerItem(asset: AVURLAsset(url: localURL)), for: track, startPosition: startPosition)
            return
        }
        // Promote the pre-buffered standby player when available so the opening seconds play immediately.
        if let preloaded = matchingPreloaded {
            detachPlayerObservers()
            clearItemObservers()
            player.pause()
            player.replaceCurrentItem(with: nil)
            swap(&player, &standbyPlayer)
            player.isMuted = false
            standbyPlayer.isMuted = true
            attachPlayerObservers()
            isResolvingStream = false
            installItem(preloaded, for: track, startPosition: startPosition, alreadyInstalled: true)
            return
        }

        let trackID = track.id
        loadTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let (resolvedTrack, url) = try await self.resolveTrackStream(
                    for: track,
                    preferFreshMetadata: preferFreshMetadata
                )
                guard !Task.isCancelled, self.currentTrack?.id == trackID else { return }

                self.currentTrack = resolvedTrack
                if resolvedTrack.durationSeconds > 0 {
                    self.duration = resolvedTrack.durationSeconds
                }
                self.isResolvingStream = false
                let item = AVPlayerItem(asset: AVURLAsset(url: url))
                self.installItem(item, for: resolvedTrack, startPosition: startPosition)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.currentTrack?.id == trackID else { return }
                self.logger.error("Stream resolve failed for track \(trackID): \(error.localizedDescription, privacy: .public)")
                self.isResolvingStream = false
                self.pendingStartPosition = nil
                self.errorMessage = error.localizedDescription
                self.isBuffering = false
                self.isPlaying = false
                self.updateAudioPriority()
                self.syncNowPlaying()
            }
        }
    }

    /// Resolves a playable stream URL for `track`. When `preferFreshMetadata` is true (e.g. a
    /// restored session or resuming after a long pause), fetches updated track metadata first so
    /// stale `track_authorization` tokens and transcoding URLs are replaced before streaming.
    /// Otherwise, automatically refreshes track metadata once if resolution hits an expiry error.
    private func resolveTrackStream(
        for track: SCTrack,
        preferFreshMetadata: Bool
    ) async throws -> (SCTrack, URL) {
        if preferFreshMetadata {
            await resolver.invalidate(trackID: track.id)
            if let fresh = try? await api.fetchTracks(ids: [track.id], priority: .high).first {
                let url = try await resolver.resolveStreamURL(for: fresh, forceRefresh: true, priority: .high)
                return (fresh, url)
            }
            let url = try await resolver.resolveStreamURL(for: track, forceRefresh: true, priority: .high)
            return (track, url)
        }

        do {
            let url = try await resolver.resolveStreamURL(for: track, priority: .high)
            return (track, url)
        } catch let error where StreamResolver.isLikelyExpiredLinkError(error) {
            logger.notice("Stream resolve hit likely expired link for track \(track.id); refreshing track metadata")
            await resolver.invalidate(trackID: track.id)
            guard let fresh = try? await api.fetchTracks(ids: [track.id], priority: .high).first else {
                throw error
            }
            let url = try await resolver.resolveStreamURL(for: fresh, forceRefresh: true, priority: .high)
            return (fresh, url)
        }
    }

    /// Recovers from a failed `AVPlayerItem` (e.g. CDN URL expired mid-pause or after sleep) by
    /// fetching fresh track metadata, resolving a new stream URL, and resuming at `resumePosition`.
    private func recoverExpiredStream(for track: SCTrack, at resumePosition: Double) {
        let trackID = track.id
        loadTask?.cancel()
        errorMessage = nil
        isResolvingStream = true
        isPlaying = true
        isBuffering = true
        pendingStartPosition = resumePosition
        updateAudioPriority()

        loadTask = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let (freshTrack, url) = try await self.resolveTrackStream(
                    for: track,
                    preferFreshMetadata: true
                )
                guard !Task.isCancelled, self.currentTrack?.id == trackID else { return }

                self.currentTrack = freshTrack
                if freshTrack.durationSeconds > 0 {
                    self.duration = freshTrack.durationSeconds
                }
                self.isResolvingStream = false
                let item = AVPlayerItem(asset: AVURLAsset(url: url))
                self.installItem(item, for: freshTrack, startPosition: resumePosition)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.currentTrack?.id == trackID else { return }
                self.logger.error("Stream recovery failed for track \(trackID): \(error.localizedDescription, privacy: .public)")
                self.isResolvingStream = false
                self.pendingStartPosition = nil
                self.errorMessage = error.localizedDescription
                self.isBuffering = false
                self.isPlaying = false
                self.updateAudioPriority()
                self.syncNowPlaying()
            }
        }
    }

    private func maybePreloadNext() {
        guard let next = queue.nextUpPreview,
              preloadedTrackID != next.id,
              let currentItem = player.currentItem else { return }

        let bufferedAhead = Self.bufferedAheadSeconds(for: currentItem, currentPosition: position)
        let remaining = max(duration - position, 0)
        let observedBitrate = currentItem.accessLog()?.events.last?.observedBitrate
        guard Self.shouldPrefetchNextTrackAudio(
            isPrioritizingAudio: isPrioritizingAudio,
            isPlaying: isPlaying,
            bufferedAhead: bufferedAhead,
            remainingDuration: remaining,
            isBufferFull: currentItem.isPlaybackBufferFull,
            observedBitrate: observedBitrate
        ) else { return }

        preloadedTrackID = next.id
        if localAudioURLProvider?(next.id) != nil { return }
        preloadTask?.cancel()
        preloadTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            guard let url = try? await self.resolver.resolveStreamURL(for: next, priority: .low),
                  !Task.isCancelled,
                  !self.isPrioritizingAudio,
                  self.queue.nextUpPreview?.id == next.id else {
                if self.preloadedTrackID == next.id { self.preloadedTrackID = nil }
                return
            }
            let item = AVPlayerItem(asset: AVURLAsset(url: url))
            item.preferredForwardBufferDuration = Self.nextTrackPrefetchBufferDuration
            self.standbyPlayer.pause()
            self.standbyPlayer.isMuted = true
            self.standbyPlayer.replaceCurrentItem(with: item)
            self.preloadedItem = (trackID: next.id, item: item, loadedAt: Date())
        }
    }

    /// Keeps the next `detailsWindow` context tracks loaded, a batch at a time, so the queue can
    /// show them and playback never waits. Runs after every queue change; one batch in flight.
    private func loadDetailsAhead() {
        guard detailsTask == nil else { return }
        let wanted = queue.idsNeedingDetails(window: Self.detailsWindow)
        guard !wanted.isEmpty else { return }
        detailsTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.audioPriorityGate.waitUntilAudioReady()
            guard !Task.isCancelled else {
                self.detailsTask = nil
                return
            }
            let fetched = try? await self.api.fetchTracks(ids: wanted, priority: .low)
            guard !Task.isCancelled else {
                self.detailsTask = nil
                return
            }
            self.detailsTask = nil
            // On failure, try again at the next queue change (a track starting, say), not in a loop.
            if let fetched {
                self.queue.addDetails(fetched, requested: wanted)
            }
        }
    }

    private func ensureAutoplayPopulatedIfNeeded(for track: SCTrack) {
        guard queue.autoplayEnabled,
              queue.userUpNext.isEmpty,
              queue.contextIDs.isEmpty,
              queue.autoplayQueue.isEmpty else { return }
        relatedTask?.cancel()
        relatedTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            await self.audioPriorityGate.waitUntilAudioReady()
            guard !Task.isCancelled else { return }
            if let related = try? await self.api.fetchRelatedTracks(trackID: track.id, limit: 15, priority: .low),
               !Task.isCancelled {
                self.queue.setAutoplayTracks(related)
            }
        }
    }

    private func syncNowPlaying() {
        nowPlaying.update(track: currentTrack, isPlaying: isPlaying, position: position, duration: duration)
    }
}
