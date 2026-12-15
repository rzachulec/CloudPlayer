import Testing
@testable import CloudPlayer

@Suite("ShaderLifecycleTracker")
@MainActor
struct ShaderLifecycleTrackerTests {
    @Test("Suspending blocks GPU work and resuming with forceRecovery increments generation")
    func suspendAndResumeRecovery() {
        let tracker = ShaderLifecycleTracker(observeSystemNotifications: false)
        tracker.markReady()
        #expect(tracker.state == .ready)
        #expect(tracker.isForeground == true)
        #expect(tracker.recoveryGeneration == 0)

        var foregroundCallbacks = 0
        tracker.addForegroundHandler { foregroundCallbacks += 1 }

        tracker.handleSuspend(reason: "test-sleep")
        #expect(tracker.isForeground == false)
        #expect(tracker.state == .suspended)
        #expect(ShaderLifecycleTracker.isGPUAllowed == false)

        tracker.handleResume(reason: "test-wake", forceRecovery: true)
        #expect(tracker.isForeground == true)
        #expect(ShaderLifecycleTracker.isGPUAllowed == true)
        #expect(tracker.state == .needsRecovery)
        #expect(tracker.recoveryGeneration == 1)
        #expect(foregroundCallbacks == 1)

        tracker.markReady()
        #expect(tracker.state == .ready)
    }

    @Test("Work deferred in background automatically triggers recovery on resume")
    func deferredBackgroundWorkRecoversOnResume() {
        let tracker = ShaderLifecycleTracker(observeSystemNotifications: false)
        tracker.markReady()

        tracker.handleSuspend(reason: "test-bg")
        tracker.markDeferredInBackground(reason: "track-changed-in-bg")
        #expect(tracker.state == .needsRecovery)

        tracker.handleResume(reason: "test-active", forceRecovery: false)
        #expect(tracker.recoveryGeneration == 1)
        #expect(tracker.state == .needsRecovery)
    }

    @Test("Memory pressure in background waits until foreground to bump recovery generation")
    func memoryPressureInBackgroundWaitsForForeground() {
        let tracker = ShaderLifecycleTracker(observeSystemNotifications: false)
        tracker.markReady()

        tracker.handleSuspend(reason: "test-bg")
        tracker.handleMemoryPressure(reason: "test-mem")
        #expect(tracker.state == .needsRecovery)
        #expect(tracker.recoveryGeneration == 0)

        tracker.handleResume(reason: "test-fg", forceRecovery: false)
        #expect(tracker.recoveryGeneration == 1)
    }

    @Test("Missing output in foreground immediately triggers recovery")
    func missingOutputRequestsRecovery() {
        let tracker = ShaderLifecycleTracker(observeSystemNotifications: false)
        tracker.markReady()
        tracker.requestRecoveryIfNeeded(hasValidOutput: true, reason: "healthy")
        #expect(tracker.recoveryGeneration == 0)

        tracker.requestRecoveryIfNeeded(hasValidOutput: false, reason: "blank-surface")
        #expect(tracker.recoveryGeneration == 1)
        #expect(tracker.state == .needsRecovery)
    }
}
