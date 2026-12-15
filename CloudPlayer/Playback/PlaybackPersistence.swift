#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import Foundation
import OSLog

/// How long a saved session stays eligible to be restored ("when to flush").
enum ResumeWindow: String, CaseIterable, Identifiable, Sendable {
    case always
    case week
    case day
    case hour
    case never

    var id: String { rawValue }

    var label: String {
        switch self {
        case .always: "Always"
        case .week: "Within a week"
        case .day: "Within a day"
        case .hour: "Within an hour"
        case .never: "Never (start empty)"
        }
    }

    var maxAge: TimeInterval? {
        switch self {
        case .always: nil
        case .week: 7 * 86_400
        case .day: 86_400
        case .hour: 3_600
        case .never: 0
        }
    }

    func allows(savedAt: Date, now: Date = Date()) -> Bool {
        if self == .never { return false }
        guard let maxAge else { return true }
        return now.timeIntervalSince(savedAt) <= maxAge
    }
}

/// On-disk session: the (large, rarely changing) queue and the (small, frequently saved) position.
struct SavedPlaybackQueue: Codable, Equatable, Sendable {
    static let currentVersion = 1
    var version = Self.currentVersion
    var savedAt: Date
    var savedBy: String
    var queue: PlaybackQueue.Snapshot
}

struct SavedPlaybackPosition: Codable, Equatable, Sendable {
    var savedAt: Date
    var savedBy: String
    var trackID: Int?
    var position: Double
}

/// A directory holding one saved session.
struct PlaybackStateStore: Sendable {
    let directory: URL
    /// Shared stores are written world-readable/writable so another macOS user's copy can take over.
    let isShared: Bool

    private var queueURL: URL { directory.appendingPathComponent("queue.json") }
    private var positionURL: URL { directory.appendingPathComponent("position.json") }

    static var local: PlaybackStateStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return PlaybackStateStore(directory: base.appendingPathComponent("CloudPlayer/Playback", isDirectory: true), isShared: false)
    }

    static var shared: PlaybackStateStore {
        PlaybackStateStore(directory: URL(fileURLWithPath: "/Users/Shared/CloudPlayer/Playback", isDirectory: true), isShared: true)
    }

    func load() -> (queue: SavedPlaybackQueue, position: SavedPlaybackPosition)? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let qData = try? Data(contentsOf: queueURL),
              let queue = try? decoder.decode(SavedPlaybackQueue.self, from: qData),
              queue.version == SavedPlaybackQueue.currentVersion else { return nil }
        let pos = (try? Data(contentsOf: positionURL)).flatMap { try? decoder.decode(SavedPlaybackPosition.self, from: $0) }
            ?? SavedPlaybackPosition(savedAt: queue.savedAt, savedBy: queue.savedBy, trackID: queue.queue.current?.id, position: 0)
        return (queue, pos)
    }

    func save(queue: SavedPlaybackQueue?, position: SavedPlaybackPosition) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if isShared {
            // /Users/Shared is sticky; our own subfolder must let the other user replace the files.
            try? fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.deletingLastPathComponent().path)
            try? fm.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let queue {
            try write(encoder.encode(queue), to: queueURL)
        }
        try write(encoder.encode(position), to: positionURL)
    }

    func clear() {
        try? FileManager.default.removeItem(at: queueURL)
        try? FileManager.default.removeItem(at: positionURL)
    }

    private func write(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
        if isShared {
            try? FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: url.path)
        }
    }
}

/// Saves the queue and position so playback resumes after a relaunch (or an in-app update), and
/// optionally hands playback over between macOS users on this Mac.
@MainActor
final class PlaybackPersistence {
    static let resumeWindowKey = "cp.resume.window"
    static let shareAcrossUsersKey = "cp.resume.shareAcrossUsers"

    private let audio: AudioEngine
    private let local: PlaybackStateStore
    private let sharedStore: PlaybackStateStore
    private let userName: String
    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "local.cloudplayer", category: "PlaybackPersistence")

    private var saveTask: Task<Void, Never>?
    private var positionLoop: Task<Void, Never>?
    /// Last queue written to each store, keyed by directory, so each gets the queue at least once.
    private var lastSavedQueue: [URL: PlaybackQueue.Snapshot] = [:]
    private var lastSaveDate: Date?
    private var observers: [NSObjectProtocol] = []

    nonisolated private static var defaultUserName: String {
#if os(macOS)
        NSUserName()
#else
        "ios"
#endif
    }

    init(
        audio: AudioEngine,
        local: PlaybackStateStore = .local,
        shared: PlaybackStateStore = .shared,
        userName: String = PlaybackPersistence.defaultUserName,
        defaults: UserDefaults = .standard
    ) {
        self.audio = audio
        self.local = local
        self.sharedStore = shared
        self.userName = userName
        self.defaults = defaults
    }

    var resumeWindow: ResumeWindow {
        ResumeWindow(rawValue: defaults.string(forKey: Self.resumeWindowKey) ?? "") ?? .always
    }

    var sharesAcrossUsers: Bool { defaults.bool(forKey: Self.shareAcrossUsersKey) }

    private var stores: [PlaybackStateStore] { sharesAcrossUsers ? [local, sharedStore] : [local] }

    // MARK: - Lifecycle

    func start() {
        guard observers.isEmpty else { return } // already running (e.g. signed in again)
        restoreNewest(onlyIfNewerThanOurs: false)
        audio.onStateChanged = { [weak self] in self?.scheduleSave() }
        startPositionLoop()

#if os(macOS)
        let ws = NSWorkspace.shared.notificationCenter
        observers = [
            // Fast user switching: hand over when leaving, pick up when coming back.
            ws.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sessionDidResign() }
            },
            ws.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sessionDidBecomeActive() }
            },
        ]
#elseif os(iOS)
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveNow() }
            },
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.saveNow() }
            },
        ]
#endif
    }

    /// Call on quit (also runs before an in-app update relaunch).
    func saveNow() {
        saveTask?.cancel()
        persist(force: true)
    }

    /// Sign-out: forget the session.
    func clear() {
        saveTask?.cancel()
        local.clear()
        if sharesAcrossUsers, sharedStore.load()?.position.savedBy == userName {
            sharedStore.clear()
        }
        lastSavedQueue = [:]
        lastSaveDate = nil
    }

    // MARK: - Restoring

    private func sessionDidResign() {
        guard sharesAcrossUsers else { return }
        if audio.isPlaying { audio.pause() }
        saveNow()
    }

    private func sessionDidBecomeActive() {
        guard sharesAcrossUsers, !audio.isPlaying else { return }
        restoreNewest(onlyIfNewerThanOurs: true)
    }

    private func restoreNewest(onlyIfNewerThanOurs: Bool) {
        guard resumeWindow != .never else { return }
        let candidates = stores.compactMap { $0.load() }
        guard let newest = candidates.max(by: { Self.savedAt($0) < Self.savedAt($1) }) else { return }
        let savedAt = Self.savedAt(newest)
        guard resumeWindow.allows(savedAt: savedAt) else { return }
        if onlyIfNewerThanOurs {
            guard newest.position.savedBy != userName,
                  savedAt > (lastSaveDate ?? .distantPast) else { return }
        }
        let snapshot = newest.queue.queue
        let position = newest.position.trackID == snapshot.current?.id ? newest.position.position : 0
        audio.restore(snapshot, position: position)
        lastSavedQueue = [:]
        lastSaveDate = savedAt
        logger.info("Restored playback session saved by \(newest.position.savedBy, privacy: .public)")
    }

    private static func savedAt(_ s: (queue: SavedPlaybackQueue, position: SavedPlaybackPosition)) -> Date {
        max(s.queue.savedAt, s.position.savedAt)
    }

    // MARK: - Saving

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.persist(force: false)
        }
        startPositionLoop()
    }

    /// While playing, save the position every 10s so a crash or power loss loses little.
    private func startPositionLoop() {
        guard positionLoop == nil else { return }
        positionLoop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self else { return }
                if self.audio.isPlaying { self.persist(force: false) }
            }
        }
    }

    private func persist(force: Bool) {
        guard resumeWindow != .never else {
            local.clear() // "Never" means nothing is kept around either
            return
        }
        let snapshot = audio.queue.snapshot
        let now = Date()
        let position = SavedPlaybackPosition(
            savedAt: now, savedBy: userName, trackID: audio.currentTrack?.id, position: audio.position)
        for store in stores {
            let queueChanged = force || lastSavedQueue[store.directory] != snapshot
            let queue = queueChanged ? SavedPlaybackQueue(savedAt: now, savedBy: userName, queue: snapshot) : nil
            do {
                try store.save(queue: queue, position: position)
                if queueChanged { lastSavedQueue[store.directory] = snapshot }
            } catch {
                logger.notice("Couldn't save playback state to \(store.directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        lastSaveDate = now
    }
}
