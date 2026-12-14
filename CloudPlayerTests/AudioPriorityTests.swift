import Foundation
import os
import XCTest
@testable import CloudPlayer

final class AudioPriorityTests: XCTestCase {
    func testGatePassesThroughWhenNotPrioritizing() async {
        let gate = AudioPriorityGate()
        let isPrioritizing = await gate.isPrioritizingAudio
        XCTAssertFalse(isPrioritizing)
        await gate.waitUntilAudioReady()
    }

    func testGateBlocksWaitersUntilAudioReady() async {
        let gate = AudioPriorityGate()
        await gate.setPrioritizingAudio(true)

        let completed = OSAllocatedUnfairLock(initialState: 0)
        let t1 = Task {
            await gate.waitUntilAudioReady()
            completed.withLock { $0 += 1 }
        }
        let t2 = Task {
            await gate.waitUntilAudioReady()
            completed.withLock { $0 += 1 }
        }

        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(completed.withLock { $0 }, 0, "Waiters should remain suspended while prioritizing audio")

        await gate.setPrioritizingAudio(false)
        await t1.value
        await t2.value
        XCTAssertEqual(completed.withLock { $0 }, 2, "All waiters should resume once audio is ready")
    }

    func testGateWakesCancelledWaiterWithoutBlockingOthers() async {
        let gate = AudioPriorityGate()
        await gate.setPrioritizingAudio(true)

        let cancelledTask = Task {
            await gate.waitUntilAudioReady()
            return Task.isCancelled
        }
        let survivingCompleted = OSAllocatedUnfairLock(initialState: false)
        let survivingTask = Task {
            await gate.waitUntilAudioReady()
            survivingCompleted.withLock { $0 = true }
        }

        try? await Task.sleep(for: .milliseconds(30))
        cancelledTask.cancel()
        let wasCancelled = await cancelledTask.value
        XCTAssertTrue(wasCancelled)
        XCTAssertFalse(survivingCompleted.withLock { $0 })

        await gate.setPrioritizingAudio(false)
        await survivingTask.value
        XCTAssertTrue(survivingCompleted.withLock { $0 })
    }

    func testGateStateHandlerReceivesInitialAndUpdatedStates() async {
        let gate = AudioPriorityGate()
        let observed = OSAllocatedUnfairLock(initialState: [Bool]())
        let token = await gate.addStateHandler { value in
            observed.withLock { $0.append(value) }
        }

        await gate.setPrioritizingAudio(true)
        await gate.setPrioritizingAudio(true) // duplicate should not fire
        await gate.setPrioritizingAudio(false)
        await gate.removeStateHandler(token)
        await gate.setPrioritizingAudio(true) // removed handler should not fire

        XCTAssertEqual(observed.withLock { $0 }, [false, true, false])
    }

    @MainActor
    func testShouldPrioritizeAudioDecisions() {
        // Resolving stream always prioritizes audio
        XCTAssertTrue(AudioEngine.shouldPrioritizeAudio(
            isResolvingStream: true,
            isPlaying: false,
            isBuffering: false,
            isBufferEmpty: false,
            isLikelyToKeepUp: true,
            isBufferFull: true,
            bufferedAhead: 30,
            remainingDuration: 120
        ))

        // Paused and not resolving -> never prioritizes
        XCTAssertFalse(AudioEngine.shouldPrioritizeAudio(
            isResolvingStream: false,
            isPlaying: false,
            isBuffering: false,
            isBufferEmpty: true,
            isLikelyToKeepUp: false,
            isBufferFull: false,
            bufferedAhead: 0,
            remainingDuration: 120
        ))

        // Playing with healthy forward buffer -> does not prioritize
        XCTAssertFalse(AudioEngine.shouldPrioritizeAudio(
            isResolvingStream: false,
            isPlaying: true,
            isBuffering: false,
            isBufferEmpty: false,
            isLikelyToKeepUp: true,
            isBufferFull: false,
            bufferedAhead: 12,
            remainingDuration: 120
        ))

        // Playing but thin forward buffer -> prioritizes audio to prevent a stall
        XCTAssertTrue(AudioEngine.shouldPrioritizeAudio(
            isResolvingStream: false,
            isPlaying: true,
            isBuffering: false,
            isBufferEmpty: false,
            isLikelyToKeepUp: true,
            isBufferFull: false,
            bufferedAhead: 3,
            remainingDuration: 120
        ))

        // Near end of track with rest of track buffered -> does not prioritize
        XCTAssertFalse(AudioEngine.shouldPrioritizeAudio(
            isResolvingStream: false,
            isPlaying: true,
            isBuffering: false,
            isBufferEmpty: false,
            isLikelyToKeepUp: true,
            isBufferFull: false,
            bufferedAhead: 4,
            remainingDuration: 4.5
        ))

        // Buffer full -> does not prioritize
        XCTAssertFalse(AudioEngine.shouldPrioritizeAudio(
            isResolvingStream: false,
            isPlaying: true,
            isBuffering: false,
            isBufferEmpty: false,
            isLikelyToKeepUp: false,
            isBufferFull: true,
            bufferedAhead: 2,
            remainingDuration: 120
        ))
    }

    func testRequestPriorityMapping() {
        XCTAssertEqual(SoundCloudAPI.RequestPriority.high.urlSessionPriority, URLSessionTask.highPriority)
        XCTAssertEqual(SoundCloudAPI.RequestPriority.normal.urlSessionPriority, URLSessionTask.defaultPriority)
        XCTAssertEqual(SoundCloudAPI.RequestPriority.low.urlSessionPriority, URLSessionTask.lowPriority)
    }
}
