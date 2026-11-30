import Foundation

/// Auto-dismiss timer for the transient toast. While held (the pointer is over
/// the toast or its context menu is open) it never fires; once released it fires
/// after whatever remained of the original duration, but no sooner than
/// `gracePeriod`, so the toast doesn't vanish the instant the pointer leaves.
@MainActor
final class ToastTimer {
    let gracePeriod: TimeInterval
    private(set) var isHeld = false
    private var deadline: Date?
    private var action: (() -> Void)?
    private var task: Task<Void, Never>?

    init(gracePeriod: TimeInterval = 1.8) {
        self.gracePeriod = gracePeriod
    }

    /// Arms the timer for a new toast, replacing any previous one.
    func start(after duration: TimeInterval, perform action: @escaping () -> Void) {
        self.action = action
        deadline = Date().addingTimeInterval(duration)
        if isHeld {
            cancelTask()
        } else {
            schedule(after: duration)
        }
    }

    func hold() {
        guard !isHeld else { return }
        isHeld = true
        cancelTask()
    }

    func release() {
        guard isHeld else { return }
        isHeld = false
        guard action != nil else { return }
        let remaining = deadline.map { $0.timeIntervalSinceNow } ?? 0
        schedule(after: max(remaining, gracePeriod))
    }

    /// Disarms the timer (e.g. the toast was dismissed some other way).
    func cancel() {
        isHeld = false
        action = nil
        deadline = nil
        cancelTask()
    }

    private func schedule(after delay: TimeInterval) {
        cancelTask()
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            let action = self.action
            self.action = nil
            self.deadline = nil
            self.task = nil
            action?()
        }
    }

    private func cancelTask() {
        task?.cancel()
        task = nil
    }
}
