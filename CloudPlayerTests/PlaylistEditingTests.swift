import Foundation
import XCTest
@testable import CloudPlayer

final class PlaylistEditingTests: XCTestCase {
    override func tearDown() {
        PlaylistMockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - API request shapes

    func testCreatePlaylistPostsWrappedPlaylistBody() async throws {
        let seen = RequestLog()
        PlaylistMockURLProtocol.handler = { req in
            seen.append(req)
            return Self.ok(req, #"{"id":7,"title":"Road trip","sharing":"private","tracks":[{"id":1},{"id":2}]}"#)
        }
        let api = await Self.makeAPI()
        let made = try await api.createPlaylist(title: "Road trip", description: "Summer", sharing: "private", trackIDs: [1, 2])

        XCTAssertEqual(made.id, 7)
        XCTAssertTrue(made.isPrivate)
        let req = try XCTUnwrap(seen.all.first)
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.path, "/playlists")
        let body = try XCTUnwrap(req.json?["playlist"] as? [String: Any])
        XCTAssertEqual(body["title"] as? String, "Road trip")
        XCTAssertEqual(body["description"] as? String, "Summer")
        XCTAssertEqual(body["sharing"] as? String, "private")
        XCTAssertEqual(body["tracks"] as? [Int], [1, 2])
    }

    func testUpdatePlaylistSendsOnlyGivenFieldsAndDeleteUsesDELETE() async throws {
        let seen = RequestLog()
        PlaylistMockURLProtocol.handler = { req in
            seen.append(req)
            return Self.ok(req, #"{"id":7,"title":"Renamed"}"#)
        }
        let api = await Self.makeAPI()
        _ = try await api.updatePlaylist(id: 7, title: "Renamed")
        _ = try await api.updatePlaylist(id: 7, trackIDs: [3, 1])
        try await api.deletePlaylist(id: 7)

        let reqs = seen.all
        XCTAssertEqual(reqs.map(\.method), ["PUT", "PUT", "DELETE"])
        XCTAssertEqual(Set(reqs.map(\.path)), ["/playlists/7"])
        let rename = try XCTUnwrap(reqs[0].json?["playlist"] as? [String: Any])
        XCTAssertEqual(Set(rename.keys), ["title"])
        let retrack = try XCTUnwrap(reqs[1].json?["playlist"] as? [String: Any])
        XCTAssertEqual(retrack["tracks"] as? [Int], [3, 1])
    }

    func testPlaylistAndStationLikesUsePUTAndDELETE() async throws {
        let seen = RequestLog()
        PlaylistMockURLProtocol.handler = { req in
            seen.append(req)
            return Self.ok(req, "{}")
        }
        let api = await Self.makeAPI()
        try await api.setPlaylistLiked(true, userID: 1, playlist: SCPlaylist(id: 7, title: "Album"))
        try await api.setPlaylistLiked(false, userID: 1, playlist: SCPlaylist(urn: "soundcloud:system-playlists:station:x", title: "Station"))

        XCTAssertEqual(seen.all.map(\.method), ["PUT", "DELETE"])
        XCTAssertEqual(seen.all.map(\.path), [
            "/users/1/playlist_likes/7",
            "/users/1/system_playlist_likes/soundcloud:system-playlists:station:x",
        ])
    }

    // MARK: - PlaylistStore

    /// Adds re-read the playlist, skip tracks already in it, and run one after another so the
    /// second add builds on the first instead of overwriting it.
    @MainActor
    func testAddsAppendToLatestTracklistAndSkipDuplicates() async throws {
        let server = FakePlaylistServer(trackIDs: [1, 2])
        PlaylistMockURLProtocol.handler = server.handle
        let store = PlaylistStore(api: await Self.makeAPI())
        let playlist = SCPlaylist(id: 7, title: "Mix")

        let done = expectation(description: "two adds finish")
        done.expectedFulfillmentCount = 2
        var toasts: [String] = []
        store.onToast = { message, _ in toasts.append(message); done.fulfill() }

        store.add([SCTrack(id: 2, title: "Two"), SCTrack(id: 3, title: "Three")], to: playlist)
        store.add([SCTrack(id: 4, title: "Four")], to: playlist)
        await fulfillment(of: [done], timeout: 5)

        XCTAssertEqual(server.trackIDs, [1, 2, 3, 4])
        XCTAssertEqual(store.current(playlist).trackIDs, [1, 2, 3, 4])
        XCTAssertEqual(store.current(playlist).trackCount, 4)
        XCTAssertEqual(store.trackRevision(of: playlist), 2)
        XCTAssertEqual(toasts, ["Added “Three” to “Mix”", "Added “Four” to “Mix”"])
    }

    @MainActor
    func testRemoveDropsOneOccurrence() async throws {
        let server = FakePlaylistServer(trackIDs: [5, 6, 5])
        PlaylistMockURLProtocol.handler = server.handle
        let store = PlaylistStore(api: await Self.makeAPI())
        let playlist = SCPlaylist(id: 7, title: "Mix")

        let done = expectation(description: "removed")
        var result: Bool?
        store.remove(SCTrack(id: 5, title: "Five"), from: playlist) { result = $0; done.fulfill() }
        await fulfillment(of: [done], timeout: 5)

        XCTAssertEqual(result, true)
        XCTAssertEqual(server.trackIDs, [6, 5])
    }

    @MainActor
    func testApplyEditsHidesDeletedAndShowsCreatedAndRenamed() async throws {
        PlaylistMockURLProtocol.handler = { req in
            switch req.httpMethod {
            case "POST": Self.ok(req, #"{"id":9,"title":"Fresh"}"#)
            case "PUT": Self.ok(req, #"{"id":1,"title":"Renamed","sharing":"private"}"#)
            default: Self.ok(req, "{}")
            }
        }
        let store = PlaylistStore(api: await Self.makeAPI())
        let a = SCPlaylist(id: 1, title: "A"), b = SCPlaylist(id: 2, title: "B")

        try await store.create(title: "Fresh", description: "", isPrivate: false)
        try await store.updateDetails(of: a, title: "Renamed", description: "", isPrivate: true)
        try await store.delete(b)

        let shown = store.applyEdits(to: [a, b], includeCreated: true)
        XCTAssertEqual(shown.map(\.title), ["Fresh", "Renamed"])
        XCTAssertTrue(shown[1].isPrivate)
        XCTAssertEqual(store.applyEdits(to: [a, b], includeCreated: false).map(\.title), ["Renamed"])
    }

    func testOnlyOwnPlaylistsAreEditable() throws {
        let me = try JSONDecoder().decode(SCUser.self, from: Data(#"{"id":1,"username":"me"}"#.utf8))
        let other = try JSONDecoder().decode(SCUser.self, from: Data(#"{"id":2,"username":"other"}"#.utf8))
        XCTAssertTrue(SCPlaylist(id: 5, title: "Mine", user: me).isEditable(by: 1))
        XCTAssertFalse(SCPlaylist(id: 5, title: "Theirs", user: other).isEditable(by: 1))
        XCTAssertFalse(SCPlaylist(id: 5, title: "My album", isAlbum: true, user: me).isEditable(by: 1))
        XCTAssertFalse(SCPlaylist(urn: "soundcloud:system-playlists:x", title: "Station", user: me).isEditable(by: 1))
    }

    // MARK: - Helpers

    private static func makeAPI() async -> SoundCloudAPI {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PlaylistMockURLProtocol.self]
        let api = SoundCloudAPI(session: URLSession(configuration: config))
        await api.configure(session: SoundCloudSession(oauthToken: "tok", clientID: "cid"))
        return api
    }

    fileprivate static func ok(_ req: URLRequest, _ body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }
}

/// One playlist (id 7) whose tracklist GET returns and PUT replaces.
private final class FakePlaylistServer: @unchecked Sendable {
    private let lock = NSLock()
    private var _trackIDs: [Int]
    var trackIDs: [Int] { lock.withLock { _trackIDs } }

    init(trackIDs: [Int]) { _trackIDs = trackIDs }

    func handle(_ req: URLRequest) throws -> (HTTPURLResponse, Data) {
        let logged = LoggedRequest(req)
        XCTAssertEqual(logged.path, "/playlists/7")
        if logged.method == "PUT", let ids = (logged.json?["playlist"] as? [String: Any])?["tracks"] as? [Int] {
            lock.withLock { _trackIDs = ids }
        }
        let stubs = trackIDs.map { #"{"id":\#($0)}"# }.joined(separator: ",")
        return PlaylistEditingTests.ok(req, #"{"id":7,"title":"Mix","tracks":[\#(stubs)]}"#)
    }
}

private struct LoggedRequest {
    let method: String
    let path: String
    let body: Data

    init(_ req: URLRequest) {
        method = req.httpMethod ?? "GET"
        path = req.url?.path ?? ""
        var data = req.httpBody ?? Data()
        if data.isEmpty, let stream = req.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buf, maxLength: buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
            }
        }
        body = data
    }

    var json: [String: Any]? {
        (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [LoggedRequest] = []
    var all: [LoggedRequest] { lock.withLock { items } }
    func append(_ req: URLRequest) { lock.withLock { items.append(LoggedRequest(req)) } }
}

private final class PlaylistMockURLProtocol: URLProtocol {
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
