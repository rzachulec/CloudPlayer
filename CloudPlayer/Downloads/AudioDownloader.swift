import AVFoundation
import Foundation
import OSLog

enum AudioDownloadError: LocalizedError, Equatable {
    case trackBlocked
    case noDownloadableTranscoding
    case httpStatus(Int)
    case invalidPlaylist
    case emptyStream
    case storageLimitExceeded(used: Int64, limit: Int64)
    case conversionFailed(String)

    var errorDescription: String? {
        switch self {
        case .trackBlocked:
            "This track is not available in your region."
        case .noDownloadableTranscoding:
            "No downloadable audio stream found for this track."
        case .httpStatus(let code):
            "Download failed (HTTP \(code))."
        case .invalidPlaylist:
            "Could not parse audio stream playlist."
        case .emptyStream:
            "The downloaded audio stream was empty."
        case .storageLimitExceeded(let used, let limit):
            "Offline storage limit reached (\(ByteCountFormatter.string(fromByteCount: used, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)))."
        case .conversionFailed(let reason):
            "Audio conversion failed: \(reason)"
        }
    }
}

/// Parsed M3U8 playlist (either a master playlist pointing to variants or a media playlist of segments).
enum M3U8Playlist: Equatable, Sendable {
    struct Variant: Equatable, Sendable {
        let bandwidth: Int
        let url: URL
    }

    case master([Variant])
    case media(initSegmentURL: URL?, segmentURLs: [URL])
}

struct DownloadedFileResult: Equatable, Sendable {
    let url: URL
    let fileExtension: String
    let fileSize: Int64
}

/// Downloads SoundCloud track audio (progressive MP3, HLS MP3, or HLS AAC) into a local file
/// with streaming disk writes, cooperative cancellation, progress reporting, and optional M4A export.
actor AudioDownloader {
    private struct StreamResponse: Decodable {
        let url: URL
    }

    private let api: SoundCloudAPI
    private let session: URLSession
    private let logger = Logger(subsystem: "local.cloudplayer", category: "AudioDownloader")

    init(api: SoundCloudAPI, session: URLSession = AudioDownloader.makeDownloadSession()) {
        self.api = api
        self.session = session
    }

    static func makeDownloadSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        config.httpAdditionalHeaders = [
            "User-Agent": SoundCloudAPI.userAgent,
            "Accept-Language": "en-US,en;q=0.9",
        ]
        return URLSession(configuration: config)
    }

    // MARK: - Transcoding Selection

    /// Returns all AVPlayer-compatible transcodings ordered by preference for `preferredFormat`.
    /// Trying candidates in order handles SoundCloud tracks whose progressive endpoint returns 404
    /// while their HLS stream succeeds.
    static func rankedDownloadTranscodings(
        from transcodings: [SCTranscoding],
        preferredFormat: ExportAudioFormat = .original
    ) -> [SCTranscoding] {
        let compatible = transcodings.filter { StreamResolver.isAVPlayerCompatible($0.format.mimeType) }
        guard !compatible.isEmpty else { return [] }

        let full = compatible.filter { $0.snipped != true }
        let snipped = compatible.filter { $0.snipped == true }

        func rank(_ list: [SCTranscoding]) -> [SCTranscoding] {
            let isRealMP3: (SCTranscoding) -> Bool = {
                let mime = $0.format.mimeType.lowercased()
                return mime.contains("mpeg") && !mime.contains("mpegurl")
            }
            let progressiveMP3 = list.filter {
                $0.format.protocolType == "progressive" && isRealMP3($0)
            }
            let hlsMP3 = list.filter {
                $0.format.protocolType == "hls" && isRealMP3($0)
            }
            let hlsAAC = list.filter {
                let mime = $0.format.mimeType.lowercased()
                return $0.format.protocolType == "hls" && (mime.contains("mp4a") || mime.contains("aac"))
            }

            let preferred: [SCTranscoding]
            switch preferredFormat {
            case .original, .mp3:
                preferred = progressiveMP3 + hlsMP3 + hlsAAC + list
            case .m4a:
                preferred = hlsAAC + progressiveMP3 + hlsMP3 + list
            }

            var seen = Set<URL>()
            return preferred.filter { seen.insert($0.url).inserted }
        }

        return rank(full) + rank(snipped)
    }

    /// Picks the highest-priority SoundCloud transcoding for downloading according to `preferredFormat`.
    static func selectDownloadTranscoding(
        from transcodings: [SCTranscoding],
        preferredFormat: ExportAudioFormat = .original
    ) -> SCTranscoding? {
        rankedDownloadTranscodings(from: transcodings, preferredFormat: preferredFormat).first
    }

    // MARK: - M3U8 Parser

    static func parseM3U8(_ content: String, baseURL: URL) -> M3U8Playlist {
        let lines = content.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var variants: [M3U8Playlist.Variant] = []
        var pendingBandwidth: Int?
        var initSegmentURL: URL?
        var segmentURLs: [URL] = []

        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingBandwidth = parseBandwidth(from: line) ?? 0
            } else if line.hasPrefix("#EXT-X-MAP:") {
                if let uri = parseQuotedAttribute("URI", from: line),
                   let resolved = URL(string: uri, relativeTo: baseURL)?.absoluteURL {
                    initSegmentURL = resolved
                }
            } else if line.hasPrefix("#") {
                continue
            } else if let resolved = URL(string: line, relativeTo: baseURL)?.absoluteURL {
                if let bw = pendingBandwidth {
                    variants.append(M3U8Playlist.Variant(bandwidth: bw, url: resolved))
                    pendingBandwidth = nil
                } else {
                    segmentURLs.append(resolved)
                }
            }
        }

        if !variants.isEmpty {
            return .master(variants)
        }
        return .media(initSegmentURL: initSegmentURL, segmentURLs: segmentURLs)
    }

    private static func parseBandwidth(from line: String) -> Int? {
        guard let range = line.range(of: "BANDWIDTH=") else { return nil }
        let tail = line[range.upperBound...]
        let digits = tail.prefix { $0.isNumber }
        return Int(digits)
    }

    private static func parseQuotedAttribute(_ name: String, from line: String) -> String? {
        let prefix = "\(name)=\""
        guard let start = line.range(of: prefix)?.upperBound else { return nil }
        guard let end = line[start...].firstIndex(of: "\"") else { return nil }
        return String(line[start..<end])
    }

    // MARK: - Download Execution

    /// Downloads `track` into `destinationURL` (without extension; the final extension is appended
    /// and returned in `DownloadedFileResult`).
    func downloadTrack(
        _ track: SCTrack,
        toDirectory directory: URL,
        baseName: String,
        preferredFormat: ExportAudioFormat = .original,
        overwriteExisting: Bool = false,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> DownloadedFileResult {
        if track.isBlocked {
            throw AudioDownloadError.trackBlocked
        }

        let (chosen, streamURL) = try await resolveDownloadStream(for: track, preferredFormat: preferredFormat)
        try Task.checkCancellation()

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let tempDir = fm.temporaryDirectory.appendingPathComponent("CloudPlayerDownloads", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let isMP3 = chosen.format.mimeType.lowercased().contains("mpeg")
        let tempRawURL = tempDir.appendingPathComponent("\(UUID().uuidString).\(isMP3 ? "mp3" : "m4a")")
        defer { try? fm.removeItem(at: tempRawURL) }

        if chosen.format.protocolType == "progressive" {
            try await downloadProgressive(from: streamURL, to: tempRawURL, onProgress: onProgress)
        } else {
            try await downloadHLS(from: streamURL, to: tempRawURL, onProgress: onProgress)
        }

        try Task.checkCancellation()

        let rawSize = fileSize(at: tempRawURL)
        guard rawSize > 0 else {
            throw AudioDownloadError.emptyStream
        }

        // Determine final format & whether remux/conversion is needed.
        let needsM4AConversion = (preferredFormat == .m4a && isMP3)
        let needsM4ARemux = !isMP3 && chosen.format.protocolType == "hls"

        let finalExt: String
        let readyFileURL: URL
        var tempConvertedURL: URL?

        if needsM4AConversion || needsM4ARemux {
            let converted = tempDir.appendingPathComponent("\(UUID().uuidString).m4a")
            tempConvertedURL = converted
            do {
                try await Self.exportToM4A(
                    sourceURL: tempRawURL,
                    destinationURL: converted,
                    track: track,
                    preferPassthrough: needsM4ARemux && !needsM4AConversion
                )
                readyFileURL = converted
                finalExt = "m4a"
            } catch {
                // If remuxing an already-valid fMP4/m4a fails, fall back to the assembled file if playable.
                if needsM4ARemux && !needsM4AConversion {
                    logger.notice("M4A remux fallback for track \(track.id): \(error.localizedDescription, privacy: .public)")
                    readyFileURL = tempRawURL
                    finalExt = "m4a"
                } else {
                    throw error
                }
            }
        } else {
            readyFileURL = tempRawURL
            finalExt = isMP3 ? "mp3" : "m4a"
        }

        defer {
            if let tempConvertedURL {
                try? fm.removeItem(at: tempConvertedURL)
            }
        }

        let targetURL: URL
        if overwriteExisting {
            targetURL = directory.appendingPathComponent("\(baseName).\(finalExt)")
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
        } else {
            targetURL = FilenameSanitizer.uniqueFileURL(in: directory, baseName: baseName, fileExtension: finalExt, fileManager: fm)
        }

        try fm.moveItem(at: readyFileURL, to: targetURL)
        let finalSize = fileSize(at: targetURL)
        onProgress?(1.0)
        return DownloadedFileResult(url: targetURL, fileExtension: finalExt, fileSize: finalSize)
    }

    // MARK: - Stream Resolution with Fallback & Fresh Track Retry

    private func resolveDownloadStream(
        for track: SCTrack,
        preferredFormat: ExportAudioFormat
    ) async throws -> (SCTranscoding, URL) {
        do {
            return try await resolveFromCandidates(of: track, preferredFormat: preferredFormat)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Cached tracks may hold expired track_authorization or stale transcoding URLs:
            // re-fetch the fresh track once and retry before giving up.
            if let fresh = try? await api.fetchTracks(ids: [track.id]).first {
                if fresh.isBlocked { throw AudioDownloadError.trackBlocked }
                return try await resolveFromCandidates(of: fresh, preferredFormat: preferredFormat)
            }
            throw error
        }
    }

    private func resolveFromCandidates(
        of track: SCTrack,
        preferredFormat: ExportAudioFormat
    ) async throws -> (SCTranscoding, URL) {
        let candidates = Self.rankedDownloadTranscodings(
            from: track.media?.transcodings ?? [],
            preferredFormat: preferredFormat
        )
        guard !candidates.isEmpty else {
            throw AudioDownloadError.noDownloadableTranscoding
        }

        var query: [URLQueryItem] = []
        if let auth = track.trackAuthorization, !auth.isEmpty {
            query.append(URLQueryItem(name: "track_authorization", value: auth))
        }

        var lastError: Error?
        for candidate in candidates {
            try Task.checkCancellation()
            do {
                let streamData = try await api.sendData(path: candidate.url.absoluteString, query: query)
                let streamURL = try JSONDecoder().decode(StreamResponse.self, from: streamData).url
                return (candidate, streamURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.notice("Transcoding \(candidate.format.protocolType, privacy: .public) (\(candidate.format.mimeType, privacy: .public)) failed for track \(track.id): \(error.localizedDescription, privacy: .public)")
                lastError = error
            }
        }
        throw lastError ?? AudioDownloadError.noDownloadableTranscoding
    }

    // MARK: - Progressive & HLS Downloaders

    private func downloadProgressive(
        from url: URL,
        to destinationURL: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw AudioDownloadError.httpStatus(0)
        }
        guard (200...299).contains(http.statusCode) else {
            throw AudioDownloadError.httpStatus(http.statusCode)
        }

        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        defer { try? handle.close() }

        let expectedLength = http.expectedContentLength
        var received: Int64 = 0
        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var lastReported: Double = 0

        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try Task.checkCancellation()
                try handle.write(contentsOf: buffer)
                received += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if expectedLength > 0 {
                    let progress = min(Double(received) / Double(expectedLength), 0.99)
                    if progress - lastReported >= 0.02 {
                        lastReported = progress
                        onProgress?(progress)
                    }
                }
            }
        }

        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            received += Int64(buffer.count)
        }
    }

    private func downloadHLS(
        from playlistURL: URL,
        to destinationURL: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws {
        let (initURL, segments) = try await resolveHLSSegments(from: playlistURL)
        guard !segments.isEmpty else {
            throw AudioDownloadError.invalidPlaylist
        }

        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: destinationURL)
        defer { try? handle.close() }

        if let initURL {
            let initData = try await fetchData(from: initURL)
            try handle.write(contentsOf: initData)
        }

        let total = Double(segments.count)
        for (index, segURL) in segments.enumerated() {
            try Task.checkCancellation()
            let chunk = try await fetchData(from: segURL)
            try handle.write(contentsOf: chunk)
            onProgress?(min(Double(index + 1) / total, 0.99))
        }
    }

    private func resolveHLSSegments(from url: URL, depth: Int = 0) async throws -> (URL?, [URL]) {
        guard depth < 3 else { throw AudioDownloadError.invalidPlaylist }
        let data = try await fetchData(from: url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw AudioDownloadError.invalidPlaylist
        }
        switch Self.parseM3U8(text, baseURL: url) {
        case .master(let variants):
            guard let best = variants.max(by: { $0.bandwidth < $1.bandwidth }) else {
                throw AudioDownloadError.invalidPlaylist
            }
            return try await resolveHLSSegments(from: best.url, depth: depth + 1)
        case .media(let initURL, let segments):
            return (initURL, segments)
        }
    }

    private func fetchData(from url: URL) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse else {
            throw AudioDownloadError.httpStatus(0)
        }
        guard (200...299).contains(http.statusCode) else {
            throw AudioDownloadError.httpStatus(http.statusCode)
        }
        return data
    }

    // MARK: - M4A Remux / Conversion

    /// Converts or remuxes an audio file to `.m4a` with title & artist metadata.
    static func exportToM4A(
        sourceURL: URL,
        destinationURL: URL,
        track: SCTrack,
        preferPassthrough: Bool = false
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        let preset = preferPassthrough ? AVAssetExportPresetPassthrough : AVAssetExportPresetAppleM4A
        guard let exporter = AVAssetExportSession(asset: asset, presetName: preset)
                ?? AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioDownloadError.conversionFailed("Unable to initialize audio exporter.")
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }

        exporter.outputURL = destinationURL
        exporter.outputFileType = .m4a

        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = track.title as NSString

        let artistItem = AVMutableMetadataItem()
        artistItem.identifier = .commonIdentifierArtist
        artistItem.value = track.artistName as NSString

        exporter.metadata = [titleItem, artistItem]

        await exporter.export()
        if let error = exporter.error {
            throw AudioDownloadError.conversionFailed(error.localizedDescription)
        }
        guard exporter.status == .completed else {
            throw AudioDownloadError.conversionFailed("Export ended with status \(exporter.status.rawValue).")
        }
    }

    private func fileSize(at url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }
}
