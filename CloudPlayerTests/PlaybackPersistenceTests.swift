import Foundation
import XCTest
@testable import CloudPlayer

final class PlaybackPersistenceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cp-persist-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func track(_ id: Int) -> SCTrack {
        SCTrack(id: id, title: "Track \(id)", duration: 180_000)
    }

    private func sampleQueue() -> PlaybackQueue {
        var q = PlaybackQueue()
        q.play(track: track(1), inContext: [track(1), track(2), track(3)], contextTitle: "Likes")
        q.enqueueNext(track(9))
        q.cycleRepeat()
        return q
    }

    func testSnapshotRoundTripKeepsQueueAndModes() throws {
        let q = sampleQueue()
        let data = try JSONEncoder().encode(q.snapshot)
        let decoded = try JSONDecoder().decode(PlaybackQueue.Snapshot.self, from: data)
        let restored = PlaybackQueue(snapshot: decoded, autoplayEnabled: false)
        XCTAssertEqual(restored.current?.id, 1)
        XCTAssertEqual(restored.userUpNext.map(\.id), [9])
        XCTAssertEqual(restored.contextQueue.map(\.id), [2, 3])
        XCTAssertEqual(restored.contextTitle, "Likes")
        XCTAssertEqual(restored.repeatMode, q.repeatMode)
        XCTAssertFalse(restored.autoplayEnabled)
    }

    func testResumeWindow() {
        let now = Date()
        XCTAssertTrue(ResumeWindow.always.allows(savedAt: .distantPast, now: now))
        XCTAssertTrue(ResumeWindow.hour.allows(savedAt: now.addingTimeInterval(-1_800), now: now))
        XCTAssertFalse(ResumeWindow.hour.allows(savedAt: now.addingTimeInterval(-7_200), now: now))
        XCTAssertTrue(ResumeWindow.day.allows(savedAt: now.addingTimeInterval(-7_200), now: now))
        XCTAssertFalse(ResumeWindow.never.allows(savedAt: now, now: now))
    }

    func testSharedStoreIsWritableByOtherUsers() throws {
        let store = PlaybackStateStore(directory: root.appendingPathComponent("Playback"), isShared: true)
        let q = SavedPlaybackQueue(savedAt: Date(), savedBy: "a", queue: sampleQueue().snapshot)
        try store.save(queue: q, position: SavedPlaybackPosition(savedAt: Date(), savedBy: "a", trackID: 1, position: 42))

        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.position.position, 42)
        XCTAssertEqual(loaded.queue.queue.current?.id, 1)

        let fm = FileManager.default
        let dirPerms = try fm.attributesOfItem(atPath: store.directory.path)[.posixPermissions] as? Int
        let filePerms = try fm.attributesOfItem(atPath: store.directory.appendingPathComponent("queue.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(dirPerms, 0o777)
        XCTAssertEqual(filePerms, 0o666)
    }

    @MainActor
    func testRestoresNewestSessionPausedAtPosition() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "cp-persist-\(UUID().uuidString)"))
        defaults.set(true, forKey: PlaybackPersistence.shareAcrossUsersKey)
        let local = PlaybackStateStore(directory: root.appendingPathComponent("local"), isShared: false)
        let shared = PlaybackStateStore(directory: root.appendingPathComponent("shared"), isShared: true)

        // Older local session on track 1, newer shared session (other user) on track 2.
        var older = PlaybackQueue()
        older.play(track: track(1), inContext: [track(1)])
        try local.save(
            queue: SavedPlaybackQueue(savedAt: Date(timeIntervalSinceNow: -600), savedBy: "me", queue: older.snapshot),
            position: SavedPlaybackPosition(savedAt: Date(timeIntervalSinceNow: -600), savedBy: "me", trackID: 1, position: 10))
        var newer = PlaybackQueue()
        newer.play(track: track(2), inContext: [track(2), track(3)])
        try shared.save(
            queue: SavedPlaybackQueue(savedAt: Date(timeIntervalSinceNow: -60), savedBy: "other", queue: newer.snapshot),
            position: SavedPlaybackPosition(savedAt: Date(timeIntervalSinceNow: -60), savedBy: "other", trackID: 2, position: 75))

        let audio = AudioEngine(api: SoundCloudAPI())
        let persistence = PlaybackPersistence(audio: audio, local: local, shared: shared, userName: "me", defaults: defaults)
        persistence.start()

        XCTAssertEqual(audio.currentTrack?.id, 2)
        XCTAssertEqual(audio.position, 75)
        XCTAssertFalse(audio.isPlaying, "Restored sessions start paused")
        XCTAssertEqual(audio.queue.contextQueue.map(\.id), [3])

        // Saving now writes our state to both stores.
        persistence.saveNow()
        XCTAssertEqual(local.load()?.position.trackID, 2)
        XCTAssertEqual(shared.load()?.position.savedBy, "me")
    }

    @MainActor
    func testExpiredOrDisabledSessionIsNotRestored() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "cp-persist-\(UUID().uuidString)"))
        defaults.set(ResumeWindow.hour.rawValue, forKey: PlaybackPersistence.resumeWindowKey)
        let local = PlaybackStateStore(directory: root.appendingPathComponent("local"), isShared: false)
        var q = PlaybackQueue()
        q.play(track: track(1), inContext: [track(1)])
        let old = Date(timeIntervalSinceNow: -7_200)
        try local.save(queue: SavedPlaybackQueue(savedAt: old, savedBy: "me", queue: q.snapshot),
                       position: SavedPlaybackPosition(savedAt: old, savedBy: "me", trackID: 1, position: 5))

        let audio = AudioEngine(api: SoundCloudAPI())
        let unusedShared = PlaybackStateStore(directory: root.appendingPathComponent("shared"), isShared: true)
        PlaybackPersistence(audio: audio, local: local, shared: unusedShared, userName: "me", defaults: defaults).start()
        XCTAssertNil(audio.currentTrack)
    }
}
