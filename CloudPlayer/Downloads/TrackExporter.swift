import Foundation
import OSLog

struct ExportOptions: Sendable {
    var destinationDirectory: URL
    var format: ExportAudioFormat
    var createPlaylistSubfolder: Bool = true
    var numberPlaylistTracks: Bool = true

    static let defaultFormatKey = "cp.export.format"
    static let defaultDestinationKey = "cp.export.destination"

    static var defaultDestinationURL: URL {
        if let saved = UserDefaults.standard.string(forKey: defaultDestinationKey),
           !saved.isEmpty {
            let url = URL(fileURLWithPath: saved, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
#if os(macOS)
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
#else
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
#endif
    }

    static var defaultFormat: ExportAudioFormat {
        if let raw = UserDefaults.standard.string(forKey: defaultFormatKey),
           let fmt = ExportAudioFormat(rawValue: raw) {
            return fmt
        }
        return .original
    }
}

struct ExportProgress: Sendable {
    let completedCount: Int
    let totalCount: Int
    let currentTrackTitle: String
    let overallFraction: Double
}

struct ExportSummary: Sendable {
    /// The exported audio file (for a single track) or the destination/playlist folder (for a playlist).
    let outputURL: URL
    let exportedFiles: [URL]
    let failedTracks: [(title: String, reason: String)]
}

/// Exports individual tracks or playlists as standalone audio files to a user-chosen folder on disk.
/// Reuses local offline downloads when available to avoid redundant network transfers.
struct TrackExporter {
    private let api: SoundCloudAPI
    private let downloader: AudioDownloader
    private let logger = Logger(subsystem: "local.cloudplayer", category: "TrackExporter")

    init(api: SoundCloudAPI, downloader: AudioDownloader? = nil) {
        self.api = api
        self.downloader = downloader ?? AudioDownloader(api: api)
    }

    /// Exports a single track to `options.destinationDirectory`.
    func exportTrack(
        _ track: SCTrack,
        options: ExportOptions,
        localFileProvider: (@Sendable (Int) async -> URL?)? = nil,
        onProgress: (@Sendable (ExportProgress) -> Void)? = nil
    ) async throws -> ExportSummary {
        onProgress?(ExportProgress(completedCount: 0, totalCount: 1, currentTrackTitle: track.title, overallFraction: 0))
        let baseName = FilenameSanitizer.trackBaseName(track: track)
        let savedURL = try await exportSingleTrack(
            track,
            toDirectory: options.destinationDirectory,
            baseName: baseName,
            format: options.format,
            localFileProvider: localFileProvider
        ) { frac in
            onProgress?(ExportProgress(completedCount: 0, totalCount: 1, currentTrackTitle: track.title, overallFraction: frac))
        }
        onProgress?(ExportProgress(completedCount: 1, totalCount: 1, currentTrackTitle: track.title, overallFraction: 1.0))
        return ExportSummary(outputURL: savedURL, exportedFiles: [savedURL], failedTracks: [])
    }

    /// Exports every track in a playlist to `options.destinationDirectory` (optionally inside a
    /// sanitized playlist subfolder with numbered filenames).
    func exportPlaylist(
        _ playlist: SCPlaylist,
        resolvedTracks: [SCTrack]?,
        options: ExportOptions,
        localFileProvider: (@Sendable (Int) async -> URL?)? = nil,
        onProgress: (@Sendable (ExportProgress) -> Void)? = nil
    ) async throws -> ExportSummary {
        let tracks: [SCTrack]
        if let resolvedTracks, !resolvedTracks.isEmpty {
            tracks = resolvedTracks
        } else {
            tracks = try await api.resolveTracks(for: playlist)
        }
        try Task.checkCancellation()

        let fm = FileManager.default
        let targetDir: URL
        if options.createPlaylistSubfolder {
            let folderName = FilenameSanitizer.sanitize(playlist.title, fallback: "Playlist")
            targetDir = options.destinationDirectory.appendingPathComponent(folderName, isDirectory: true)
        } else {
            targetDir = options.destinationDirectory
        }
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        guard !tracks.isEmpty else {
            return ExportSummary(outputURL: targetDir, exportedFiles: [], failedTracks: [])
        }

        var exported: [URL] = []
        var failures: [(title: String, reason: String)] = []
        let total = tracks.count

        for (index, track) in tracks.enumerated() {
            try Task.checkCancellation()
            let baseName = FilenameSanitizer.trackBaseName(
                track: track,
                index: options.numberPlaylistTracks ? index : nil,
                totalCount: total
            )
            onProgress?(ExportProgress(
                completedCount: index,
                totalCount: total,
                currentTrackTitle: track.title,
                overallFraction: Double(index) / Double(total)
            ))

            do {
                let savedURL = try await exportSingleTrack(
                    track,
                    toDirectory: targetDir,
                    baseName: baseName,
                    format: options.format,
                    localFileProvider: localFileProvider
                ) { trackFrac in
                    let overall = (Double(index) + trackFrac) / Double(total)
                    onProgress?(ExportProgress(
                        completedCount: index,
                        totalCount: total,
                        currentTrackTitle: track.title,
                        overallFraction: overall
                    ))
                }
                exported.append(savedURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.notice("Skipping failed track \(track.id) during playlist export: \(error.localizedDescription, privacy: .public)")
                failures.append((title: track.title, reason: error.localizedDescription))
            }
        }

        onProgress?(ExportProgress(
            completedCount: total,
            totalCount: total,
            currentTrackTitle: playlist.title,
            overallFraction: 1.0
        ))

        return ExportSummary(outputURL: targetDir, exportedFiles: exported, failedTracks: failures)
    }

    // MARK: - Single Track Helper (Local Reuse or Network Download)

    private func exportSingleTrack(
        _ track: SCTrack,
        toDirectory directory: URL,
        baseName: String,
        format: ExportAudioFormat,
        localFileProvider: (@Sendable (Int) async -> URL?)?,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        if let localURL = await localFileProvider?(track.id), fm.fileExists(atPath: localURL.path) {
            let localExt = localURL.pathExtension.lowercased()
            let canCopyDirectly = (format == .original)
                || (format == .mp3 && localExt == "mp3")
                || (format == .m4a && localExt == "m4a")

            if canCopyDirectly {
                let dest = FilenameSanitizer.uniqueFileURL(
                    in: directory,
                    baseName: baseName,
                    fileExtension: localExt.isEmpty ? "mp3" : localExt,
                    fileManager: fm
                )
                try fm.copyItem(at: localURL, to: dest)
                onProgress?(1.0)
                return dest
            }

            if format == .m4a {
                let dest = FilenameSanitizer.uniqueFileURL(
                    in: directory,
                    baseName: baseName,
                    fileExtension: "m4a",
                    fileManager: fm
                )
                try await AudioDownloader.exportToM4A(sourceURL: localURL, destinationURL: dest, track: track)
                onProgress?(1.0)
                return dest
            }
        }

        let result = try await downloader.downloadTrack(
            track,
            toDirectory: directory,
            baseName: baseName,
            preferredFormat: format,
            overwriteExisting: false,
            onProgress: onProgress
        )
        return result.url
    }
}
