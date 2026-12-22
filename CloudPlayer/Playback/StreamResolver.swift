import Foundation
import OSLog

enum StreamResolverError: LocalizedError, Equatable {
    case noPlayableTranscoding
    case trackBlocked
    case invalidStreamURL

    var errorDescription: String? {
        switch self {
        case .noPlayableTranscoding:
            "No AVPlayer-compatible audio stream found for this track."
        case .trackBlocked:
            "This track is not available for streaming in your region."
        case .invalidStreamURL:
            "SoundCloud returned an invalid stream URL."
        }
    }
}

/// Resolves SoundCloud transcoding endpoints into playable CDN URLs (preferring native HLS MP3/AAC
/// over Opus since macOS `AVPlayer` natively hardware-decodes MP3 & AAC HLS).
actor StreamResolver {
    private struct CacheEntry {
        let url: URL
        let expiresAt: Date
    }

    private struct StreamResponse: Decodable {
        let url: URL
    }

    private let api: SoundCloudAPI
    private let logger = Logger(subsystem: "local.cloudplayer", category: "StreamResolver")
    private var cache: [Int: CacheEntry] = [:]
    private var inFlight: [Int: Task<URL, Error>] = [:]
    private let cacheTTL: TimeInterval

    init(api: SoundCloudAPI, cacheTTL: TimeInterval = 240) {
        self.api = api
        self.cacheTTL = cacheTTL
    }

    /// Picks the best AVPlayer-compatible transcoding:
    /// 1. Full HLS MP3 / AAC
    /// 2. Full Progressive MP3
    /// 3. Preview/Snipped HLS MP3 / AAC
    /// 4. Preview/Snipped Progressive MP3
    static func selectBestTranscoding(from transcodings: [SCTranscoding]) -> SCTranscoding? {
        let compatible = transcodings.filter { isAVPlayerCompatible($0.format.mimeType) }
        guard !compatible.isEmpty else { return nil }

        let full = compatible.filter { $0.snipped != true }
        let candidates = full.isEmpty ? compatible : full

        if let hlsAAC = candidates.first(where: {
            $0.format.protocolType == "hls" && $0.format.mimeType.lowercased().contains("mp4a")
        }) {
            return hlsAAC
        }
        if let hlsMP3 = candidates.first(where: {
            $0.format.protocolType == "hls" && $0.format.mimeType.lowercased().contains("mpeg")
        }) {
            return hlsMP3
        }
        if let progressiveMP3 = candidates.first(where: {
            $0.format.protocolType == "progressive" && $0.format.mimeType.lowercased().contains("mpeg")
        }) {
            return progressiveMP3
        }
        return candidates.first
    }

    static func isAVPlayerCompatible(_ mimeType: String) -> Bool {
        let lower = mimeType.lowercased()
        if lower.contains("ogg") || lower.contains("opus") { return false }
        return lower.contains("mpeg") || lower.contains("mp4") || lower.contains("aac")
    }

    /// Returns true when an error likely indicates an expired `track_authorization` token
    /// or stale transcoding URL that can be recovered by refreshing track metadata.
    static func isLikelyExpiredLinkError(_ error: Error) -> Bool {
        if case let SoundCloudAPIError.httpStatus(code, _) = error {
            return code == 401 || code == 403 || code == 404 || code == 410
        }
        if case StreamResolverError.noPlayableTranscoding = error {
            return true
        }
        return false
    }

    /// Extracts an embedded expiration timestamp from a signed CDN URL (e.g. `Expires` or `exp`).
    static func urlExpiryDate(for url: URL) -> Date? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return nil
        }
        for item in items {
            let name = item.name.lowercased()
            if name == "expires" || name == "exp",
               let raw = item.value,
               let timestamp = TimeInterval(raw),
               timestamp > 0 {
                return Date(timeIntervalSince1970: timestamp)
            }
        }
        return nil
    }

    /// Returns true if a remote URL's embedded expiration timestamp (if any) has passed or is
    /// within `leeway` seconds of expiring. Local file URLs never expire.
    static func isURLExpired(_ url: URL, now: Date = Date(), leeway: TimeInterval = 30) -> Bool {
        guard !url.isFileURL, let expiry = urlExpiryDate(for: url) else {
            return false
        }
        return now.addingTimeInterval(leeway) >= expiry
    }

    func resolveStreamURL(
        for track: SCTrack,
        forceRefresh: Bool = false,
        priority: SoundCloudAPI.RequestPriority = .high
    ) async throws -> URL {
        if track.isBlocked {
            throw StreamResolverError.trackBlocked
        }

        if !forceRefresh,
           let cached = cache[track.id],
           cached.expiresAt > Date(),
           !Self.isURLExpired(cached.url) {
            return cached.url
        }

        if !forceRefresh, let existingTask = inFlight[track.id] {
            return try await existingTask.value
        }

        let task = Task<URL, Error>(priority: priority == .high ? .userInitiated : .utility) {
            let transcodings = track.media?.transcodings ?? []
            guard let chosen = Self.selectBestTranscoding(from: transcodings) else {
                throw StreamResolverError.noPlayableTranscoding
            }

            var query: [URLQueryItem] = []
            if let auth = track.trackAuthorization, !auth.isEmpty {
                query.append(URLQueryItem(name: "track_authorization", value: auth))
            }

            let data = try await api.sendData(path: chosen.url.absoluteString, query: query, priority: priority)
            let decoded = try JSONDecoder().decode(StreamResponse.self, from: data)
            logger.debug("Resolved \(chosen.format.protocolType, privacy: .public) (\(chosen.format.mimeType, privacy: .public)) for track \(track.id)")
            return decoded.url
        }

        inFlight[track.id] = task
        defer { inFlight[track.id] = nil }

        let resolved = try await task.value
        cache[track.id] = CacheEntry(url: resolved, expiresAt: Date().addingTimeInterval(cacheTTL))
        return resolved
    }

    func preResolve(track: SCTrack) {
        Task(priority: .utility) {
            _ = try? await resolveStreamURL(for: track, priority: .normal)
        }
    }

    func invalidate(trackID: Int) {
        cache[trackID] = nil
    }
}
