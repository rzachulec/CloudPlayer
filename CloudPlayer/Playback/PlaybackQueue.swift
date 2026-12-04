import Foundation

enum PlaybackRepeatMode: String, Codable, Equatable, Sendable {
    case none
    case one
    case all

    var next: PlaybackRepeatMode {
        switch self {
        case .none: .all
        case .all: .one
        case .one: .none
        }
    }
}

enum PreviousTrackAction: Equatable, Sendable {
    case none
    case restartCurrent
    case switchTo(SCTrack)
}

/// Pure-Swift value-type playback queue state machine.
///
/// Separates explicitly queued tracks (`userUpNext`) from the active listening context (e.g. Likes
/// or a playlist) and lazy related tracks (`autoplayQueue`).
///
/// The context is held as track IDs: a shuffle of thousands of likes is a list of numbers, not
/// thousands of full tracks. Details (title, artwork, stream info) live once in `details`, for
/// the IDs that have them; the engine loads the next few dozen ahead of playback (see
/// `idsNeedingDetails(window:)`), and `contextQueue` shows the loaded run at the front.
struct PlaybackQueue: Equatable, Sendable {
    private(set) var history: [SCTrack] = []
    private(set) var current: SCTrack?
    private(set) var userUpNext: [SCTrack] = []
    private(set) var autoplayQueue: [SCTrack] = []
    private(set) var contextTitle: String?

    private(set) var shuffle: Bool = false
    private(set) var repeatMode: PlaybackRepeatMode = .none
    var autoplayEnabled: Bool = true

    /// The context still to play, in play order (shuffled or not).
    private(set) var contextIDs: [Int] = []
    /// The context after the current track, in context order: what plays with shuffle off.
    private var orderedIDs: [Int] = []
    /// The context above the track it started from, not yet played: not in the in-order queue
    /// (that continues after the current track), but in the shuffle with the rest.
    private var aboveIDs: [Int] = []
    /// The whole context, in order, for Repeat All's next round.
    private var allContextIDs: [Int] = []
    /// Details of context tracks, by ID, for those loaded so far.
    private(set) var details: [Int: SCTrack] = [:]

    /// The front of the context whose details are loaded: what the queue can show and play now.
    var contextQueue: [SCTrack] {
        var run: [SCTrack] = []
        for id in contextIDs {
            guard let track = details[id] else { break }
            run.append(track)
        }
        return run
    }

    var nextUpPreview: SCTrack? {
        if let first = userUpNext.first { return first }
        if let first = contextIDs.first { return details[first] }
        if repeatMode == .all, !allContextIDs.isEmpty { return nil }
        if autoplayEnabled, let first = autoplayQueue.first { return first }
        return nil
    }

    var upcomingCount: Int {
        userUpNext.count + contextIDs.count + (autoplayEnabled ? autoplayQueue.count : 0)
    }

    /// IDs among the next `window` of the context whose details aren't loaded yet.
    func idsNeedingDetails(window: Int) -> [Int] {
        contextIDs.prefix(window).filter { details[$0] == nil }
    }

    /// The context track that plays next if its details aren't loaded yet: the engine loads them
    /// before advancing (`advance` won't move onto a track it can't show).
    var nextContextIDNeedingDetails: Int? {
        guard userUpNext.isEmpty, let first = contextIDs.first, details[first] == nil else { return nil }
        return first
    }

    /// Stores loaded details. IDs in `requested` that didn't come back no longer exist (deleted or
    /// private tracks) and leave the context. Details the context no longer needs are dropped.
    mutating func addDetails(_ tracks: [SCTrack], requested: [Int]) {
        for track in tracks { details[track.id] = track }
        let missing = Set(requested).subtracting(tracks.map(\.id))
        if !missing.isEmpty {
            contextIDs.removeAll { missing.contains($0) }
            orderedIDs.removeAll { missing.contains($0) }
            aboveIDs.removeAll { missing.contains($0) }
            allContextIDs.removeAll { missing.contains($0) }
        }
        // Every list, not only the whole context: one restored from an older snapshot (capped)
        // can have upcoming IDs the whole-context list lacks.
        let needed = Set(allContextIDs).union(contextIDs).union(orderedIDs).union(aboveIDs)
        details = details.filter { needed.contains($0.key) }
    }

    // MARK: - Persistence

    /// Everything needed to rebuild the queue after a relaunch (or on another macOS user's copy).
    /// The track arrays carry the context's loaded tracks, for display and for older app versions;
    /// the ID lists (optional, absent from older snapshots) carry the whole context.
    struct Snapshot: Codable, Equatable, Sendable {
        var history: [SCTrack]
        var current: SCTrack?
        var userUpNext: [SCTrack]
        var contextQueue: [SCTrack]
        var autoplayQueue: [SCTrack]
        var contextTitle: String?
        var shuffle: Bool
        var repeatMode: PlaybackRepeatMode
        var unshuffledContext: [SCTrack]
        var fullContextSnapshot: [SCTrack]
        var contextIDs: [Int]?
        var orderedIDs: [Int]?
        var aboveIDs: [Int]?
        var allContextIDs: [Int]?
    }

    /// Saved track details are capped so the file stays small; IDs aren't (a number each).
    static let snapshotContextLimit = 100
    static let snapshotHistoryLimit = 50

    var snapshot: Snapshot {
        let cap = Self.snapshotContextLimit
        func loaded(_ ids: [Int]) -> [SCTrack] {
            Array(ids.lazy.compactMap { details[$0] }.prefix(cap))
        }
        return Snapshot(
            history: Array(history.suffix(Self.snapshotHistoryLimit)),
            current: current,
            userUpNext: Array(userUpNext.prefix(cap)),
            contextQueue: Array(contextQueue.prefix(cap)),
            autoplayQueue: Array(autoplayQueue.prefix(cap)),
            contextTitle: contextTitle,
            shuffle: shuffle,
            repeatMode: repeatMode,
            unshuffledContext: loaded(orderedIDs),
            fullContextSnapshot: loaded(allContextIDs),
            contextIDs: contextIDs,
            orderedIDs: orderedIDs,
            aboveIDs: aboveIDs,
            allContextIDs: allContextIDs
        )
    }

    /// Rebuilds from a snapshot. `autoplayEnabled` stays a local preference.
    init(snapshot s: Snapshot, autoplayEnabled: Bool) {
        history = s.history
        current = s.current
        userUpNext = s.userUpNext
        autoplayQueue = s.autoplayQueue
        contextTitle = s.contextTitle
        shuffle = s.shuffle
        repeatMode = s.repeatMode
        contextIDs = s.contextIDs ?? s.contextQueue.map(\.id)
        orderedIDs = s.orderedIDs ?? s.unshuffledContext.map(\.id)
        aboveIDs = s.aboveIDs ?? []
        allContextIDs = s.allContextIDs ?? s.fullContextSnapshot.map(\.id)
        for track in s.fullContextSnapshot + s.unshuffledContext + s.contextQueue {
            details[track.id] = track
        }
        self.autoplayEnabled = autoplayEnabled
    }

    init() {}

    // MARK: - Starting a context

    /// Starts playing `track` within `context` (e.g., clicking row N in a playlist).
    mutating func play(track: SCTrack, inContext context: [SCTrack], contextTitle: String? = nil) {
        play(track: track, inContextIDs: context.map(\.id), details: context, contextTitle: contextTitle)
    }

    /// Starts playing `track` within a context given as IDs (e.g. every like), with whatever
    /// details are already at hand; the rest load as playback nears them.
    mutating func play(track: SCTrack, inContextIDs context: [Int], details known: [SCTrack], contextTitle: String? = nil) {
        if let prev = current, prev.id != track.id {
            pushHistory(prev)
        }
        current = track
        self.contextTitle = contextTitle
        autoplayQueue = []
        allContextIDs = context.isEmpty ? [track.id] : context
        details = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        if let idx = context.firstIndex(of: track.id) {
            orderedIDs = Array(context.dropFirst(idx + 1))
            aboveIDs = context.prefix(idx).filter { $0 != track.id }
        } else {
            orderedIDs = context.filter { $0 != track.id }
            aboveIDs = []
        }
        // Shuffled, the whole context plays, not only what follows the chosen track.
        contextIDs = shuffle ? shufflePool() : orderedIDs
    }

    /// Starts a shuffled session from `tracks`.
    mutating func playShuffled(tracks: [SCTrack], contextTitle: String? = nil) {
        playShuffled(ids: tracks.map(\.id), details: tracks, contextTitle: contextTitle)
    }

    /// Starts a shuffled session over `ids`. It opens with a track whose details are at hand (one
    /// at random among them), so playback starts at once; nothing happens if none are.
    mutating func playShuffled(ids: [Int], details known: [SCTrack], contextTitle: String? = nil) {
        let byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var order = ids.shuffled()
        guard let at = order.firstIndex(where: { byID[$0] != nil }), let first = byID[order[at]] else { return }
        order.remove(at: at)
        shuffle = true
        if let prev = current, prev.id != first.id {
            pushHistory(prev)
        }
        current = first
        self.contextTitle = contextTitle
        autoplayQueue = []
        details = byID
        allContextIDs = ids
        orderedIDs = ids.filter { $0 != first.id }
        aboveIDs = []
        contextIDs = order
    }

    /// The context's unplayed tracks, above the starting point and after the current one, shuffled.
    /// Tracks removed from the queue or moved to Queued stay out.
    private func shufflePool() -> [Int] {
        (aboveIDs + orderedIDs).filter { $0 != current?.id }.shuffled()
    }

    /// Repeat All's next round: the whole context again, reshuffled if shuffling, never opening
    /// with the track playing now (the one that will just have finished).
    private mutating func startRound() {
        var pool = shuffle ? allContextIDs.shuffled() : allContextIDs
        if shuffle, pool.count > 1, pool[0] == current?.id {
            pool.swapAt(0, Int.random(in: 1..<pool.count))
        }
        contextIDs = pool
        orderedIDs = allContextIDs
        aboveIDs = []
    }

    private mutating func pushHistory(_ track: SCTrack) {
        history.append(track)
        if history.count > 200 { history.removeFirst(history.count - 200) }
    }

    mutating func enqueueNext(_ track: SCTrack) {
        userUpNext.insert(track, at: 0)
    }

    mutating func enqueueLater(_ track: SCTrack) {
        userUpNext.append(track)
    }

    mutating func setAutoplayTracks(_ tracks: [SCTrack]) {
        var existingIDs = Set(([current].compactMap { $0 } + history + userUpNext).map(\.id))
        existingIDs.formUnion(contextIDs)
        autoplayQueue = tracks.filter { !existingIDs.contains($0.id) }
    }

    // MARK: - Moving through the queue

    /// Moves to the next track and returns it, or nil when there's none, or when the next one is
    /// a context track whose details aren't loaded yet (see `nextContextIDNeedingDetails`).
    mutating func advance(manual: Bool) -> SCTrack? {
        if !manual, repeatMode == .one, let current {
            return current
        }
        if userUpNext.isEmpty, contextIDs.isEmpty, repeatMode == .all, !allContextIDs.isEmpty {
            startRound()
        }

        let next: SCTrack
        if !userUpNext.isEmpty {
            next = userUpNext.removeFirst()
        } else if let id = contextIDs.first {
            guard let track = details[id] else { return nil }
            contextIDs.removeFirst()
            orderedIDs.removeAll { $0 == id }
            aboveIDs.removeAll { $0 == id }
            next = track
        } else if autoplayEnabled, !autoplayQueue.isEmpty {
            next = autoplayQueue.removeFirst()
        } else {
            return nil
        }

        if let prev = current {
            pushHistory(prev)
        }
        current = next
        // Lay out the next round now, so its first tracks load ahead like any other.
        if userUpNext.isEmpty, contextIDs.isEmpty, repeatMode == .all, !allContextIDs.isEmpty {
            startRound()
        }
        return next
    }

    mutating func previous(currentPosition: Double) -> PreviousTrackAction {
        guard let cur = current else { return .none }
        if currentPosition > 3.5 || history.isEmpty {
            return .restartCurrent
        }
        let prev = history.removeLast()
        details[cur.id] = cur
        contextIDs.insert(cur.id, at: 0)
        orderedIDs.insert(cur.id, at: 0)
        if !allContextIDs.contains(cur.id) { allContextIDs.insert(cur.id, at: 0) }
        current = prev
        return .switchTo(prev)
    }

    mutating func toggleShuffle() {
        shuffle.toggle()
        if shuffle {
            // The whole context, not only what follows the current track: started from row 500,
            // the 499 above it are in the shuffle too (see `shufflePool`).
            contextIDs = shufflePool()
        } else {
            contextIDs = orderedIDs
        }
    }

    mutating func cycleRepeat() {
        repeatMode = repeatMode.next
    }

    mutating func moveUserUpNext(fromOffsets source: IndexSet, toOffset destination: Int) {
        moveElements(in: &userUpNext, fromOffsets: source, toOffset: destination)
    }

    mutating func removeUserUpNext(at offsets: IndexSet) {
        for idx in offsets.sorted(by: >) where userUpNext.indices.contains(idx) {
            userUpNext.remove(at: idx)
        }
    }

    mutating func removeFromContext(at offsets: IndexSet) {
        for idx in offsets.sorted(by: >) where contextIDs.indices.contains(idx) {
            let removed = contextIDs.remove(at: idx)
            orderedIDs.removeAll { $0 == removed }
            aboveIDs.removeAll { $0 == removed }
        }
    }

    mutating func clearUpcoming() {
        userUpNext.removeAll()
        contextIDs.removeAll()
        orderedIDs.removeAll()
        aboveIDs.removeAll()
        autoplayQueue.removeAll()
    }

    // MARK: - Editing the upcoming queue (Up Next drawer)

    /// The editable parts of the upcoming queue, in play order.
    enum Section: Int, Hashable, Sendable, CaseIterable {
        case userUpNext, context, autoplay
    }

    /// A position in the upcoming queue.
    struct Slot: Hashable, Sendable {
        let section: Section
        let index: Int
    }

    func tracks(in section: Section) -> [SCTrack] {
        switch section {
        case .userUpNext: return userUpNext
        case .context: return contextQueue
        case .autoplay: return autoplayQueue
        }
    }

    func track(at slot: Slot) -> SCTrack? {
        let list = tracks(in: slot.section)
        return list.indices.contains(slot.index) ? list[slot.index] : nil
    }

    mutating func move(in section: Section, fromOffsets source: IndexSet, toOffset destination: Int) {
        switch section {
        case .userUpNext:
            moveElements(in: &userUpNext, fromOffsets: source, toOffset: destination)
        case .context:
            moveElements(in: &contextIDs, fromOffsets: source, toOffset: destination)
            // With shuffle off the visible order *is* the context order: keep it when shuffle toggles.
            if !shuffle { orderedIDs = contextIDs }
        case .autoplay:
            moveElements(in: &autoplayQueue, fromOffsets: source, toOffset: destination)
        }
    }

    /// Removes the tracks at `slots` (any sections, any order).
    mutating func remove(_ slots: Set<Slot>) {
        _ = take(slots)
    }

    /// Moves the tracks at `slots` into Queued, keeping their play order: to the front ("Play Next")
    /// or the end ("Play Later").
    mutating func moveToUpNext(_ slots: Set<Slot>, atFront: Bool) {
        let moving = take(slots)
        if atFront {
            userUpNext.insert(contentsOf: moving, at: 0)
        } else {
            userUpNext.append(contentsOf: moving)
        }
    }

    /// Plays the track at `slot` now. Tracks queued ahead of it in the same section are skipped;
    /// other sections are untouched (Queued tracks still play before the rest of the context).
    mutating func jump(to slot: Slot) -> SCTrack? {
        guard let target = track(at: slot) else { return nil }
        if let prev = current {
            history.append(prev)
            if history.count > 200 { history.removeFirst(history.count - 200) }
        }
        let skipped = Set((0...slot.index).map { Slot(section: slot.section, index: $0) })
        _ = take(skipped)
        current = target
        return target
    }

    /// Removes and returns the tracks at `slots` in play order (section order, then index).
    private mutating func take(_ slots: Set<Slot>) -> [SCTrack] {
        let ordered = slots.sorted { ($0.section.rawValue, $0.index) < ($1.section.rawValue, $1.index) }
        let taken = ordered.compactMap { track(at: $0) }
        for section in Section.allCases {
            let offsets = IndexSet(slots.filter { $0.section == section }.map(\.index))
            guard !offsets.isEmpty else { continue }
            switch section {
            case .userUpNext:
                removeUserUpNext(at: offsets)
            case .context:
                removeFromContext(at: offsets)
            case .autoplay:
                for idx in offsets.sorted(by: >) where autoplayQueue.indices.contains(idx) {
                    autoplayQueue.remove(at: idx)
                }
            }
        }
        return taken
    }

    private func moveElements<Element>(in array: inout [Element], fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.sorted().compactMap { array.indices.contains($0) ? array[$0] : nil }
        for idx in source.sorted(by: >) where array.indices.contains(idx) {
            array.remove(at: idx)
        }
        let adjustedDest = destination - source.filter { $0 < destination }.count
        let clamped = min(max(adjustedDest, 0), array.count)
        array.insert(contentsOf: moving, at: clamped)
    }
}
