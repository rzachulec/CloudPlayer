import Foundation
import XCTest
@testable import CloudPlayer

final class PlaybackTests: XCTestCase {
    private func track(_ id: Int) -> SCTrack {
        SCTrack(id: id, title: "Track \(id)", duration: 180_000)
    }

    func testQueueContextAndUserUpNextPriority() {
        var q = PlaybackQueue()
        let list = [track(1), track(2), track(3), track(4)]

        q.play(track: list[1], inContext: list, contextTitle: "Likes")
        XCTAssertEqual(q.current?.id, 2)
        XCTAssertEqual(q.contextQueue.map(\.id), [3, 4])

        // User-queued tracks jump ahead of context
        q.enqueueLater(track(99))
        q.enqueueNext(track(98))
        XCTAssertEqual(q.nextUpPreview?.id, 98)

        XCTAssertEqual(q.advance(manual: true)?.id, 98)
        XCTAssertEqual(q.advance(manual: true)?.id, 99)
        XCTAssertEqual(q.advance(manual: true)?.id, 3)
        XCTAssertEqual(q.advance(manual: true)?.id, 4)
        XCTAssertNil(q.advance(manual: true))
    }

    private func slot(_ section: PlaybackQueue.Section, _ index: Int) -> PlaybackQueue.Slot {
        PlaybackQueue.Slot(section: section, index: index)
    }

    /// Queue: current 1; Queued [90, 91]; context [2, 3, 4, 5].
    private func editableQueue() -> PlaybackQueue {
        var q = PlaybackQueue()
        let list = [track(1), track(2), track(3), track(4), track(5)]
        q.play(track: list[0], inContext: list, contextTitle: "Likes")
        q.enqueueLater(track(90))
        q.enqueueLater(track(91))
        return q
    }

    func testQueueReorderWithinSectionsAndShuffleKeepsContextOrder() {
        var q = editableQueue()
        q.move(in: .userUpNext, fromOffsets: [1], toOffset: 0)
        XCTAssertEqual(q.userUpNext.map(\.id), [91, 90])

        q.move(in: .context, fromOffsets: [3], toOffset: 0)
        XCTAssertEqual(q.contextQueue.map(\.id), [5, 2, 3, 4])
        // Shuffle on/off must restore the user's manual order, not the original one.
        q.toggleShuffle()
        q.toggleShuffle()
        XCTAssertEqual(q.contextQueue.map(\.id), [5, 2, 3, 4])
    }

    func testQueueRemoveAcrossSections() {
        var q = editableQueue()
        q.remove([slot(.userUpNext, 0), slot(.context, 1), slot(.context, 3)])
        XCTAssertEqual(q.userUpNext.map(\.id), [91])
        XCTAssertEqual(q.contextQueue.map(\.id), [2, 4])
        // Removed context tracks don't come back when shuffle is toggled.
        q.toggleShuffle()
        q.toggleShuffle()
        XCTAssertEqual(q.contextQueue.map(\.id), [2, 4])
    }

    func testQueueMoveToUpNextKeepsPlayOrder() {
        var q = editableQueue()
        q.moveToUpNext([slot(.context, 3), slot(.context, 1)], atFront: true)
        XCTAssertEqual(q.userUpNext.map(\.id), [3, 5, 90, 91])
        XCTAssertEqual(q.contextQueue.map(\.id), [2, 4])

        q.moveToUpNext([slot(.userUpNext, 0)], atFront: false)
        XCTAssertEqual(q.userUpNext.map(\.id), [5, 90, 91, 3])
    }

    func testQueueJumpSkipsEarlierItemsInSectionOnly() {
        var q = editableQueue()
        XCTAssertEqual(q.jump(to: slot(.context, 2))?.id, 4)
        XCTAssertEqual(q.current?.id, 4)
        XCTAssertEqual(q.history.map(\.id), [1])
        XCTAssertEqual(q.userUpNext.map(\.id), [90, 91], "Queued tracks are kept")
        XCTAssertEqual(q.contextQueue.map(\.id), [5])

        XCTAssertEqual(q.jump(to: slot(.userUpNext, 1))?.id, 91)
        XCTAssertEqual(q.userUpNext.map(\.id), [])
        XCTAssertNil(q.jump(to: slot(.autoplay, 0)))
    }

    func testQueuePreviousRestartVsSwitch() {
        var q = PlaybackQueue()
        let list = [track(1), track(2), track(3)]
        q.play(track: list[0], inContext: list)
        _ = q.advance(manual: true) // now on 2, history = [1]

        // Past 3.5s → restart current
        XCTAssertEqual(q.previous(currentPosition: 10.0), .restartCurrent)
        XCTAssertEqual(q.current?.id, 2)

        // Under 3.5s → go back to 1, pushing 2 back onto contextQueue
        XCTAssertEqual(q.previous(currentPosition: 1.2), .switchTo(track(1)))
        XCTAssertEqual(q.current?.id, 1)
        XCTAssertEqual(q.contextQueue.first?.id, 2)
    }

    func testQueueRepeatModesAndShuffleRestore() {
        var q = PlaybackQueue()
        let list = (1...10).map(track)
        q.play(track: list[0], inContext: list)

        // Shuffle then unshuffle restores exact original remaining order
        q.toggleShuffle()
        XCTAssertTrue(q.shuffle)
        XCTAssertEqual(Set(q.contextQueue.map(\.id)), Set(2...10))
        q.toggleShuffle()
        XCTAssertFalse(q.shuffle)
        XCTAssertEqual(q.contextQueue.map(\.id), Array(2...10))

        // Repeat one repeats on auto-advance, advances on manual
        q.cycleRepeat() // .all
        q.cycleRepeat() // .one
        XCTAssertEqual(q.repeatMode, .one)
        XCTAssertEqual(q.advance(manual: false)?.id, 1)
        XCTAssertEqual(q.advance(manual: true)?.id, 2)
    }

    func testShuffleOnMidContextIncludesTracksAboveTheStart() {
        var q = PlaybackQueue()
        let list = (1...10).map(track)
        q.play(track: list[4], inContext: list, contextTitle: "Likes") // started from 5
        q.toggleShuffle()
        XCTAssertEqual(Set(q.contextQueue.map(\.id)), Set([1, 2, 3, 4, 6, 7, 8, 9, 10]))
        XCTAssertEqual(q.contextQueue.count, 9)
        // Off again: continues after the current track, in order.
        q.toggleShuffle()
        XCTAssertEqual(q.contextQueue.map(\.id), [6, 7, 8, 9, 10])
    }

    func testShuffleOnLeavesOutPlayedRemovedAndQueuedTracks() {
        var q = PlaybackQueue()
        let list = (1...8).map(track)
        q.play(track: list[2], inContext: list) // started from 3; context [4, 5, 6, 7, 8]
        q.remove([slot(.context, 0)])                       // 4 removed
        q.moveToUpNext([slot(.context, 0)], atFront: true)  // 5 queued
        q.toggleShuffle()
        XCTAssertEqual(Set(q.contextQueue.map(\.id)), Set([1, 2, 6, 7, 8]))

        _ = q.advance(manual: true)                          // plays 5 from Queued
        let played = q.advance(manual: true)!.id            // plays one from the shuffle
        q.toggleShuffle()
        q.toggleShuffle()
        XCTAssertEqual(Set(q.contextQueue.map(\.id)), Set([1, 2, 6, 7, 8]).subtracting([played]))
    }

    func testPlayingWithShuffleOnShufflesTheWholeContext() {
        var q = PlaybackQueue()
        let list = (1...6).map(track)
        q.play(track: list[0], inContext: list)
        q.toggleShuffle()
        q.play(track: list[3], inContext: list) // shuffle stays on
        XCTAssertEqual(Set(q.contextQueue.map(\.id)), Set([1, 2, 3, 5, 6]))
    }

    func testShuffleOverIDsOpensWithALoadedTrackAndCoversEveryID() {
        var q = PlaybackQueue()
        let loaded = (1...5).map(track)
        q.playShuffled(ids: Array(1...2_000), details: loaded, contextTitle: "Likes")
        XCTAssertTrue((1...5).contains(q.current!.id), "opens with a track it can show")
        XCTAssertEqual(Set(q.contextIDs + [q.current!.id]), Set(1...2_000))
        XCTAssertEqual(q.contextIDs.count, 1_999)
        XCTAssertEqual(q.upcomingCount, 1_999)
        // Only loaded tracks show: the run of loaded IDs at the front.
        XCTAssertTrue(q.contextQueue.allSatisfy { (1...5).contains($0.id) })

        var none = PlaybackQueue()
        none.playShuffled(ids: [7, 8], details: [])
        XCTAssertNil(none.current, "nothing to open with")
    }

    func testDetailsLoadAheadAndAdvanceWaitsForThem() {
        var q = PlaybackQueue()
        q.play(track: track(1), inContextIDs: [1, 2, 3, 4], details: [track(1)])
        XCTAssertEqual(q.idsNeedingDetails(window: 2), [2, 3])
        XCTAssertEqual(q.nextContextIDNeedingDetails, 2)
        XCTAssertNil(q.advance(manual: true), "won't move onto a track it can't show")
        XCTAssertEqual(q.current?.id, 1)
        XCTAssertTrue(q.history.isEmpty)

        // 3 no longer exists: it comes back without it and leaves the queue.
        q.addDetails([track(2), track(4)], requested: [2, 3, 4])
        XCTAssertEqual(q.contextIDs, [2, 4])
        XCTAssertNil(q.nextContextIDNeedingDetails)
        XCTAssertEqual(q.advance(manual: true)?.id, 2)
        XCTAssertEqual(q.advance(manual: true)?.id, 4)
        XCTAssertNil(q.advance(manual: true))
    }

    func testQueuedTracksPlayWhileContextDetailsLoad() {
        var q = PlaybackQueue()
        q.play(track: track(1), inContextIDs: [1, 2], details: [track(1)])
        q.enqueueNext(track(90))
        XCTAssertNil(q.nextContextIDNeedingDetails, "Queued plays first")
        XCTAssertEqual(q.advance(manual: true)?.id, 90)
    }

    func testDetailsOnlyKeptForTheContext() {
        var q = PlaybackQueue()
        q.play(track: track(1), inContextIDs: [1, 2], details: (1...3).map(track))
        q.addDetails([], requested: [])
        XCTAssertEqual(Set(q.details.keys), [1, 2], "3 isn't in the context")
    }

    func testSnapshotKeepsEveryIDButFewDetails() throws {
        var q = PlaybackQueue()
        q.playShuffled(ids: Array(1...5_000), details: (1...300).map(track), contextTitle: "Likes")
        let data = try JSONEncoder().encode(q.snapshot)
        let decoded = try JSONDecoder().decode(PlaybackQueue.Snapshot.self, from: data)
        let restored = PlaybackQueue(snapshot: decoded, autoplayEnabled: true)
        XCTAssertEqual(restored.contextIDs, q.contextIDs)
        XCTAssertEqual(restored.contextIDs.count, 4_999)
        XCTAssertLessThanOrEqual(decoded.fullContextSnapshot.count, PlaybackQueue.snapshotContextLimit)
        XCTAssertLessThan(data.count, 200_000)
    }

    func testOldSnapshotWithoutIDsStillRestores() throws {
        // As saved by earlier versions: tracks only.
        let json = """
        {"history": [], "current": {"id": 1, "title": "One", "duration": 1000},
         "userUpNext": [], "autoplayQueue": [], "shuffle": false, "repeatMode": "none",
         "contextQueue": [{"id": 2, "title": "Two", "duration": 1000}, {"id": 3, "title": "Three", "duration": 1000}],
         "unshuffledContext": [{"id": 2, "title": "Two", "duration": 1000}, {"id": 3, "title": "Three", "duration": 1000}],
         "fullContextSnapshot": [{"id": 1, "title": "One", "duration": 1000}, {"id": 2, "title": "Two", "duration": 1000},
                                 {"id": 3, "title": "Three", "duration": 1000}]}
        """
        let decoded = try JSONDecoder().decode(PlaybackQueue.Snapshot.self, from: Data(json.utf8))
        var q = PlaybackQueue(snapshot: decoded, autoplayEnabled: true)
        XCTAssertEqual(q.contextQueue.map(\.id), [2, 3])
        XCTAssertEqual(q.advance(manual: true)?.id, 2)
        q.toggleShuffle()
        XCTAssertEqual(q.contextIDs, [3])
    }

    func testRepeatAllShuffleNeverOpensWithTheTrackThatJustFinished() {
        for _ in 0..<200 {
            var q = PlaybackQueue()
            q.playShuffled(tracks: (1...3).map(track))
            q.cycleRepeat() // .all
            let last = [q.current!.id] + q.contextQueue.map(\.id)
            _ = q.advance(manual: false)
            _ = q.advance(manual: false)
            let next = q.advance(manual: false)! // new round
            XCTAssertNotEqual(next.id, last.last)
            XCTAssertEqual(Set(q.contextQueue.map(\.id) + [next.id]), Set(1...3))
            q.toggleShuffle() // off: the round's other two, without the one playing
            XCTAssertEqual(Set(q.contextQueue.map(\.id)), Set(1...3).subtracting([next.id]))
        }
    }

    func testStreamResolverPrefersAVPlayerCompatibleFormats() {
        let opusHLS = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/1/opus")!,
            preset: "opus_0_0",
            duration: 180_000,
            snipped: false,
            format: SCTranscodingFormat(protocolType: "hls", mimeType: #"audio/ogg; codecs="opus""#),
            quality: "sq"
        )
        let mp3Prog = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/1/prog")!,
            preset: "mp3_0_1",
            duration: 180_000,
            snipped: false,
            format: SCTranscodingFormat(protocolType: "progressive", mimeType: "audio/mpeg"),
            quality: "sq"
        )
        let mp3HLS = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/1/hls")!,
            preset: "mp3_0_1",
            duration: 180_000,
            snipped: false,
            format: SCTranscodingFormat(protocolType: "hls", mimeType: "audio/mpeg"),
            quality: "sq"
        )
        let aacHLS = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/1/aac")!,
            preset: "aac_160k",
            duration: 180_000,
            snipped: false,
            format: SCTranscodingFormat(protocolType: "hls", mimeType: #"audio/mp4; codecs="mp4a.40.2""#),
            quality: "sq"
        )

        XCTAssertNil(StreamResolver.selectBestTranscoding(from: [opusHLS]))
        XCTAssertEqual(StreamResolver.selectBestTranscoding(from: [opusHLS, mp3Prog])?.url, mp3Prog.url)
        XCTAssertEqual(StreamResolver.selectBestTranscoding(from: [opusHLS, mp3Prog, mp3HLS])?.url, mp3HLS.url)
        XCTAssertEqual(StreamResolver.selectBestTranscoding(from: [opusHLS, mp3Prog, mp3HLS, aacHLS])?.url, aacHLS.url)
    }

    func testLossyCollectionPageSkipsMalformedItems() throws {
        let json = """
        {
          "collection": [
            { "created_at": "2026-01-01", "track": { "id": 10, "title": "Good Track", "duration": 120000 } },
            { "bad_entry": 123 },
            { "created_at": "2026-01-02", "track": { "id": 20, "title": "Another Track", "duration": 240000 } }
          ],
          "next_href": "https://api-v2.soundcloud.com/users/1/track_likes?offset=next"
        }
        """
        let page = try JSONDecoder().decode(SCCollectionPage<SCLikeItem>.self, from: Data(json.utf8))
        let validTracks = page.collection.compactMap(\.track)
        XCTAssertEqual(validTracks.map(\.id), [10, 20])
        XCTAssertEqual(page.nextHref, "https://api-v2.soundcloud.com/users/1/track_likes?offset=next")
    }

    @MainActor
    func testAudioEngineUses5HzPositionIntervalAndLivePositionFallback() {
        XCTAssertEqual(AudioEngine.positionUpdateInterval, 0.2, accuracy: 0.0001)
        XCTAssertEqual(AudioEngine.bufferHealthCheckInterval, 1.0, accuracy: 0.0001)

        let engine = AudioEngine(api: SoundCloudAPI())
        var queue = PlaybackQueue()
        queue.play(track: track(101), inContext: [track(101)])
        engine.restore(queue.snapshot, position: 42.5)
        XCTAssertEqual(engine.position, 42.5, accuracy: 0.001)
        XCTAssertEqual(engine.livePosition, 42.5, accuracy: 0.001)
    }

    func testScrubberQuantizesSubPixelWidths() {
        // At 2x Retina, 0.5pt is one physical pixel: tiny sub-pixel deltas coalesce.
        let w1 = NativeThinScrubber.quantizedFillWidth(width: 200, fraction: 0.5001, scale: 2)
        let w2 = NativeThinScrubber.quantizedFillWidth(width: 200, fraction: 0.5009, scale: 2)
        XCTAssertEqual(w1, 100.0)
        XCTAssertEqual(w2, 100.0)
        // Moving past half a pixel advances by exactly 0.5pt.
        let w3 = NativeThinScrubber.quantizedFillWidth(width: 200, fraction: 0.502, scale: 2)
        XCTAssertEqual(w3, 100.5)
        // Clamps out-of-range inputs safely.
        XCTAssertEqual(NativeThinScrubber.quantizedFillWidth(width: 200, fraction: -0.5, scale: 2), 0)
        XCTAssertEqual(NativeThinScrubber.quantizedFillWidth(width: 200, fraction: 1.5, scale: 2), 200)
        XCTAssertEqual(NativeThinScrubber.quantizedFillWidth(width: 200, fraction: 0.251, scale: 1), 50)
    }

    func testWaveformCommentPinsBucketingAndActiveSelection() {
        let c1 = SCComment(id: 1, body: "Intro", timestamp: 10_000, createdAt: nil, user: nil)
        let c2 = SCComment(id: 2, body: "Same slot as c1", timestamp: 10_500, createdAt: nil, user: nil)
        let c3 = SCComment(id: 3, body: "Drop", timestamp: 90_000, createdAt: nil, user: nil)
        let c4 = SCComment(id: 4, body: "Out of range", timestamp: 250_000, createdAt: nil, user: nil)
        let c5 = SCComment(id: 5, body: "No timestamp", timestamp: nil, createdAt: nil, user: nil)

        let pins = WaveformCommentPins.bucket(comments: [c3, c1, c2, c4, c5], duration: 180)
        // Deduplicated same slot (c1 wins over c2), skipped out-of-range/nil, sorted ascending.
        XCTAssertEqual(pins.map(\.id), [1, 3])
        XCTAssertLessThan(pins[0].fraction, pins[1].fraction)

        // Playing within 2.5s window selects nearest pin.
        XCTAssertEqual(
            WaveformCommentPins.activeComment(in: pins, hoveredID: nil, currentTime: 91.5, isPlaying: true)?.id,
            3
        )
        // Outside 2.5s window returns nil.
        XCTAssertNil(
            WaveformCommentPins.activeComment(in: pins, hoveredID: nil, currentTime: 50.0, isPlaying: true)
        )
        // Paused returns nil unless hovered.
        XCTAssertNil(
            WaveformCommentPins.activeComment(in: pins, hoveredID: nil, currentTime: 90.0, isPlaying: false)
        )
        // Hover overrides playback position even when paused.
        XCTAssertEqual(
            WaveformCommentPins.activeComment(in: pins, hoveredID: 1, currentTime: 90.0, isPlaying: false)?.id,
            1
        )
    }

    func testStreamResolverDetectsExpiredLinkErrors() {
        XCTAssertTrue(StreamResolver.isLikelyExpiredLinkError(SoundCloudAPIError.httpStatus(401, nil)))
        XCTAssertTrue(StreamResolver.isLikelyExpiredLinkError(SoundCloudAPIError.httpStatus(403, nil)))
        XCTAssertTrue(StreamResolver.isLikelyExpiredLinkError(SoundCloudAPIError.httpStatus(404, nil)))
        XCTAssertTrue(StreamResolver.isLikelyExpiredLinkError(SoundCloudAPIError.httpStatus(410, nil)))
        XCTAssertTrue(StreamResolver.isLikelyExpiredLinkError(StreamResolverError.noPlayableTranscoding))

        XCTAssertFalse(StreamResolver.isLikelyExpiredLinkError(SoundCloudAPIError.httpStatus(500, nil)))
        XCTAssertFalse(StreamResolver.isLikelyExpiredLinkError(SoundCloudAPIError.httpStatus(429, nil)))
        XCTAssertFalse(StreamResolver.isLikelyExpiredLinkError(StreamResolverError.trackBlocked))
    }

    func testStreamResolverURLExpiryParsing() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let expiredURL = try XCTUnwrap(URL(string: "https://cf-hls-media.sndcdn.com/playlist.m3u8?Expires=1699999990&Signature=abc"))
        XCTAssertEqual(StreamResolver.urlExpiryDate(for: expiredURL), Date(timeIntervalSince1970: 1_699_999_990))
        XCTAssertTrue(StreamResolver.isURLExpired(expiredURL, now: now))

        let soonURL = try XCTUnwrap(URL(string: "https://cf-hls-media.sndcdn.com/playlist.m3u8?exp=1700000020"))
        XCTAssertTrue(StreamResolver.isURLExpired(soonURL, now: now, leeway: 30))
        XCTAssertFalse(StreamResolver.isURLExpired(soonURL, now: now, leeway: 10))

        let freshURL = try XCTUnwrap(URL(string: "https://cf-hls-media.sndcdn.com/playlist.m3u8?Expires=1700003600"))
        XCTAssertFalse(StreamResolver.isURLExpired(freshURL, now: now))

        let noExpiryURL = try XCTUnwrap(URL(string: "https://cf-hls-media.sndcdn.com/playlist.m3u8?Policy=xyz"))
        XCTAssertNil(StreamResolver.urlExpiryDate(for: noExpiryURL))
        XCTAssertFalse(StreamResolver.isURLExpired(noExpiryURL, now: now))

        let localURL = URL(fileURLWithPath: "/tmp/track.mp3")
        XCTAssertFalse(StreamResolver.isURLExpired(localURL, now: now))
    }

    @MainActor
    func testShouldRefreshPausedRemoteItem() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let localURL = URL(fileURLWithPath: "/tmp/track.mp3")
        let remoteNoExpiry = try XCTUnwrap(URL(string: "https://cf-hls-media.sndcdn.com/playlist.m3u8"))
        let remoteExpired = try XCTUnwrap(URL(string: "https://cf-hls-media.sndcdn.com/playlist.m3u8?Expires=1699999900"))

        XCTAssertFalse(AudioEngine.shouldRefreshPausedRemoteItem(
            url: localURL,
            loadedAt: now.addingTimeInterval(-86_400),
            now: now
        ))
        XCTAssertTrue(AudioEngine.shouldRefreshPausedRemoteItem(
            url: remoteExpired,
            loadedAt: now.addingTimeInterval(-5),
            now: now
        ))
        XCTAssertTrue(AudioEngine.shouldRefreshPausedRemoteItem(
            url: remoteNoExpiry,
            loadedAt: now.addingTimeInterval(-AudioEngine.maxPausedRemoteItemAge),
            now: now
        ))
        XCTAssertFalse(AudioEngine.shouldRefreshPausedRemoteItem(
            url: remoteNoExpiry,
            loadedAt: now.addingTimeInterval(-60),
            now: now
        ))
    }
}
