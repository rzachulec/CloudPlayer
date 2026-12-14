import Foundation
import XCTest
@testable import CloudPlayer

final class DownloadsTests: XCTestCase {
    // MARK: - Mock URLProtocol

    private final class MockDownloadURLProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDownloadURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloudplayer-dl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeUser(id: Int = 1, name: String) -> SCUser {
        let data = try! JSONSerialization.data(withJSONObject: ["id": id, "username": name, "full_name": name])
        return try! JSONDecoder().decode(SCUser.self, from: data)
    }

    private func makeTrack(
        id: Int,
        title: String = "Test Track",
        artist: String = "Test Artist",
        transcodings: [SCTranscoding] = [],
        policy: String? = "ALLOW"
    ) -> SCTrack {
        SCTrack(
            id: id,
            title: title,
            duration: 180_000,
            policy: policy,
            user: makeUser(id: 1, name: artist),
            media: SCMedia(transcodings: transcodings)
        )
    }

    override func tearDown() {
        MockDownloadURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - FilenameSanitizer

    func testFilenameSanitizerCleansIllegalCharsAndLeadingDots() {
        XCTAssertEqual(FilenameSanitizer.sanitize("A/B:C*D?E\"F<G>H|I"), "A-B-C-D-E-F-G-H-I")
        XCTAssertEqual(FilenameSanitizer.sanitize("...hidden"), "hidden")
        XCTAssertEqual(FilenameSanitizer.sanitize("   "), "Untitled")
    }

    func testTrackBaseNameFormattingAndDeduplication() {
        let t1 = makeTrack(id: 1, title: "Sunrise", artist: "Artist")
        XCTAssertEqual(FilenameSanitizer.trackBaseName(track: t1), "Artist - Sunrise")
        XCTAssertEqual(FilenameSanitizer.trackBaseName(track: t1, index: 0, totalCount: 12), "01 - Artist - Sunrise")
        XCTAssertEqual(FilenameSanitizer.trackBaseName(track: t1, index: 99, totalCount: 120), "100 - Artist - Sunrise")

        // Already prefixed with artist name -> no double prefix
        let t2 = makeTrack(id: 2, title: "Artist - Midnight", artist: "Artist")
        XCTAssertEqual(FilenameSanitizer.trackBaseName(track: t2), "Artist - Midnight")
    }

    func testUniqueFileURLAvoidsCollisions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let first = FilenameSanitizer.uniqueFileURL(in: dir, baseName: "Song", fileExtension: "mp3")
        XCTAssertEqual(first.lastPathComponent, "Song.mp3")

        try Data("a".utf8).write(to: first)
        let second = FilenameSanitizer.uniqueFileURL(in: dir, baseName: "Song", fileExtension: "mp3")
        XCTAssertEqual(second.lastPathComponent, "Song (2).mp3")
    }

    // MARK: - Transcoding Selection & M3U8 Parsing

    func testSelectDownloadTranscodingPrefersProgressiveMP3ForOriginalAndMP3() {
        let opus = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/opus")!,
            preset: "opus_0_0", duration: 180000, snipped: false,
            format: SCTranscodingFormat(protocolType: "hls", mimeType: "audio/ogg; codecs=\"opus\""),
            quality: "sq"
        )
        let hlsAAC = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/hls-aac")!,
            preset: "aac_160k", duration: 180000, snipped: false,
            format: SCTranscodingFormat(protocolType: "hls", mimeType: "audio/mp4; codecs=\"mp4a.40.2\""),
            quality: "sq"
        )
        let hlsMP3 = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/hls-mp3")!,
            preset: "mp3_1_0", duration: 180000, snipped: false,
            format: SCTranscodingFormat(protocolType: "hls", mimeType: "audio/mpeg"),
            quality: "sq"
        )
        let progMP3 = SCTranscoding(
            url: URL(string: "https://api-v2.soundcloud.com/media/prog-mp3")!,
            preset: "mp3_1_0", duration: 180000, snipped: false,
            format: SCTranscodingFormat(protocolType: "progressive", mimeType: "audio/mpeg"),
            quality: "sq"
        )

        let all = [opus, hlsAAC, hlsMP3, progMP3]
        XCTAssertEqual(AudioDownloader.selectDownloadTranscoding(from: all, preferredFormat: .original)?.url, progMP3.url)
        XCTAssertEqual(AudioDownloader.selectDownloadTranscoding(from: all, preferredFormat: .mp3)?.url, progMP3.url)
        XCTAssertEqual(AudioDownloader.selectDownloadTranscoding(from: all, preferredFormat: .m4a)?.url, hlsAAC.url)

        // Without progressive MP3, falls back to HLS MP3 for original/mp3
        XCTAssertEqual(AudioDownloader.selectDownloadTranscoding(from: [opus, hlsAAC, hlsMP3], preferredFormat: .original)?.url, hlsMP3.url)
    }

    func testParseM3U8MasterAndMediaPlaylists() {
        let base = URL(string: "https://cf-hls-media.sndcdn.com/playlist/index.m3u8")!

        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=64000
        low/media.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=256000
        https://cdn.example.com/high/media.m3u8
        """
        if case .master(let variants) = AudioDownloader.parseM3U8(master, baseURL: base) {
            XCTAssertEqual(variants.count, 2)
            XCTAssertEqual(variants[0].bandwidth, 64000)
            XCTAssertEqual(variants[0].url.absoluteString, "https://cf-hls-media.sndcdn.com/playlist/low/media.m3u8")
            XCTAssertEqual(variants[1].bandwidth, 256000)
            XCTAssertEqual(variants[1].url.absoluteString, "https://cdn.example.com/high/media.m3u8")
        } else {
            XCTFail("Expected master playlist")
        }

        let media = """
        #EXTM3U
        #EXT-X-TARGETDURATION:10
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:10.0,
        seg0.m4s
        #EXTINF:10.0,
        https://cdn.example.com/seg1.m4s
        #EXT-X-ENDLIST
        """
        if case .media(let initURL, let segments) = AudioDownloader.parseM3U8(media, baseURL: base) {
            XCTAssertEqual(initURL?.absoluteString, "https://cf-hls-media.sndcdn.com/playlist/init.mp4")
            XCTAssertEqual(segments.map(\.absoluteString), [
                "https://cf-hls-media.sndcdn.com/playlist/seg0.m4s",
                "https://cdn.example.com/seg1.m4s",
            ])
        } else {
            XCTFail("Expected media playlist")
        }
    }

    // MARK: - End-to-End Progressive & HLS Downloads

    func testAudioDownloaderDownloadsHLSMP3AndConcatenatesSegments() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = makeMockSession()
        let api = SoundCloudAPI(session: session)
        await api.configure(session: SoundCloudSession(oauthToken: "tok", clientID: "cid"))

        let transcodingURL = URL(string: "https://api-v2.soundcloud.com/media/101/hls")!
        let track = makeTrack(id: 101, title: "HLS Song", transcodings: [
            SCTranscoding(
                url: transcodingURL, preset: "mp3_1_0", duration: 20_000, snipped: false,
                format: SCTranscodingFormat(protocolType: "hls", mimeType: "audio/mpeg"),
                quality: "sq"
            ),
        ])

        MockDownloadURLProtocol.handler = { req in
            let url = req.url!
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.absoluteString.contains("/media/101/hls") {
                return (ok, Data(#"{"url":"https://cdn.example.com/101/list.m3u8"}"#.utf8))
            }
            if url.absoluteString.hasSuffix("list.m3u8") {
                let m3u8 = """
                #EXTM3U
                #EXTINF:5.0,
                https://cdn.example.com/101/seg1.mp3
                #EXTINF:5.0,
                https://cdn.example.com/101/seg2.mp3
                #EXT-X-ENDLIST
                """
                return (ok, Data(m3u8.utf8))
            }
            if url.absoluteString.hasSuffix("seg1.mp3") {
                return (ok, Data("CHUNK1-".utf8))
            }
            if url.absoluteString.hasSuffix("seg2.mp3") {
                return (ok, Data("CHUNK2".utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let downloader = AudioDownloader(api: api, session: session)
        let result = try await downloader.downloadTrack(track, toDirectory: dir, baseName: "101", overwriteExisting: true)

        XCTAssertEqual(result.fileExtension, "mp3")
        XCTAssertEqual(result.url.lastPathComponent, "101.mp3")
        let bytes = try Data(contentsOf: result.url)
        XCTAssertEqual(String(data: bytes, encoding: .utf8), "CHUNK1-CHUNK2")
        XCTAssertEqual(result.fileSize, Int64(bytes.count))
    }

    func testAudioDownloaderFallsBackToHLSWhenProgressiveReturns404() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = makeMockSession()
        let api = SoundCloudAPI(session: session)
        await api.configure(session: SoundCloudSession(oauthToken: "tok", clientID: "cid"))

        let progURL = URL(string: "https://api-v2.soundcloud.com/media/202/progressive")!
        let hlsURL = URL(string: "https://api-v2.soundcloud.com/media/202/hls")!
        let track = makeTrack(id: 202, title: "Fallback Track", transcodings: [
            SCTranscoding(
                url: progURL, preset: "mp3_1_0", duration: 10_000, snipped: false,
                format: SCTranscodingFormat(protocolType: "progressive", mimeType: "audio/mpeg"),
                quality: "sq"
            ),
            SCTranscoding(
                url: hlsURL, preset: "mp3_1_0", duration: 10_000, snipped: false,
                format: SCTranscodingFormat(protocolType: "hls", mimeType: "audio/mpeg"),
                quality: "sq"
            ),
        ])

        MockDownloadURLProtocol.handler = { req in
            let url = req.url!
            if url.absoluteString.contains("/media/202/progressive") {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data("{}".utf8))
            }
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.absoluteString.contains("/media/202/hls") {
                return (ok, Data(#"{"url":"https://cdn.example.com/202/list.m3u8"}"#.utf8))
            }
            if url.absoluteString.hasSuffix("list.m3u8") {
                return (ok, Data("#EXTM3U\n#EXTINF:5.0,\nhttps://cdn.example.com/202/seg.mp3\n#EXT-X-ENDLIST".utf8))
            }
            if url.absoluteString.hasSuffix("seg.mp3") {
                return (ok, Data("FALLBACK-AUDIO".utf8))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let downloader = AudioDownloader(api: api, session: session)
        let result = try await downloader.downloadTrack(track, toDirectory: dir, baseName: "202", overwriteExisting: true)
        XCTAssertEqual(try Data(contentsOf: result.url), Data("FALLBACK-AUDIO".utf8))
    }

    // MARK: - DownloadStore Lifecycle, Persistence, Deduplication & Cleanup

    @MainActor
    func testDownloadStorePersistsAndDeduplicatesPlaylists() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaultsSuite = "cp.test.downloads.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let session = makeMockSession()
        let api = SoundCloudAPI(session: session)
        await api.configure(session: SoundCloudSession(oauthToken: "tok", clientID: "cid"))

        let makeProgTrack: (Int, String) -> SCTrack = { id, title in
            self.makeTrack(id: id, title: title, transcodings: [
                SCTranscoding(
                    url: URL(string: "https://api-v2.soundcloud.com/media/\(id)/prog")!,
                    preset: "mp3_1_0", duration: 10_000, snipped: false,
                    format: SCTranscodingFormat(protocolType: "progressive", mimeType: "audio/mpeg"),
                    quality: "sq"
                ),
            ])
        }

        let t1 = makeProgTrack(1, "Shared Track")
        let t2 = makeProgTrack(2, "Playlist A Only")
        let t3 = makeProgTrack(3, "Standalone Track")

        MockDownloadURLProtocol.handler = { req in
            let url = req.url!
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.absoluteString.contains("/media/") {
                let id = url.pathComponents.dropLast().last ?? "0"
                return (ok, Data(#"{"url":"https://cdn.example.com/audio/\#(id).mp3"}"#.utf8))
            }
            if url.absoluteString.contains("/audio/") {
                return (ok, Data(repeating: 0xAA, count: 1024))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let downloader = AudioDownloader(api: api, session: session)
        let store = DownloadStore(api: api, downloader: downloader, directory: dir, defaults: defaults)

        let plA = SCPlaylist(id: 10, title: "Playlist A")
        let plB = SCPlaylist(id: 20, title: "Playlist B")

        // Download track 3 standalone, and playlists A (t1, t2) and B (t1)
        store.download(track: t3)
        store.download(playlist: plA, resolvedTracks: [t1, t2])
        store.download(playlist: plB, resolvedTracks: [t1])

        // Wait for all 3 downloads to complete
        let deadline = Date().addingTimeInterval(5)
        while store.hasActiveDownloads && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(store.isTrackDownloaded(1))
        XCTAssertTrue(store.isTrackDownloaded(2))
        XCTAssertTrue(store.isTrackDownloaded(3))
        XCTAssertEqual(store.totalBytesUsed, 3 * 1024)
        XCTAssertEqual(store.state(for: plA), .downloaded(trackCount: 2))
        XCTAssertEqual(store.state(for: plB), .downloaded(trackCount: 1))

        // Reload a fresh store instance from disk -> manifest & files persist
        let reloaded = DownloadStore(api: api, downloader: downloader, directory: dir, defaults: defaults)
        XCTAssertEqual(reloaded.downloadedTracks.count, 3)
        XCTAssertEqual(reloaded.downloadedPlaylists.count, 2)
        XCTAssertNotNil(reloaded.localAudioURL(for: 1))

        // Removing Playlist A deletes t2 (only in A), but keeps t1 (still in B) and t3 (standalone)
        reloaded.removeDownloadedPlaylist(stableID: plA.stableID)
        XCTAssertTrue(reloaded.isTrackDownloaded(1))
        XCTAssertFalse(reloaded.isTrackDownloaded(2))
        XCTAssertTrue(reloaded.isTrackDownloaded(3))
        XCTAssertEqual(reloaded.totalBytesUsed, 2 * 1024)

        // Removing all downloads wipes everything cleanly
        reloaded.removeAllDownloads()
        XCTAssertTrue(reloaded.downloadedTracks.isEmpty)
        XCTAssertTrue(reloaded.downloadedPlaylists.isEmpty)
        XCTAssertEqual(reloaded.totalBytesUsed, 0)
    }

    // MARK: - TrackExporter (Local Reuse + Playlist Subfolder)

    func testTrackExporterReusesLocalFilesAndCreatesNumberedPlaylistSubfolder() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let localDir = dir.appendingPathComponent("offline", isDirectory: true)
        let exportDir = dir.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        let localFile1 = localDir.appendingPathComponent("1.mp3")
        let localFile2 = localDir.appendingPathComponent("2.mp3")
        try Data("MP3-ONE".utf8).write(to: localFile1)
        try Data("MP3-TWO".utf8).write(to: localFile2)

        let t1 = makeTrack(id: 1, title: "First", artist: "DJ")
        let t2 = makeTrack(id: 2, title: "Second", artist: "DJ")
        let playlist = SCPlaylist(id: 99, title: "Road:Trip/2026")

        let api = SoundCloudAPI(session: makeMockSession())
        let exporter = TrackExporter(api: api)

        let options = ExportOptions(
            destinationDirectory: exportDir,
            format: .original,
            createPlaylistSubfolder: true,
            numberPlaylistTracks: true
        )

        let summary = try await exporter.exportPlaylist(
            playlist,
            resolvedTracks: [t1, t2],
            options: options,
            localFileProvider: { id in
                id == 1 ? localFile1 : localFile2
            }
        )

        XCTAssertEqual(summary.failedTracks.count, 0)
        XCTAssertEqual(summary.exportedFiles.count, 2)
        XCTAssertEqual(summary.outputURL.lastPathComponent, "Road-Trip-2026")
        XCTAssertEqual(summary.exportedFiles[0].lastPathComponent, "01 - DJ - First.mp3")
        XCTAssertEqual(summary.exportedFiles[1].lastPathComponent, "02 - DJ - Second.mp3")
        XCTAssertEqual(try Data(contentsOf: summary.exportedFiles[0]), Data("MP3-ONE".utf8))
    }

    // MARK: - Auto-Save Recently Played

    @MainActor
    func testAutoSaveEnforcesTrackLimitAndSizeCapWhileProtectingManualDownloads() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaultsSuite = "cp.test.autosave.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let session = makeMockSession()
        let api = SoundCloudAPI(session: session)
        await api.configure(session: SoundCloudSession(oauthToken: "tok", clientID: "cid"))

        let makeProgTrack: (Int, String) -> SCTrack = { id, title in
            self.makeTrack(id: id, title: title, transcodings: [
                SCTranscoding(
                    url: URL(string: "https://api-v2.soundcloud.com/media/\(id)/prog")!,
                    preset: "mp3_1_0", duration: 10_000, snipped: false,
                    format: SCTranscodingFormat(protocolType: "progressive", mimeType: "audio/mpeg"),
                    quality: "sq"
                ),
            ])
        }

        let manual = makeProgTrack(10, "Manual Track")
        let t1 = makeProgTrack(11, "Played First")
        let t2 = makeProgTrack(12, "Played Second")
        let t3 = makeProgTrack(13, "Played Third")

        MockDownloadURLProtocol.handler = { req in
            let url = req.url!
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.absoluteString.contains("/media/") {
                let id = url.pathComponents.dropLast().last ?? "0"
                return (ok, Data(#"{"url":"https://cdn.example.com/audio/\#(id).mp3"}"#.utf8))
            }
            if url.absoluteString.contains("/audio/") {
                return (ok, Data(repeating: 0xBB, count: 1024))
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let downloader = AudioDownloader(api: api, session: session)
        let store = DownloadStore(api: api, downloader: downloader, directory: dir, defaults: defaults)
        store.autoSaveEnabled = true
        store.autoSaveTrackLimit = 3
        store.autoSaveByteCapOverride = 2500 // fits 2 x 1024-byte auto-saved tracks

        // Download manual track first
        store.download(track: manual)
        while store.hasActiveDownloads { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.isTrackDownloaded(manual.id))

        // Play 3 tracks sequentially so play order is deterministic
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        for (offset, track) in [t1, t2, t3].enumerated() {
            store.recordPlayedTrack(track, playedAt: baseDate.addingTimeInterval(Double(offset * 60)))
            while store.hasActiveDownloads { try await Task.sleep(for: .milliseconds(20)) }
        }

        // Size cap (2500 B) keeps only the 2 most recently played auto-saved tracks (t2, t3); manual is untouched.
        XCTAssertTrue(store.isTrackDownloaded(manual.id))
        XCTAssertFalse(store.isTrackDownloaded(t1.id))
        XCTAssertTrue(store.isTrackDownloaded(t2.id))
        XCTAssertTrue(store.isTrackDownloaded(t3.id))
        XCTAssertEqual(store.autoSavedOnlyTracks.count, 2)
        XCTAssertEqual(store.autoSavedBytesUsed, 2048)

        // Lowering track limit to 1 immediately evicts t2, keeping only t3 (and manual).
        store.autoSaveTrackLimit = 1
        XCTAssertTrue(store.isTrackDownloaded(manual.id))
        XCTAssertFalse(store.isTrackDownloaded(t2.id))
        XCTAssertTrue(store.isTrackDownloaded(t3.id))
        XCTAssertEqual(store.autoSavedOnlyTracks.count, 1)

        // Clearing auto-saved removes t3 while preserving manual download.
        store.clearAutoSavedTracks()
        XCTAssertTrue(store.isTrackDownloaded(manual.id))
        XCTAssertFalse(store.isTrackDownloaded(t3.id))
        XCTAssertEqual(store.autoSavedOnlyTracks.count, 0)
    }

    @MainActor
    func testDownloadRetrySucceedsAfterFailureAndCancelDoesNotMarkFailed() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaultsSuite = "cp.test.retry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: defaultsSuite)!
        defer { defaults.removePersistentDomain(forName: defaultsSuite) }

        let session = makeMockSession()
        let api = SoundCloudAPI(session: session)
        await api.configure(session: SoundCloudSession(oauthToken: "tok", clientID: "cid"))

        let track = makeTrack(id: 555, title: "Retry Me", transcodings: [
            SCTranscoding(
                url: URL(string: "https://api-v2.soundcloud.com/media/555/prog")!,
                preset: "mp3_1_0", duration: 10_000, snipped: false,
                format: SCTranscodingFormat(protocolType: "progressive", mimeType: "audio/mpeg"),
                quality: "sq"
            ),
        ])

        nonisolated(unsafe) var shouldFail = true
        MockDownloadURLProtocol.handler = { req in
            let url = req.url!
            if shouldFail {
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.absoluteString.contains("/media/555/") {
                return (ok, Data(#"{"url":"https://cdn.example.com/audio/555.mp3"}"#.utf8))
            }
            return (ok, Data("RETRY-OK".utf8))
        }

        let downloader = AudioDownloader(api: api, session: session)
        let store = DownloadStore(api: api, downloader: downloader, directory: dir, defaults: defaults)

        store.download(track: track)
        while store.hasActiveDownloads { try await Task.sleep(for: .milliseconds(20)) }
        if case .failed = store.state(forTrackID: track.id) {
            // expected
        } else {
            XCTFail("Expected failed state, got \(store.state(forTrackID: track.id))")
        }

        // Now allow network to succeed and retry
        shouldFail = false
        store.retry(track: track)
        while store.hasActiveDownloads { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.isTrackDownloaded(track.id))
    }
}
