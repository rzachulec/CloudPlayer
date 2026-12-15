import Foundation
import Observation
import OSLog

/// Holds optimistic local library state (liked tracks, followed users) so UI toggles
/// respond in 0ms across every screen and roll back cleanly only if the API call fails.
@MainActor
@Observable
final class LibraryStore {
    private(set) var likedTrackIDs: Set<Int> = []
    /// Every liked track's ID, newest like first (see `refreshLikedTrackOrder`), for playing or
    /// shuffling all of Likes without loading every track. Empty until loaded.
    private(set) var likedTrackOrder: [Int] = []
    private(set) var followedUserIDs: Set<Int> = []
    /// Tracks unliked / users unfollowed during this session. Library lists hide these right away
    /// instead of waiting for SoundCloud (and the cached copy) to catch up.
    private(set) var unlikedTrackIDs: Set<Int> = []
    private(set) var unfollowedUserIDs: Set<Int> = []
    /// Liked playlists / albums / stations, by `SCPlaylist.stableID`.
    private(set) var likedCollectionIDs: Set<String> = []
    /// Unliked this session: library lists hide these right away.
    private(set) var unlikedCollectionIDs: Set<String> = []
    private let api: SoundCloudAPI
    /// Called with a user-facing message when an optimistic toggle had to be rolled back.
    var onMutationFailed: ((String) -> Void)?
    private let logger = Logger(subsystem: "local.cloudplayer", category: "LibraryStore")

    init(api: SoundCloudAPI) {
        self.api = api
    }

    func isLiked(_ trackID: Int) -> Bool {
        likedTrackIDs.contains(trackID)
    }

    func isFollowing(_ userID: Int) -> Bool {
        followedUserIDs.contains(userID)
    }

    func isLiked(_ playlist: SCPlaylist) -> Bool {
        likedCollectionIDs.contains(playlist.stableID)
    }

    func registerLikedCollectionIDs(_ ids: Set<String>) {
        likedCollectionIDs.formUnion(ids.subtracting(unlikedCollectionIDs))
    }

    /// Optimistic like / unlike of a playlist, album or station; rolls back if SoundCloud refuses.
    func toggleLike(playlist: SCPlaylist, userID: Int?) {
        guard let userID else { return }
        let key = playlist.stableID
        let wasLiked = likedCollectionIDs.contains(key)
        setCollectionLiked(key, !wasLiked)

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.api.setPlaylistLiked(!wasLiked, userID: userID, playlist: playlist)
            } catch {
                self.logger.error("Like toggle failed for \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
                self.setCollectionLiked(key, wasLiked)
                self.onMutationFailed?(wasLiked ? "Couldn't remove the like. Try again." : "Couldn't save the like. Try again.")
            }
        }
    }

    private func setCollectionLiked(_ key: String, _ liked: Bool) {
        if liked {
            likedCollectionIDs.insert(key)
            unlikedCollectionIDs.remove(key)
        } else {
            likedCollectionIDs.remove(key)
            unlikedCollectionIDs.insert(key)
        }
    }

    /// Loads `likedTrackOrder` (a few KB, whatever the size of the library).
    func refreshLikedTrackOrder() async {
        do {
            let ids = try await api.fetchTrackLikeIDs()
            // Likes made or removed while it loaded win over what SoundCloud returned.
            likedTrackOrder = ids.filter { !unlikedTrackIDs.contains($0) }
            likedTrackIDs.formUnion(likedTrackOrder)
        } catch {
            logger.error("Loading liked track IDs failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func registerLikedTracks(_ tracks: [SCTrack]) {
        for t in tracks {
            likedTrackIDs.insert(t.id)
        }
    }

    func registerFollowedUsers(_ users: [SCUser]) {
        for u in users {
            followedUserIDs.insert(u.id)
        }
    }

    func registerFollowedUserIDs(_ ids: [Int]) {
        followedUserIDs.formUnion(ids)
    }

    func toggleLike(trackID: Int, userID: Int?) {
        guard let userID else { return }
        let wasLiked = likedTrackIDs.contains(trackID)
        setLiked(trackID, !wasLiked)

        Task { [weak self] in
            guard let self else { return }
            do {
                if wasLiked {
                    try await self.api.unlikeTrack(userID: userID, trackID: trackID)
                } else {
                    try await self.api.likeTrack(userID: userID, trackID: trackID)
                }
            } catch {
                self.logger.error("Like toggle failed for track \(trackID): \(error.localizedDescription, privacy: .public)")
                self.setLiked(trackID, wasLiked)
                self.onMutationFailed?(wasLiked ? "Couldn't remove the like. Try again." : "Couldn't save the like. Try again.")
            }
        }
    }

    /// Toggles follow state optimistically. `completion` reports the true outcome once the mutation
    /// settles (true = confirmed, false = rolled back) so the UI can toast the result, not the intent.
    /// When api-v2 last rejected a follow for lack of a web signature. Within `apiFollowRetryInterval`
    /// we go straight to `FollowWebBridge` instead of paying ~0.6 s for a 403 (plus a client_id refresh).
    private static let apiFollowRejectedKey = "cp.followBridge.apiRejectedAt"
    private static let apiFollowRetryInterval: TimeInterval = 7 * 86_400

    private static var skipAPIFollow: Bool {
        guard let at = UserDefaults.standard.object(forKey: apiFollowRejectedKey) as? Date else { return false }
        return Date().timeIntervalSince(at) < apiFollowRetryInterval
    }

    func toggleFollow(userID: Int, profileURL: URL? = nil, completion: ((Bool) -> Void)? = nil) {
        let wasFollowing = followedUserIDs.contains(userID)
        setFollowing(userID, !wasFollowing)

        Task { [weak self] in
            guard let self else { return }
            do {
#if os(macOS)
                do {
                    if Self.skipAPIFollow, profileURL != nil {
                        throw SoundCloudAPIError.httpStatus(403, "skipped: api-v2 recently rejected follows")
                    }
                    if wasFollowing {
                        try await self.api.unfollowUser(userID: userID)
                    } else {
                        try await self.api.followUser(userID: userID)
                    }
                } catch SoundCloudAPIError.httpStatus(let code, _) where profileURL != nil && code != 404 {
                    // api-v2 rejects follows that lack soundcloud.com's request signature; let their own
                    // web client make the request instead (see FollowWebBridge).
                    if !Self.skipAPIFollow {
                        self.logger.notice("API follow toggle got HTTP \(code); retrying through FollowWebBridge")
                        if code == 403 { UserDefaults.standard.set(Date(), forKey: Self.apiFollowRejectedKey) }
                    }
                    let token = try await self.api.accessTokenForWebSession()
                    try await FollowWebBridge.shared.setFollowing(
                        !wasFollowing, userID: userID, profileURL: profileURL, oauthToken: token
                    )
                }
#else
                if wasFollowing {
                    try await self.api.unfollowUser(userID: userID)
                } else {
                    try await self.api.followUser(userID: userID)
                }
#endif
                completion?(true)
            } catch {
                self.logger.error("Follow toggle failed for user \(userID): \(error.localizedDescription, privacy: .public)")
                self.setFollowing(userID, wasFollowing)
                completion?(false)
                self.onMutationFailed?(wasFollowing ? "Couldn't unfollow. Try again." : "Couldn't follow. Try again.")
            }
        }
    }

    private func setLiked(_ trackID: Int, _ liked: Bool) {
        likedTrackOrder.removeAll { $0 == trackID }
        if liked {
            likedTrackIDs.insert(trackID)
            unlikedTrackIDs.remove(trackID)
            if !likedTrackOrder.isEmpty { likedTrackOrder.insert(trackID, at: 0) }
        } else {
            likedTrackIDs.remove(trackID)
            unlikedTrackIDs.insert(trackID)
        }
    }

    private func setFollowing(_ userID: Int, _ following: Bool) {
        if following {
            followedUserIDs.insert(userID)
            unfollowedUserIDs.remove(userID)
        } else {
            followedUserIDs.remove(userID)
            unfollowedUserIDs.insert(userID)
        }
    }

    func reset() {
        likedTrackIDs.removeAll()
        followedUserIDs.removeAll()
        unlikedTrackIDs.removeAll()
        unfollowedUserIDs.removeAll()
        likedCollectionIDs.removeAll()
        unlikedCollectionIDs.removeAll()
    }
}

enum LibraryListMerge {
    /// Merges a freshly fetched first page into a longer cached list without resurrecting removed items.
    ///
    /// `fresh` is authoritative for everything up to the last cached item it still contains: cached
    /// items before that point that aren't in `fresh` were removed (unliked) and are dropped. Items past
    /// it are kept until the remaining pages load. With no further pages, `fresh` is the whole list.
    static func refreshTop<T: Identifiable>(cached: [T], fresh: [T], hasMorePages: Bool) -> [T] where T.ID: Hashable {
        guard hasMorePages else { return fresh }
        let freshIDs = Set(fresh.map(\.id))
        guard let cutoff = cached.lastIndex(where: { freshIDs.contains($0.id) }) else {
            // No overlap: the whole cached list is older than the fresh page; keep it as the tail.
            return fresh + cached.filter { !freshIDs.contains($0.id) }
        }
        return fresh + cached[(cutoff + 1)...].filter { !freshIDs.contains($0.id) }
    }
}
