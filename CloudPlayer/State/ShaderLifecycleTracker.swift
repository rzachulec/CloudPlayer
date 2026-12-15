import Foundation
import Observation
import os

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Tracks the lifecycle and health of the Metal backdrop shader across both macOS (Focus Mode)
/// and iOS (Now Playing / Queue).
///
/// Prevents forbidden Metal GPU work while backgrounded/asleep, detects cache/surface eviction
/// or stalled renders, and increments `recoveryGeneration` when the app returns to focus so the
/// shader cleanly re-instantiates instead of staying unloaded or frozen.
@MainActor
@Observable
final class ShaderLifecycleTracker {
    static let shared = ShaderLifecycleTracker()

    enum State: String, Sendable {
        case uninitialized
        case warming
        case ready
        case suspended
        case needsRecovery
        case failed
    }

    private(set) var state: State = .uninitialized
    private(set) var isForeground: Bool = true
    /// Incremented whenever active shader views should verify their textures / rebuild their
    /// Metal surface (e.g. returning from background after eviction, waking from display sleep,
    /// or recovering from a failed/deferred render).
    private(set) var recoveryGeneration: Int = 0
    private(set) var lastEvent: String = "init"

    /// Non-isolated mirror of `isForeground` so background Metal render queues can check whether
    /// GPU command submission is permitted without hopping onto `MainActor`.
    nonisolated private static let gpuAllowedLock = OSAllocatedUnfairLock<Bool>(initialState: true)
    nonisolated static var isGPUAllowed: Bool {
        gpuAllowedLock.withLock { $0 }
    }

    private let logger = Logger(subsystem: "local.cloudplayer", category: "ShaderLifecycle")
    private var observers: [NSObjectProtocol] = []
    private var suspendedAt: Date?
    private var consecutiveFailures = 0
    private var retryTask: Task<Void, Never>?
    private var onForegroundCallbacks: [() -> Void] = []

    /// Minimum time hidden/occluded before returning to focus forces a Metal surface refresh.
    private static let staleOcclusionThreshold: TimeInterval = 3.0

    init(observeSystemNotifications: Bool = true) {
        if observeSystemNotifications {
            installObservers()
        }
    }

    /// Registers a closure invoked whenever the app returns to the foreground (used to flush
    /// prewarm requests that were deferred while backgrounded).
    func addForegroundHandler(_ handler: @escaping () -> Void) {
        onForegroundCallbacks.append(handler)
    }

    func markWarming() {
        guard state != .suspended else { return }
        transition(to: .warming, reason: "warming")
    }

    func markReady() {
        consecutiveFailures = 0
        retryTask?.cancel()
        retryTask = nil
        guard isForeground else { return }
        if state != .ready {
            transition(to: .ready, reason: "ready")
        }
    }

    /// Called when a Metal render was skipped because the app was in the background.
    func markDeferredInBackground(reason: String = "background-deferred") {
        transition(to: .needsRecovery, reason: reason)
    }

    /// Called when Metal compilation, command submission, or texture creation fails.
    func markFailed(reason: String) {
        transition(to: .failed, reason: reason)
        guard isForeground else { return }
        consecutiveFailures += 1
        guard consecutiveFailures <= 3 else {
            logger.error("Shader recovery capped after \(self.consecutiveFailures) failures: \(reason, privacy: .public)")
            return
        }
        retryTask?.cancel()
        let attempt = consecutiveFailures
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350 * attempt))
            guard !Task.isCancelled, let self, self.isForeground, self.state != .ready else { return }
            self.triggerRecovery(reason: "retry-\(attempt)")
        }
    }

    /// Forces a recovery check if a visible shader view detects missing output/textures.
    func requestRecoveryIfNeeded(hasValidOutput: Bool, reason: String) {
        guard isForeground else {
            transition(to: .needsRecovery, reason: "\(reason)-while-bg")
            return
        }
        if !hasValidOutput || state == .needsRecovery || state == .failed {
            triggerRecovery(reason: reason)
        }
    }

    // MARK: - Lifecycle Events (internal for unit testing)

    func handleSuspend(reason: String) {
        Self.gpuAllowedLock.withLock { $0 = false }
        isForeground = false
        suspendedAt = Date()
        retryTask?.cancel()
        retryTask = nil
        if state != .needsRecovery && state != .failed {
            transition(to: .suspended, reason: reason)
        } else {
            lastEvent = reason
        }
    }

    func handleResume(reason: String, forceRecovery: Bool = false) {
        Self.gpuAllowedLock.withLock { $0 = true }
        let wasSuspended = !isForeground
        let elapsed = suspendedAt.map { Date().timeIntervalSince($0) } ?? 0
        suspendedAt = nil
        isForeground = true

        let needsHeal = forceRecovery
            || state == .needsRecovery
            || state == .failed
            || (wasSuspended && elapsed >= Self.staleOcclusionThreshold)

        if needsHeal {
            triggerRecovery(reason: reason)
        } else if wasSuspended {
            transition(to: .ready, reason: reason)
        }

        for cb in onForegroundCallbacks {
            cb()
        }
    }

    func handleMemoryPressure(reason: String = "memory-warning") {
        transition(to: .needsRecovery, reason: reason)
        if isForeground {
            triggerRecovery(reason: reason)
        }
    }

    private func triggerRecovery(reason: String) {
        recoveryGeneration &+= 1
        transition(to: .needsRecovery, reason: "\(reason)#gen\(recoveryGeneration)")
    }

    private func transition(to newState: State, reason: String) {
        state = newState
        lastEvent = reason
        logger.debug("Shader state -> \(newState.rawValue, privacy: .public) (\(reason, privacy: .public))")
    }

    // MARK: - Platform Observers

    private func installObservers() {
        let nc = NotificationCenter.default
#if os(iOS)
        let active = UIApplication.shared.applicationState != .background
        isForeground = active
        Self.gpuAllowedLock.withLock { $0 = active }
        if !active {
            state = .suspended
            suspendedAt = Date()
        }

        observers.append(nc.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleSuspend(reason: "ios-background")
            }
        })

        observers.append(nc.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleResume(reason: "ios-will-foreground", forceRecovery: true)
            }
        })

        observers.append(nc.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleResume(reason: "ios-did-become-active", forceRecovery: false)
            }
        })

        observers.append(nc.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleMemoryPressure(reason: "ios-memory-warning")
            }
        })
#elseif os(macOS)
        let wnc = NSWorkspace.shared.notificationCenter

        observers.append(nc.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleSuspend(reason: "mac-app-hidden")
            }
        })

        observers.append(nc.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleResume(reason: "mac-app-unhidden", forceRecovery: true)
            }
        })

        observers.append(nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleResume(reason: "mac-app-active", forceRecovery: false)
            }
        })

        observers.append(nc.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                let anyVisible = NSApp?.windows.contains {
                    $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
                } ?? true
                if anyVisible {
                    self?.handleResume(reason: "mac-window-visible", forceRecovery: false)
                } else {
                    self?.handleSuspend(reason: "mac-window-occluded")
                }
            }
        })

        observers.append(wnc.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleSuspend(reason: "mac-system-sleep")
            }
        })

        observers.append(wnc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleResume(reason: "mac-system-wake", forceRecovery: true)
            }
        })

        observers.append(wnc.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleSuspend(reason: "mac-display-sleep")
            }
        })

        observers.append(wnc.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleResume(reason: "mac-display-wake", forceRecovery: true)
            }
        })
#endif
    }
}
