import Foundation

/// Output audio format for saving/exporting tracks to disk.
enum ExportAudioFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case original
    case mp3
    case m4a

    var id: Self { self }

    var label: String {
        switch self {
        case .original: "Original (MP3 / M4A)"
        case .mp3: "MP3"
        case .m4a: "M4A (AAC)"
        }
    }

    var shortLabel: String {
        switch self {
        case .original: "Original"
        case .mp3: "MP3"
        case .m4a: "M4A"
        }
    }
}

/// Configurable disk space cap for in-app offline downloads.
enum OfflineStorageLimit: Int64, CaseIterable, Identifiable, Sendable {
    case mb500 = 500_000_000
    case gb1 = 1_000_000_000
    case gb2 = 2_000_000_000
    case gb5 = 5_000_000_000
    case gb10 = 10_000_000_000
    case gb25 = 25_000_000_000
    case unlimited = 0

    var id: Self { self }

    var label: String {
        switch self {
        case .mb500: "500 MB"
        case .gb1: "1 GB"
        case .gb2: "2 GB"
        case .gb5: "5 GB"
        case .gb10: "10 GB"
        case .gb25: "25 GB"
        case .unlimited: "Unlimited"
        }
    }

    /// Returns `nil` for `.unlimited`.
    var byteCap: Int64? {
        self == .unlimited ? nil : rawValue
    }
}

/// Configurable disk space cap specifically for auto-saved recently played tracks.
enum AutoSaveSizeCap: Int64, CaseIterable, Identifiable, Sendable {
    case mb100 = 100_000_000
    case mb250 = 250_000_000
    case mb500 = 500_000_000
    case gb1 = 1_000_000_000
    case gb2 = 2_000_000_000
    case gb5 = 5_000_000_000
    case unlimited = 0

    var id: Self { self }

    var label: String {
        switch self {
        case .mb100: "100 MB"
        case .mb250: "250 MB"
        case .mb500: "500 MB"
        case .gb1: "1 GB"
        case .gb2: "2 GB"
        case .gb5: "5 GB"
        case .unlimited: "Unlimited"
        }
    }

    var byteCap: Int64? {
        self == .unlimited ? nil : rawValue
    }
}

/// Persisted metadata for an offline-downloaded track.
struct DownloadedTrack: Codable, Identifiable, Hashable, Sendable {
    let track: SCTrack
    let fileName: String
    let fileExtension: String
    let fileSize: Int64
    let downloadedAt: Date
    var lastPlayedAt: Date?
    /// True when the user explicitly downloaded this track individually (not only via a playlist).
    var isStandalone: Bool
    /// True when this track was saved by the "auto-save recently played" feature.
    var isAutoSaved: Bool

    var id: Int { track.id }

    init(
        track: SCTrack,
        fileName: String,
        fileExtension: String,
        fileSize: Int64,
        downloadedAt: Date,
        lastPlayedAt: Date? = nil,
        isStandalone: Bool,
        isAutoSaved: Bool = false
    ) {
        self.track = track
        self.fileName = fileName
        self.fileExtension = fileExtension
        self.fileSize = fileSize
        self.downloadedAt = downloadedAt
        self.lastPlayedAt = lastPlayedAt
        self.isStandalone = isStandalone
        self.isAutoSaved = isAutoSaved
    }

    enum CodingKeys: String, CodingKey {
        case track, fileName, fileExtension, fileSize, downloadedAt, lastPlayedAt, isStandalone, isAutoSaved
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.track = try c.decode(SCTrack.self, forKey: .track)
        self.fileName = try c.decode(String.self, forKey: .fileName)
        self.fileExtension = try c.decode(String.self, forKey: .fileExtension)
        self.fileSize = try c.decode(Int64.self, forKey: .fileSize)
        self.downloadedAt = try c.decode(Date.self, forKey: .downloadedAt)
        self.lastPlayedAt = try c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        self.isStandalone = try c.decode(Bool.self, forKey: .isStandalone)
        self.isAutoSaved = try c.decodeIfPresent(Bool.self, forKey: .isAutoSaved) ?? false
    }
}

/// Persisted metadata for an offline-downloaded playlist / album / station.
struct DownloadedPlaylist: Codable, Identifiable, Hashable, Sendable {
    let playlist: SCPlaylist
    var trackIDs: [Int]
    let downloadedAt: Date

    var id: String { playlist.stableID }
}

/// On-disk JSON manifest for all offline downloads.
struct DownloadManifest: Codable, Sendable {
    var version: Int = 1
    var tracks: [Int: DownloadedTrack] = [:]
    var playlists: [String: DownloadedPlaylist] = [:]
}

/// Live UI state for a single track's offline download.
enum TrackDownloadState: Equatable, Sendable {
    case notDownloaded
    case queued
    case downloading(progress: Double)
    case downloaded(fileSize: Int64)
    case failed(String)

    var isDownloaded: Bool {
        if case .downloaded = self { return true }
        return false
    }

    var isActive: Bool {
        switch self {
        case .queued, .downloading: true
        default: false
        }
    }
}

/// Live UI state for a playlist's offline download.
enum PlaylistDownloadState: Equatable, Sendable {
    case notDownloaded
    case resolving
    case downloading(completed: Int, total: Int, progress: Double)
    case partial(downloaded: Int, total: Int)
    case downloaded(trackCount: Int)

    var isDownloaded: Bool {
        if case .downloaded = self { return true }
        return false
    }

    var isActive: Bool {
        switch self {
        case .resolving, .downloading: true
        default: false
        }
    }
}

/// What the Save-to-Disk / Export sheet is exporting.
enum ExportRequest: Identifiable {
    case track(SCTrack)
    case playlist(SCPlaylist, tracks: [SCTrack]?)

    var id: String {
        switch self {
        case .track(let track): "export:track:\(track.id)"
        case .playlist(let playlist, _): "export:playlist:\(playlist.stableID)"
        }
    }

    var title: String {
        switch self {
        case .track(let track): track.title
        case .playlist(let playlist, _): playlist.title
        }
    }

    var artworkURL: URL? {
        switch self {
        case .track(let track): track.resolvedArtworkURL(size: .medium)
        case .playlist(let playlist, _): playlist.resolvedArtworkURL(size: .medium)
        }
    }
}

/// Sanitizes track & playlist names for safe macOS filenames.
enum FilenameSanitizer {
    private static let illegalCharacters = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        .union(.controlCharacters)
        .union(.newlines)

    static func sanitize(_ raw: String, fallback: String = "Untitled") -> String {
        let scalars = raw.unicodeScalars.map { illegalCharacters.contains($0) ? Character("-") : Character($0) }
        var cleaned = String(scalars)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.contains("  ") {
            cleaned = cleaned.replacingOccurrences(of: "  ", with: " ")
        }
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return fallback }
        if cleaned.count > 160 {
            cleaned = String(cleaned.prefix(160)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return cleaned.isEmpty ? fallback : cleaned
    }

    static func trackBaseName(track: SCTrack, index: Int? = nil, totalCount: Int = 0) -> String {
        let artist = sanitize(track.artistName, fallback: "Unknown Artist")
        let title = sanitize(track.title, fallback: "Track \(track.id)")
        let core = title.lowercased().hasPrefix(artist.lowercased() + " -") ? title : "\(artist) - \(title)"
        if let index {
            let digits = max(2, String(max(totalCount, index + 1)).count)
            let prefix = String(format: "%0\(digits)d", index + 1)
            return "\(prefix) - \(core)"
        }
        return core
    }

    /// Returns a non-colliding file URL in `directory` (`Name.ext`, `Name (2).ext`, ...).
    static func uniqueFileURL(
        in directory: URL,
        baseName: String,
        fileExtension: String,
        fileManager: FileManager = .default
    ) -> URL {
        let ext = fileExtension.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let first = directory.appendingPathComponent("\(baseName).\(ext)")
        if !fileManager.fileExists(atPath: first.path) {
            return first
        }
        for n in 2...999 {
            let candidate = directory.appendingPathComponent("\(baseName) (\(n)).\(ext)")
            if !fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return directory.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(6)).\(ext)")
    }
}
