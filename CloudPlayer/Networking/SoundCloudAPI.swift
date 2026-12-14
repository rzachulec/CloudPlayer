import Foundation
import os
import OSLog

enum SoundCloudAPIError: LocalizedError, Equatable {
    case unauthenticated
    case clientIDDiscoveryFailed
    case invalidURL
    case invalidResponse
    case httpStatus(Int, String?)
    case decodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .unauthenticated:
            "Your SoundCloud session expired. Please sign in again."
        case .clientIDDiscoveryFailed:
            "Could not discover a SoundCloud client_id."
        case .invalidURL:
            "Invalid SoundCloud API URL."
        case .invalidResponse:
            "Unexpected response from SoundCloud."
        case .httpStatus(let code, let snippet):
            if let snippet, !snippet.isEmpty {
                "SoundCloud API error \(code): \(snippet)"
            } else {
                "SoundCloud API error \(code)."
            }
        case .decodingFailed(let message):
            "Failed to decode SoundCloud response: \(message)"
        }
    }
}

/// Pure-Swift SoundCloud `api-v2` HTTP client. Zero WebKit dependency.
actor SoundCloudAPI {
    static let baseURL = URL(string: "https://api-v2.soundcloud.com")!
    static let webOrigin = URL(string: "https://soundcloud.com")!
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    enum RequestPriority: Sendable {
        /// Interactive audio stream resolution and urgent metadata needed to start playback.
        case high
        /// User-initiated screen loads, searches, and mutations.
        case normal
        /// Background prefetches, play-history pings, and startup library syncs.
        case low

        var urlSessionPriority: Float {
            switch self {
            case .high: URLSessionTask.highPriority
            case .normal: URLSessionTask.defaultPriority
            case .low: URLSessionTask.lowPriority
            }
        }
    }

    private let session: URLSession
    private let audioSession: URLSession
    private let logger = Logger(subsystem: "local.cloudplayer", category: "SoundCloudAPI")
    static let tokenURL = URL(string: "https://secure.soundcloud.com/oauth/token")!

    private var oauthToken: String?
    private var refreshToken: String?
    private var tokenClientID: String?
    private var tokenExpiry: Date?
    private var clientID: String?
    private var onClientIDUpdated: (@Sendable (String) -> Void)?
    private var onTokensRefreshed: (@Sendable (String, String?) -> Void)?
    private var onSessionRejected: (@Sendable () -> Void)?
    private var refreshTask: Task<String, Error>?

    init(
        session: URLSession? = nil,
        onClientIDUpdated: (@Sendable (String) -> Void)? = nil
    ) {
        if let session {
            self.session = session
            self.audioSession = session
        } else {
            self.session = SoundCloudAPI.makeDefaultSession()
            self.audioSession = SoundCloudAPI.makeAudioSession()
        }
        self.onClientIDUpdated = onClientIDUpdated
    }

    static func makeDefaultSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 4
        config.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept-Language": "en-US,en;q=0.9",
        ]
        return URLSession(configuration: config)
    }

    /// Dedicated session for audio stream resolution so playback never queues behind
    /// bulk metadata, comments, or library pagination on slow connections.
    static func makeAudioSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.networkServiceType = .avStreaming
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 2
        config.httpAdditionalHeaders = [
            "User-Agent": userAgent,
            "Accept-Language": "en-US,en;q=0.9",
        ]
        return URLSession(configuration: config)
    }

    func configure(session scSession: SoundCloudSession?) {
        self.oauthToken = scSession?.oauthToken
        self.refreshToken = scSession?.refreshToken
        self.tokenClientID = scSession?.tokenClientID
        self.tokenExpiry = scSession?.accessTokenExpiry
        if scSession == nil { refreshTask?.cancel(); refreshTask = nil }
        if let cid = scSession?.clientID, !cid.isEmpty {
            self.clientID = cid
        } else if scSession == nil {
            self.clientID = nil
        }
    }

    func setOnClientIDUpdated(_ handler: (@Sendable (String) -> Void)?) {
        self.onClientIDUpdated = handler
    }

    func currentClientID() -> String? {
        clientID
    }

    /// Called with (accessToken, rotatedRefreshToken) after every successful refresh so it can be persisted.
    func setOnTokensRefreshed(_ handler: (@Sendable (String, String?) -> Void)?) {
        self.onTokensRefreshed = handler
    }

    /// Called when SoundCloud rejects the session and a token refresh could not rescue it.
    func setOnSessionRejected(_ handler: (@Sendable () -> Void)?) {
        self.onSessionRejected = handler
    }

    func accessTokenExpiry() -> Date? {
        tokenExpiry
    }

    // MARK: - Token Refresh

    private struct TokenResponse: Decodable {
        let accessToken: String
        let refreshToken: String?
        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
        }
    }

    /// Exchanges the stored refresh token for a new access token. Concurrent callers share one
    /// in-flight request, which matters because SoundCloud may rotate the refresh token per use.
    /// Throws `.unauthenticated` when the refresh token itself is rejected (or missing).
    @discardableResult
    func refreshAccessToken() async throws -> String {
        if let inFlight = refreshTask {
            return try await inFlight.value
        }
        guard let rt = refreshToken, !rt.isEmpty else {
            throw SoundCloudAPIError.unauthenticated
        }
        guard let cid = tokenClientID ?? clientID, !cid.isEmpty else {
            throw SoundCloudAPIError.unauthenticated
        }
        let task = Task { try await performRefresh(refreshToken: rt, clientID: cid) }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func performRefresh(refreshToken rt: String, clientID cid: String) async throws -> String {
        var req = URLRequest(url: Self.tokenURL)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("https://soundcloud.com", forHTTPHeaderField: "Origin")
        req.setValue("https://soundcloud.com/", forHTTPHeaderField: "Referer")
        req.httpBody = Self.formEncode([
            ("grant_type", "refresh_token"),
            ("client_id", cid),
            ("refresh_token", rt),
        ])

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw SoundCloudAPIError.invalidResponse }
        guard (200...299).contains(http.statusCode) else {
            logger.warning("Token refresh failed with HTTP \(http.statusCode)")
            // 400 invalid_grant / 401 invalid_client: the refresh token is dead; user must sign in again.
            if http.statusCode == 400 || http.statusCode == 401 {
                throw SoundCloudAPIError.unauthenticated
            }
            throw SoundCloudAPIError.httpStatus(http.statusCode, String(data: data.prefix(200), encoding: .utf8))
        }
        let decoded: TokenResponse
        do {
            decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        } catch {
            throw SoundCloudAPIError.decodingFailed(error.localizedDescription)
        }
        // Ignore the result if we were signed out (or re-signed-in) while the request was in flight.
        guard refreshToken == rt else { throw CancellationError() }

        oauthToken = decoded.accessToken
        if let rotated = decoded.refreshToken, !rotated.isEmpty {
            refreshToken = rotated
        }
        let probe = SoundCloudSession(oauthToken: decoded.accessToken)
        tokenExpiry = probe.accessTokenExpiry
        if let newCID = probe.tokenClientID { tokenClientID = newCID }
        logger.info("Refreshed SoundCloud access token (expires \(self.tokenExpiry?.description ?? "unknown", privacy: .public))")
        onTokensRefreshed?(decoded.accessToken, decoded.refreshToken)
        return decoded.accessToken
    }

    /// Proactively refreshes when the access token is expired or about to expire. Network failures are
    /// swallowed (the request proceeds with the old token and the 401 path decides).
    private func tokenForRequest() async throws -> String {
        guard let token = oauthToken, !token.isEmpty else { throw SoundCloudAPIError.unauthenticated }
        guard let expiry = tokenExpiry, expiry.timeIntervalSinceNow < 120,
              let rt = refreshToken, !rt.isEmpty else {
            return token
        }
        do {
            return try await refreshAccessToken()
        } catch SoundCloudAPIError.unauthenticated where expiry.timeIntervalSinceNow <= 0 {
            onSessionRejected?()
            throw SoundCloudAPIError.unauthenticated
        } catch {
            return oauthToken ?? token
        }
    }

    private static func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    // MARK: - Endpoints

    func fetchCurrentUser() async throws -> SCUser {
        try await get(path: "/me")
    }

    func fetchTrackLikes(userID: Int, limit: Int = 50, nextHref: String? = nil) async throws -> SCCollectionPage<SCLikeItem> {
        if let nextHref, !nextHref.isEmpty {
            return try await get(path: nextHref)
        }
        return try await get(
            path: "/users/\(userID)/track_likes",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    /// IDs of every track the signed-in user likes, newest like first, from
    /// `/me/track_likes/ids`: 200 per page (whatever the limit) at ~2 KB a page, against ~650 KB
    /// for a page of full liked tracks. Bounded by `maxPages`.
    func fetchTrackLikeIDs(maxPages: Int = 100) async throws -> [Int] {
        var ids: [Int] = []
        var seen = Set<Int>()
        var page: SCCollectionPage<Int> = try await get(
            path: "/me/track_likes/ids",
            query: [URLQueryItem(name: "limit", value: "200"), URLQueryItem(name: "linked_partitioning", value: "1")],
            priority: .low
        )
        for pageIndex in 1...maxPages {
            ids.append(contentsOf: page.collection.filter { seen.insert($0).inserted })
            guard pageIndex < maxPages, let next = page.nextHref, !next.isEmpty else { break }
            page = try await get(path: next, priority: .low)
        }
        return ids
    }

    func fetchRelatedTracks(trackID: Int, limit: Int = 15, priority: RequestPriority = .normal) async throws -> [SCTrack] {
        let page: SCCollectionPage<SCTrack> = try await get(
            path: "/tracks/\(trackID)/related",
            query: [URLQueryItem(name: "limit", value: String(limit))],
            priority: priority
        )
        return page.collection
    }

    func likeTrack(userID: Int, trackID: Int) async throws {
        _ = try await sendData(path: "/users/\(userID)/track_likes/\(trackID)", method: "PUT")
    }

    func unlikeTrack(userID: Int, trackID: Int) async throws {
        _ = try await sendData(path: "/users/\(userID)/track_likes/\(trackID)", method: "DELETE")
    }

    func fetchMixedSelections(limit: Int = 12) async throws -> [SCMixedSelection] {
        let page: SCCollectionPage<SCMixedSelection> = try await get(
            path: "/mixed-selections",
            query: [
                URLQueryItem(name: "variant_ids", value: ""),
                URLQueryItem(name: "limit", value: String(limit)),
            ]
        )
        return page.collection
    }

    func fetchPlayHistory(limit: Int = 50, nextHref: String? = nil) async throws -> SCCollectionPage<SCHistoryItem> {
        if let nextHref, !nextHref.isEmpty {
            return try await get(path: nextHref)
        }
        return try await get(
            path: "/me/play-history/tracks",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    /// Reports a played track to SoundCloud so `/me/play-history/tracks` stays in sync across devices.
    func recordPlayHistory(trackID: Int) async throws {
        let payload = try JSONSerialization.data(withJSONObject: ["track_urn": "soundcloud:tracks:\(trackID)"])
        _ = try await sendData(path: "/me/play-history", method: "POST", body: payload, priority: .low)
    }

    func fetchPlaylist(id: Int) async throws -> SCPlaylist {
        try await get(path: "/playlists/\(id)")
    }

    // MARK: - Playlist / Album / Station Likes

    /// Likes (saves to library) a playlist or album by numeric ID, or a station by its URN.
    func setPlaylistLiked(_ liked: Bool, userID: Int, playlist: SCPlaylist) async throws {
        let path: String
        if let id = playlist.id {
            path = "/users/\(userID)/playlist_likes/\(id)"
        } else if let urn = playlist.urn {
            path = "/users/\(userID)/system_playlist_likes/\(urn)"
        } else {
            throw SoundCloudAPIError.invalidURL
        }
        _ = try await sendData(path: path, method: liked ? "PUT" : "DELETE")
    }

    /// `stableID`s of every playlist, album and station the user has liked, from `/me/library/all`.
    func fetchLikedCollectionIDs(maxPages: Int = 10) async throws -> Set<String> {
        var ids = Set<String>()
        var next: String?
        for page in 0..<maxPages {
            let result = try await fetchLibraryCollections(limit: 200, nextHref: page == 0 ? nil : next, priority: .low)
            for item in result.collection where (item.type ?? "").contains("like") {
                if let pl = item.resolvedPlaylist { ids.insert(pl.stableID) }
            }
            guard let n = result.nextHref, !n.isEmpty else { break }
            next = n
        }
        return ids
    }

    // MARK: - Playlist Editing

    /// Creates a playlist owned by the signed-in user. `sharing` is "public" or "private".
    func createPlaylist(title: String, description: String? = nil, sharing: String, trackIDs: [Int]) async throws -> SCPlaylist {
        var fields: [String: Any] = ["title": title, "sharing": sharing, "tracks": trackIDs]
        if let description, !description.isEmpty { fields["description"] = description }
        return try await sendPlaylist(path: "/playlists", method: "POST", fields: fields)
    }

    /// Updates a playlist the user owns. Only non-nil fields are sent. `trackIDs` replaces the
    /// whole tracklist, so callers must pass the full, current list (see `PlaylistStore`).
    func updatePlaylist(
        id: Int,
        title: String? = nil,
        description: String? = nil,
        sharing: String? = nil,
        trackIDs: [Int]? = nil
    ) async throws -> SCPlaylist {
        var fields: [String: Any] = [:]
        if let title { fields["title"] = title }
        if let description { fields["description"] = description }
        if let sharing { fields["sharing"] = sharing }
        if let trackIDs { fields["tracks"] = trackIDs }
        return try await sendPlaylist(path: "/playlists/\(id)", method: "PUT", fields: fields)
    }

    func deletePlaylist(id: Int) async throws {
        _ = try await sendData(path: "/playlists/\(id)", method: "DELETE")
    }

    private func sendPlaylist(path: String, method: String, fields: [String: Any]) async throws -> SCPlaylist {
        let body = try JSONSerialization.data(withJSONObject: ["playlist": fields])
        let data = try await sendData(path: path, method: method, body: body)
        do {
            return try JSONDecoder().decode(SCPlaylist.self, from: data)
        } catch {
            throw SoundCloudAPIError.decodingFailed(error.localizedDescription)
        }
    }

    /// Every playlist (not album) the user created, following pagination.
    func fetchAllOwnPlaylists(userID: Int, maxPages: Int = 10) async throws -> [SCPlaylist] {
        var all: [SCPlaylist] = []
        var next: String?
        for page in 0..<maxPages {
            let result: SCCollectionPage<SCPlaylist> = if page == 0 {
                try await get(
                    path: "/users/\(userID)/playlists_without_albums",
                    query: [
                        URLQueryItem(name: "limit", value: "200"),
                        URLQueryItem(name: "linked_partitioning", value: "1"),
                    ],
                    priority: .low
                )
            } else {
                try await get(path: next ?? "", priority: .low)
            }
            all.append(contentsOf: result.collection)
            guard let n = result.nextHref, !n.isEmpty else { break }
            next = n
        }
        return all
    }

    func fetchTracks(ids: [Int], priority: RequestPriority = .normal) async throws -> [SCTrack] {
        guard !ids.isEmpty else { return [] }
        var all: [SCTrack] = []
        var offset = 0
        while offset < ids.count {
            let chunk = Array(ids[offset..<min(offset + 50, ids.count)])
            let joined = chunk.map(String.init).joined(separator: ",")
            let batch: [SCTrack] = try await get(
                path: "/tracks",
                query: [URLQueryItem(name: "ids", value: joined)],
                priority: priority
            )
            all.append(contentsOf: batch)
            offset += 50
        }
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    /// Resolves all tracks for a playlist/album/system-playlist (hydrating any ID-only stubs).
    func resolveTracks(for playlist: SCPlaylist) async throws -> [SCTrack] {
        let source: SCPlaylist
        if (playlist.tracks ?? []).isEmpty, let id = playlist.id {
            source = try await fetchPlaylist(id: id)
        } else {
            source = playlist
        }
        guard let entries = source.tracks, !entries.isEmpty else { return [] }
        let missing = source.missingTrackIDs
        let hydratedByID: [Int: SCTrack]
        if !missing.isEmpty {
            let fetched = try await fetchTracks(ids: missing)
            hydratedByID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
        } else {
            hydratedByID = [:]
        }
        return entries.compactMap { $0.fullTrack ?? hydratedByID[$0.id] }
    }

    // MARK: - Search & Library Endpoints

    func searchTracks(
        query: String,
        genreOrTag: String? = nil,
        createdAt: String? = nil,
        duration: String? = nil,
        license: String? = nil,
        limit: Int = 30,
        nextHref: String? = nil
    ) async throws -> SCSearchTrackPage {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "linked_partitioning", value: "1"),
            URLQueryItem(name: "facet", value: "genre"),
        ]
        if let genreOrTag, !genreOrTag.isEmpty {
            items.append(URLQueryItem(name: "filter.genre_or_tag", value: genreOrTag))
        }
        if let createdAt, !createdAt.isEmpty {
            items.append(URLQueryItem(name: "filter.created_at", value: createdAt))
        }
        if let duration, !duration.isEmpty {
            items.append(URLQueryItem(name: "filter.duration", value: duration))
        }
        if let license, !license.isEmpty {
            items.append(URLQueryItem(name: "filter.license", value: license))
        }
        return try await get(path: "/search/tracks", query: items)
    }

    func fetchUserOwnPlaylists(userID: Int, limit: Int = 50) async throws -> [SCPlaylist] {
        let page: SCCollectionPage<SCPlaylist> = try await get(
            path: "/users/\(userID)/playlists_without_albums",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
        return page.collection
    }

    func searchPlaylists(query: String, limit: Int = 30, nextHref: String? = nil) async throws -> SCCollectionPage<SCPlaylist> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        return try await get(
            path: "/search/playlists_without_albums",
            query: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    func searchAlbums(query: String, limit: Int = 30, nextHref: String? = nil) async throws -> SCCollectionPage<SCPlaylist> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        return try await get(
            path: "/search/albums",
            query: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    func searchUsers(query: String, limit: Int = 30, nextHref: String? = nil) async throws -> SCCollectionPage<SCUser> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        return try await get(
            path: "/search/users",
            query: [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    func fetchLibraryCollections(limit: Int = 50, nextHref: String? = nil, priority: RequestPriority = .normal) async throws -> SCCollectionPage<SCLibraryItem> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref, priority: priority) }
        return try await get(
            path: "/me/library/all",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ],
            priority: priority
        )
    }

    func fetchUserFollowings(userID: Int, limit: Int = 50, nextHref: String? = nil, priority: RequestPriority = .normal) async throws -> SCCollectionPage<SCUser> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref, priority: priority) }
        return try await get(
            path: "/users/\(userID)/followings",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ],
            priority: priority
        )
    }

    func fetchUserFollowers(userID: Int, limit: Int = 50, nextHref: String? = nil) async throws -> SCCollectionPage<SCUser> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        return try await get(
            path: "/users/\(userID)/followers",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    func fetchUserReposts(userID: Int, limit: Int = 30, nextHref: String? = nil) async throws -> SCCollectionPage<SCRepostItem> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        return try await get(
            path: "/stream/users/\(userID)/reposts",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    // MARK: - Track Detail & Profile Endpoints

    func fetchTrackComments(trackID: Int, limit: Int = 40, nextHref: String? = nil, priority: RequestPriority = .normal) async throws -> SCCollectionPage<SCComment> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref, priority: priority) }
        return try await get(
            path: "/tracks/\(trackID)/comments",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "threaded", value: "0"),
                URLQueryItem(name: "filter_replies", value: "0"),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ],
            priority: priority
        )
    }

    func fetchUser(id: Int) async throws -> SCUser {
        try await get(path: "/users/\(id)")
    }

    func fetchUserTopTracks(userID: Int, limit: Int = 30) async throws -> [SCTrack] {
        let page: SCCollectionPage<SCTrack> = try await get(
            path: "/users/\(userID)/toptracks",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
        return page.collection
    }

    func fetchUserTracks(userID: Int, limit: Int = 40, nextHref: String? = nil) async throws -> SCCollectionPage<SCTrack> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        return try await get(
            path: "/users/\(userID)/tracks",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    func fetchUserAlbums(userID: Int, limit: Int = 40, nextHref: String? = nil) async throws -> SCCollectionPage<SCPlaylist> {
        if let nextHref, !nextHref.isEmpty { return try await get(path: nextHref) }
        return try await get(
            path: "/users/\(userID)/albums",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "linked_partitioning", value: "1"),
            ]
        )
    }

    /// api-v2 (what soundcloud.com uses) follows with POST; PUT is the old v1 API's verb and is
    /// rejected here. Fall back to PUT only if POST itself isn't accepted for this route.
    func followUser(userID: Int) async throws {
        do {
            _ = try await sendData(path: "/me/followings/\(userID)", method: "POST")
        } catch SoundCloudAPIError.httpStatus(let code, _) where code == 404 || code == 405 {
            _ = try await sendData(path: "/me/followings/\(userID)", method: "PUT")
        }
    }

    /// IDs of everyone `userID` follows, paging through `/followings` (bounded by `maxPages`).
    func fetchAllFollowingIDs(userID: Int, pageSize: Int = 200, maxPages: Int = 50) async throws -> [Int] {
        var ids: [Int] = []
        var next: String?
        for page in 0..<maxPages {
            let result = try await fetchUserFollowings(userID: userID, limit: pageSize, nextHref: page == 0 ? nil : next, priority: .low)
            ids.append(contentsOf: result.collection.map(\.id))
            guard let n = result.nextHref, !n.isEmpty else { break }
            next = n
        }
        return ids
    }

    /// Current access token (refreshed if it's about to expire), for seeding `FollowWebBridge`'s webview.
    func accessTokenForWebSession() async throws -> String {
        try await tokenForRequest()
    }

    func unfollowUser(userID: Int) async throws {
        _ = try await sendData(path: "/me/followings/\(userID)", method: "DELETE")
    }

    /// Fetches all of the user's saved/liked stations (`system-playlist-like`) by paginating `/me/library/all`.
    func fetchSavedStations(maxPages: Int = 12) async throws -> [SCPlaylist] {
        var stations: [SCPlaylist] = []
        var seen = Set<String>()
        var nextHref: String? = nil

        for pageIndex in 0..<maxPages {
            let page = try await fetchLibraryCollections(limit: 50, nextHref: pageIndex == 0 ? nil : nextHref)
            for item in page.collection where (item.type ?? "").contains("system-playlist") {
                if let pl = item.resolvedPlaylist, seen.insert(pl.stableID).inserted {
                    stations.append(pl)
                }
            }
            guard let next = page.nextHref, !next.isEmpty else { break }
            nextHref = next
        }
        return stations
    }

    // MARK: - Core Request Pipeline

    func get<T: Decodable>(
        path: String,
        query: [URLQueryItem] = [],
        priority: RequestPriority = .normal
    ) async throws -> T {
        let data = try await sendData(
            path: path,
            query: query,
            method: "GET",
            body: nil,
            allowClientIDRefresh: true,
            priority: priority
        )
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            logger.error("Decode failed for \(path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            throw SoundCloudAPIError.decodingFailed(error.localizedDescription)
        }
    }

    func sendData(
        path: String,
        query: [URLQueryItem] = [],
        method: String = "GET",
        body: Data? = nil,
        allowClientIDRefresh: Bool = true,
        allowTokenRefresh: Bool = true,
        priority: RequestPriority = .normal
    ) async throws -> Data {
        let token = try await tokenForRequest()

        let cid: String
        if let existing = clientID, !existing.isEmpty {
            cid = existing
        } else {
            cid = try await discoverClientID()
        }

        let request = try buildRequest(path: path, query: query, method: method, body: body, token: token, clientID: cid, priority: priority)
        let (data, response) = try await performRequest(request, priority: priority)
        guard let http = response as? HTTPURLResponse else {
            throw SoundCloudAPIError.invalidResponse
        }

        if (200...299).contains(http.statusCode) {
            return data
        }

        // Expired/revoked access token: refresh it once and retry (most common cause of a 401).
        if http.statusCode == 401, allowTokenRefresh, let rt = refreshToken, !rt.isEmpty {
            logger.notice("HTTP 401 on \(path, privacy: .public) — attempting token refresh")
            do {
                try await refreshAccessToken()
                return try await sendData(
                    path: path,
                    query: query,
                    method: method,
                    body: body,
                    allowClientIDRefresh: allowClientIDRefresh,
                    allowTokenRefresh: false,
                    priority: priority
                )
            } catch SoundCloudAPIError.unauthenticated {
                // Refresh token rejected, or the fresh token was still refused: fall through to client_id check.
            } catch let err as SoundCloudAPIError {
                throw err
            } catch {
                // Network failure during refresh: fall through so we don't sign the user out spuriously.
            }
        }

        // If client_id rotated, refresh it once from soundcloud.com JS bundles and retry.
        if (http.statusCode == 401 || http.statusCode == 403), allowClientIDRefresh {
            logger.notice("HTTP \(http.statusCode) on \(path, privacy: .public) — attempting client_id refresh")
            if let refreshed = try? await discoverClientID(), refreshed != cid {
                return try await sendData(
                    path: path,
                    query: query,
                    method: method,
                    body: body,
                    allowClientIDRefresh: false,
                    allowTokenRefresh: false,
                    priority: priority
                )
            }
            if http.statusCode == 401 {
                onSessionRejected?()
                throw SoundCloudAPIError.unauthenticated
            }
        }

        let snippet = String(data: data.prefix(200), encoding: .utf8)
        throw SoundCloudAPIError.httpStatus(http.statusCode, snippet)
    }

    private func performRequest(_ request: URLRequest, priority: RequestPriority) async throws -> (Data, URLResponse) {
        let targetSession = priority == .high ? audioSession : session
        let taskPriority = priority.urlSessionPriority
        let state = OSAllocatedUnfairLock<(task: URLSessionDataTask?, cancelled: Bool)>(initialState: (nil, false))

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let dataTask = targetSession.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: SoundCloudAPIError.invalidResponse)
                    }
                }
                dataTask.priority = taskPriority

                let alreadyCancelled: Bool = state.withLock { s in
                    if s.cancelled { return true }
                    s.task = dataTask
                    return false
                }
                if alreadyCancelled {
                    dataTask.cancel()
                } else {
                    dataTask.resume()
                }
            }
        } onCancel: {
            let toCancel: URLSessionDataTask? = state.withLock { s in
                s.cancelled = true
                return s.task
            }
            toCancel?.cancel()
        }
    }

    private func buildRequest(
        path: String,
        query: [URLQueryItem],
        method: String,
        body: Data?,
        token: String,
        clientID: String,
        priority: RequestPriority = .normal
    ) throws -> URLRequest {
        let url: URL
        if path.hasPrefix("http://") || path.hasPrefix("https://") {
            guard var comps = URLComponents(string: path) else { throw SoundCloudAPIError.invalidURL }
            var items = comps.queryItems ?? []
            if !items.contains(where: { $0.name == "client_id" }) {
                items.append(URLQueryItem(name: "client_id", value: clientID))
            }
            items.append(contentsOf: query)
            comps.queryItems = items
            guard let built = comps.url else { throw SoundCloudAPIError.invalidURL }
            url = built
        } else {
            let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
            guard var comps = URLComponents(url: Self.baseURL, resolvingAgainstBaseURL: false) else {
                throw SoundCloudAPIError.invalidURL
            }
            comps.path = normalizedPath
            var items = query
            items.append(URLQueryItem(name: "client_id", value: clientID))
            items.append(URLQueryItem(name: "app_locale", value: "en"))
            comps.queryItems = items
            guard let built = comps.url else { throw SoundCloudAPIError.invalidURL }
            url = built
        }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = body
        switch priority {
        case .high:
            req.networkServiceType = .avStreaming
        case .normal:
            req.networkServiceType = .responsiveData
        case .low:
            req.networkServiceType = .background
        }
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json, text/javascript, */*; q=0.01", forHTTPHeaderField: "Accept")
        req.setValue("https://soundcloud.com", forHTTPHeaderField: "Origin")
        req.setValue("https://soundcloud.com/", forHTTPHeaderField: "Referer")
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    // MARK: - Self-Healing client_id Discovery

    /// Scrapes SoundCloud's public web bundles for the active `client_id` without WebKit.
    func discoverClientID() async throws -> String {
        let (htmlData, htmlResp) = try await session.data(from: Self.webOrigin)
        guard let http = htmlResp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let html = String(data: htmlData, encoding: .utf8) else {
            throw SoundCloudAPIError.clientIDDiscoveryFailed
        }

        let scriptURLs = Self.extractAssetScriptURLs(from: html)
        // App bundles containing client_id are typically at the end of the script list.
        for scriptURL in scriptURLs.reversed() {
            guard let (jsData, jsResp) = try? await session.data(from: scriptURL),
                  let jsHTTP = jsResp as? HTTPURLResponse, (200...299).contains(jsHTTP.statusCode),
                  let js = String(data: jsData, encoding: .utf8) else {
                continue
            }
            if let found = Self.extractClientID(fromJS: js) {
                self.clientID = found
                self.onClientIDUpdated?(found)
                logger.info("Discovered SoundCloud client_id (\(found.prefix(6), privacy: .public)…)")
                return found
            }
        }
        throw SoundCloudAPIError.clientIDDiscoveryFailed
    }

    nonisolated static func extractAssetScriptURLs(from html: String) -> [URL] {
        let pattern = #"https://a-v2\.sndcdn\.com/assets/[A-Za-z0-9._-]+\.js"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        var seen = Set<String>()
        var urls: [URL] = []
        for match in regex.matches(in: html, range: range) {
            guard let r = Range(match.range, in: html) else { continue }
            let s = String(html[r])
            if seen.insert(s).inserted, let url = URL(string: s) {
                urls.append(url)
            }
        }
        return urls
    }

    nonisolated static func extractClientID(fromJS js: String) -> String? {
        let patterns = [
            #"client_id\s*:\s*["']([A-Za-z0-9]{20,40})["']"#,
            #"client_id=([A-Za-z0-9]{20,40})"#,
        ]
        let range = NSRange(js.startIndex..<js.endIndex, in: js)
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: js, range: range),
                  match.numberOfRanges > 1,
                  let r = Range(match.range(at: 1), in: js) else {
                continue
            }
            return String(js[r])
        }
        return nil
    }
}
