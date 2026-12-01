import Foundation
import Observation
import OSLog

/// The signed-in user's own playlists and every edit made to them this session: create, rename /
/// re-describe / change privacy, delete, and add or remove tracks.
///
/// SoundCloud replaces a playlist's whole tracklist on every update, so each track edit re-reads the
/// playlist first and edits to one playlist run one at a time; two quick "Add to Playlist" clicks
/// can't overwrite each other.
///
/// Screens show playlists through `current(_:)` and `isDeleted(_:)`, so an edit shows up everywhere
/// at once instead of waiting for SoundCloud (and the cached copies) to catch up.
@MainActor
@Observable
final class PlaylistStore {
    /// The user's own playlists (not albums), newest edits applied. Feeds "Add to Playlist".
    private(set) var owned: [SCPlaylist] = []
    private(set) var isLoaded = false
    /// Latest known version of every playlist edited this session, by ID.
    private(set) var edited: [Int: SCPlaylist] = [:]
    /// Playlists created this session, newest first (the library list may not include them yet).
    private(set) var created: [SCPlaylist] = []
    private(set) var deletedIDs: Set<Int> = []
    /// Bumped whenever a playlist's tracks change, so an open detail page reloads them.
    private(set) var trackRevisions: [Int: Int] = [:]

    var onToast: ((String, URL?) -> Void)?

    private let api: SoundCloudAPI
    private var pending: [Int: Task<Void, Never>] = [:]
    private var loadTask: Task<Void, Never>?
    private let logger = Logger(subsystem: "local.cloudplayer", category: "PlaylistStore")

    init(api: SoundCloudAPI) {
        self.api = api
    }

    // MARK: - Reading

    /// `playlist` with this session's edits applied.
    func current(_ playlist: SCPlaylist) -> SCPlaylist {
        guard let id = playlist.id, let newer = edited[id] else { return playlist }
        return newer
    }

    func isDeleted(_ playlist: SCPlaylist) -> Bool {
        playlist.id.map(deletedIDs.contains) ?? false
    }

    func trackRevision(of playlist: SCPlaylist) -> Int {
        playlist.id.flatMap { trackRevisions[$0] } ?? 0
    }

    /// Applies this session's edits, deletions and new playlists to a list fetched from SoundCloud.
    func applyEdits(to list: [SCPlaylist], includeCreated: Bool) -> [SCPlaylist] {
        var result = list.filter { !isDeleted($0) }.map(current)
        if includeCreated {
            let present = Set(result.compactMap(\.id))
            let fresh = created.filter { pl in pl.id.map { !present.contains($0) } ?? false && !isDeleted(pl) }
            result = fresh.map(current) + result
        }
        return result
    }

    func reload(userID: Int) {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fetched = try await self.api.fetchAllOwnPlaylists(userID: userID)
                guard !Task.isCancelled else { return }
                self.owned = fetched
                self.isLoaded = true
            } catch {
                self.logger.notice("Couldn't load own playlists: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Owned playlists for menus: this session's edits applied, newest-created first.
    var menuPlaylists: [SCPlaylist] {
        applyEdits(to: owned, includeCreated: true)
    }

    // MARK: - Track edits

    /// Adds `tracks` to the end of `playlist`, skipping ones already in it.
    func add(_ tracks: [SCTrack], to playlist: SCPlaylist) {
        guard let id = playlist.id, !tracks.isEmpty else { return }
        let title = current(playlist).title
        let art = tracks.first?.resolvedArtworkURL(size: .small)
        enqueue(id) { [weak self] in
            guard let self else { return }
            do {
                let ids = try await self.api.fetchPlaylist(id: id).trackIDs
                let existing = Set(ids)
                var seen = Set<Int>()
                let toAdd = tracks.map(\.id).filter { !existing.contains($0) && seen.insert($0).inserted }
                guard !toAdd.isEmpty else {
                    self.onToast?(tracks.count == 1 ? "Already in “\(title)”" : "All already in “\(title)”", art)
                    return
                }
                let updated = try await self.api.updatePlaylist(id: id, trackIDs: ids + toAdd)
                self.store(updated, fallback: playlist, trackIDs: ids + toAdd)
                let what = toAdd.count == 1
                    ? "“\(tracks.first { $0.id == toAdd[0] }?.title ?? "track")”"
                    : "\(toAdd.count) tracks"
                self.onToast?("Added \(what) to “\(title)”", art)
            } catch {
                self.logger.error("Add to playlist \(id) failed: \(error.localizedDescription, privacy: .public)")
                self.onToast?("Couldn't add to “\(title)”. Try again.", art)
            }
        }
    }

    /// Removes one occurrence of `track` from `playlist`. `completion(false)` means it was not removed.
    func remove(_ track: SCTrack, from playlist: SCPlaylist, completion: ((Bool) -> Void)? = nil) {
        guard let id = playlist.id else { completion?(false); return }
        let title = current(playlist).title
        let art = track.resolvedArtworkURL(size: .small)
        enqueue(id) { [weak self] in
            guard let self else { return }
            do {
                var ids = try await self.api.fetchPlaylist(id: id).trackIDs
                if let index = ids.firstIndex(of: track.id) {
                    ids.remove(at: index)
                    let updated = try await self.api.updatePlaylist(id: id, trackIDs: ids)
                    self.store(updated, fallback: playlist, trackIDs: ids)
                }
                self.onToast?("Removed “\(track.title)” from “\(title)”", art)
                completion?(true)
            } catch {
                self.logger.error("Remove from playlist \(id) failed: \(error.localizedDescription, privacy: .public)")
                self.onToast?("Couldn't remove from “\(title)”. Try again.", art)
                completion?(false)
            }
        }
    }

    // MARK: - Playlist edits

    @discardableResult
    func create(title: String, description: String, isPrivate: Bool, tracks: [SCTrack] = []) async throws -> SCPlaylist {
        let made = try await api.createPlaylist(
            title: title,
            description: description,
            sharing: isPrivate ? "private" : "public",
            trackIDs: tracks.map(\.id)
        )
        created.insert(made, at: 0)
        if let id = made.id { edited[id] = made }
        let what = tracks.count == 1 ? "with “\(tracks[0].title)”" : (tracks.isEmpty ? "" : "with \(tracks.count) tracks")
        onToast?("Created “\(made.title)” \(what)".trimmingCharacters(in: .whitespaces), tracks.first?.resolvedArtworkURL(size: .small))
        return made
    }

    func updateDetails(of playlist: SCPlaylist, title: String, description: String, isPrivate: Bool) async throws {
        guard let id = playlist.id else { return }
        let before = current(playlist)
        let sharing = isPrivate ? "private" : "public"
        // Optimistic: every screen shows the new details while the request runs.
        edited[id] = before.with(title: title, description: .some(description), sharing: sharing)
        do {
            let updated = try await api.updatePlaylist(id: id, title: title, description: description, sharing: sharing)
            // Keep the tracks we already have; the response may hold only ID stubs.
            edited[id] = before.mergingTracks(from: updated).with(
                title: updated.title,
                description: .some(updated.description),
                sharing: updated.sharing ?? sharing
            )
            replaceOwned(edited[id]!)
        } catch {
            edited[id] = before
            throw error
        }
    }

    func delete(_ playlist: SCPlaylist) async throws {
        guard let id = playlist.id else { return }
        try await api.deletePlaylist(id: id)
        deletedIDs.insert(id)
        owned.removeAll { $0.id == id }
        onToast?("Deleted “\(current(playlist).title)”", nil)
    }

    func reset() {
        loadTask?.cancel()
        pending.values.forEach { $0.cancel() }
        pending.removeAll()
        owned = []
        isLoaded = false
        edited = [:]
        created = []
        deletedIDs = []
        trackRevisions = [:]
    }

    // MARK: - Helpers

    /// Runs `work` after any earlier edit to the same playlist has finished.
    private func enqueue(_ id: Int, _ work: @escaping @MainActor () async -> Void) {
        let previous = pending[id]
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        pending[id] = task
        Task { @MainActor [weak self] in
            await task.value
            if self?.pending[id] == task { self?.pending[id] = nil }
        }
    }

    private func store(_ updated: SCPlaylist, fallback: SCPlaylist, trackIDs: [Int]) {
        guard let id = updated.id ?? fallback.id else { return }
        let base = current(fallback)
        // The PUT response's tracks may be stubs, which is fine: detail pages hydrate them.
        let tracks = updated.tracks ?? trackIDs.map { SCTrackOrStub(id: $0) }
        let merged = SCPlaylist(
            id: id,
            urn: updated.urn ?? base.urn,
            title: updated.title,
            permalinkURL: updated.permalinkURL ?? base.permalinkURL,
            artworkURL: updated.artworkURL ?? base.artworkURL,
            calculatedArtworkURL: updated.calculatedArtworkURL ?? base.calculatedArtworkURL,
            description: updated.description ?? base.description,
            isAlbum: updated.isAlbum ?? base.isAlbum,
            trackCount: trackIDs.count,
            duration: updated.duration ?? base.duration,
            likesCount: updated.likesCount ?? base.likesCount,
            genre: updated.genre ?? base.genre,
            sharing: updated.sharing ?? base.sharing,
            user: updated.user ?? base.user,
            tracks: tracks
        )
        edited[id] = merged
        replaceOwned(merged)
        trackRevisions[id, default: 0] += 1
    }

    private func replaceOwned(_ playlist: SCPlaylist) {
        if let index = owned.firstIndex(where: { $0.id == playlist.id }) {
            owned[index] = playlist
        }
    }
}
