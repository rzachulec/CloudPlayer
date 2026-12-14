import Foundation

/// Coordinates network activity so active audio stream resolution and buffering
/// are not starved by artwork, waveforms, comments, or background syncs on slow connections.
actor AudioPriorityGate {
    static let shared = AudioPriorityGate()

    private(set) var isPrioritizingAudio = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var stateHandlers: [UUID: @Sendable (Bool) -> Void] = [:]

    /// Registers a callback invoked whenever `isPrioritizingAudio` changes.
    /// Returns a token that can be passed to `removeStateHandler(_:)`.
    @discardableResult
    func addStateHandler(_ handler: @escaping @Sendable (Bool) -> Void) -> UUID {
        let id = UUID()
        stateHandlers[id] = handler
        handler(isPrioritizingAudio)
        return id
    }

    func removeStateHandler(_ id: UUID) {
        stateHandlers[id] = nil
    }

    func setPrioritizingAudio(_ prioritizing: Bool) {
        guard isPrioritizingAudio != prioritizing else { return }
        isPrioritizingAudio = prioritizing
        for handler in stateHandlers.values {
            handler(prioritizing)
        }
        if !prioritizing {
            let pending = waiters
            waiters.removeAll()
            for continuation in pending.values {
                continuation.resume()
            }
        }
    }

    /// Suspends until audio is no longer actively resolving or buffering (or the calling task is cancelled).
    func waitUntilAudioReady() async {
        guard isPrioritizingAudio, !Task.isCancelled else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !isPrioritizingAudio || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            continuation.resume()
        }
    }
}
