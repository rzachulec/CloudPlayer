import Foundation
import XCTest
@testable import CloudPlayer

final class SessionAndAPITests: XCTestCase {
    private final class InMemoryPersistence: SessionPersistence, @unchecked Sendable {
        var stored: SoundCloudSession?
        func load() -> SoundCloudSession? { stored }
        func save(_ session: SoundCloudSession) throws { stored = session }
        func clear() throws { stored = nil }
    }

    @MainActor
    func testSessionStoreLifecycle() {
        let persistence = InMemoryPersistence()
        let store = SessionStore(persistence: persistence)

        store.bootstrap()
        XCTAssertEqual(store.state, .signedOut)
        XCTAssertNil(store.session)

        let initial = SoundCloudSession(oauthToken: "tok_123", refreshToken: "ref_456", clientID: "cid_abc")
        store.save(initial)
        XCTAssertEqual(store.state, .signedIn)
        XCTAssertEqual(persistence.stored?.oauthToken, "tok_123")

        store.updateClientID("cid_new")
        XCTAssertEqual(store.session?.clientID, "cid_new")
        XCTAssertEqual(persistence.stored?.clientID, "cid_new")

        store.signOut()
        XCTAssertEqual(store.state, .signedOut)
        XCTAssertNil(store.session)
        XCTAssertNil(persistence.stored)
    }

    func testFileSessionPersistenceRoundTrip() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloudplayer-test-\(UUID().uuidString)/session.json")
        defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }

        let persistence = FileSessionPersistence(url: tmp)
        XCTAssertNil(persistence.load())

        let session = SoundCloudSession(oauthToken: "oauth_xyz", refreshToken: "refresh_1", clientID: "cid_999", userID: 42, username: "tester")
        try persistence.save(session)

        let loaded = persistence.load()
        XCTAssertEqual(loaded?.oauthToken, "oauth_xyz")
        XCTAssertEqual(loaded?.refreshToken, "refresh_1")
        XCTAssertEqual(loaded?.clientID, "cid_999")
        XCTAssertEqual(loaded?.userID, 42)
        XCTAssertEqual(loaded?.username, "tester")

        try persistence.clear()
        XCTAssertNil(persistence.load())
    }

    func testClientIDExtractionFromHTMLAndJS() {
        let html = """
        <html><body>
        <script crossorigin src="https://a-v2.sndcdn.com/assets/0-abc123.js"></script>
        <script crossorigin src="https://a-v2.sndcdn.com/assets/49-def456.js"></script>
        </body></html>
        """
        let urls = SoundCloudAPI.extractAssetScriptURLs(from: html)
        XCTAssertEqual(urls.count, 2)
        XCTAssertEqual(urls.last?.absoluteString, "https://a-v2.sndcdn.com/assets/49-def456.js")

        let js = #"const cfg={foo:1,client_id:"AbCdEfGhIjKlMnOpQrStUvWxYz012345",bar:2};"#
        XCTAssertEqual(SoundCloudAPI.extractClientID(fromJS: js), "AbCdEfGhIjKlMnOpQrStUvWxYz012345")
    }

    func testSCUserDecodingAndImageVariant() throws {
        let json = """
        {
          "id": 123456,
          "username": "jan",
          "full_name": "Jan Test",
          "permalink": "jan-test",
          "permalink_url": "https://soundcloud.com/jan-test",
          "avatar_url": "https://i1.sndcdn.com/avatars-000123-abc-large.jpg",
          "followers_count": 10,
          "followings_count": 20,
          "likes_count": 300,
          "track_count": 5,
          "verified": true
        }
        """
        let user = try JSONDecoder().decode(SCUser.self, from: Data(json.utf8))
        XCTAssertEqual(user.id, 123456)
        XCTAssertEqual(user.displayName, "Jan Test")
        XCTAssertEqual(user.likesCount, 300)
        XCTAssertEqual(
            user.avatarURL(size: .large)?.absoluteString,
            "https://i1.sndcdn.com/avatars-000123-abc-t500x500.jpg"
        )
    }

    func testSoundCloudAPIFetchCurrentUserAndClientIDRefresh() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        var requests: [URLRequest] = []
        MockURLProtocol.handler = { req in
            requests.append(req)
            let url = req.url!.absoluteString
            if url.contains("api-v2.soundcloud.com/me") {
                XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "OAuth my_token")
                if url.contains("client_id=stale_cid") {
                    let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    return (resp, Data())
                }
                XCTAssertTrue(url.contains("client_id=FreshClientID1234567890123456"))
                let body = #"{"id":99,"username":"demo","likes_count":7}"#
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(body.utf8))
            }
            if url == "https://soundcloud.com" || url == "https://soundcloud.com/" {
                let html = #"<script src="https://a-v2.sndcdn.com/assets/app-1.js"></script>"#
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(html.utf8))
            }
            if url == "https://a-v2.sndcdn.com/assets/app-1.js" {
                let js = #"window.__sc={client_id:"FreshClientID1234567890123456"};"#
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (resp, Data(js.utf8))
            }
            XCTFail("Unexpected URL: \(url)")
            let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }

        let api = SoundCloudAPI(session: mockSession)
        await api.configure(session: SoundCloudSession(oauthToken: "my_token", clientID: "stale_cid"))

        let user = try await api.fetchCurrentUser()
        XCTAssertEqual(user.id, 99)
        XCTAssertEqual(user.username, "demo")
        XCTAssertEqual(user.likesCount, 7)
        let updatedCID = await api.currentClientID()
        XCTAssertEqual(updatedCID, "FreshClientID1234567890123456")
    }

    // MARK: - Token refresh

    private static func makeJWT(exp: Date, clientID: String = "jwt_cid") -> String {
        func b64(_ s: String) -> String {
            Data(s.utf8).base64EncodedString()
                .replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
        }
        let claims = #"{"exp":\#(Int(exp.timeIntervalSince1970)),"client_id":"\#(clientID)","sub":"x"}"#
        return "\(b64(#"{"alg":"RS256","typ":"at+JWT"}"#)).\(b64(claims)).sig"
    }

    private static func mockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func ok(_ req: URLRequest, _ body: String) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }

    private static func status(_ req: URLRequest, _ code: Int) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: req.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, Data())
    }

    private static func formBody(_ req: URLRequest) -> [String: String] {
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
        var out: [String: String] = [:]
        for pair in String(decoding: data, as: UTF8.self).split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
            if kv.count == 2 { out[kv[0]] = kv[1] }
        }
        return out
    }

    func testJWTExpiryAndClientIDDecoding() {
        let exp = Date(timeIntervalSince1970: 1_800_000_000)
        let session = SoundCloudSession(oauthToken: Self.makeJWT(exp: exp, clientID: "abc"))
        XCTAssertEqual(session.accessTokenExpiry, exp)
        XCTAssertEqual(session.tokenClientID, "abc")
        XCTAssertNil(SoundCloudSession(oauthToken: "opaque_token").accessTokenExpiry)
    }

    func testExpiredTokenIsRefreshedBeforeRequest() async throws {
        let expired = Self.makeJWT(exp: Date().addingTimeInterval(-60))
        let fresh = Self.makeJWT(exp: Date().addingTimeInterval(86_400))
        var refreshCalls = 0
        MockURLProtocol.handler = { req in
            let url = req.url!.absoluteString
            if url == SoundCloudAPI.tokenURL.absoluteString {
                refreshCalls += 1
                let form = Self.formBody(req)
                XCTAssertEqual(form["grant_type"], "refresh_token")
                XCTAssertEqual(form["refresh_token"], "rt_old")
                XCTAssertEqual(form["client_id"], "jwt_cid")
                return Self.ok(req, #"{"access_token":"\#(fresh)","refresh_token":"rt_new","expires_in":86400}"#)
            }
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "OAuth \(fresh)")
            return Self.ok(req, #"{"id":1,"username":"u"}"#)
        }

        let persisted = TokenBox()
        let api = SoundCloudAPI(session: Self.mockSession())
        await api.setOnTokensRefreshed { a, r in persisted.set(a, r) }
        await api.configure(session: SoundCloudSession(oauthToken: expired, refreshToken: "rt_old", clientID: "cid"))

        _ = try await api.fetchCurrentUser()
        XCTAssertEqual(refreshCalls, 1)
        XCTAssertEqual(persisted.access, fresh)
        XCTAssertEqual(persisted.refresh, "rt_new")
    }

    func testUnauthorizedTriggersRefreshAndRetry() async throws {
        let validLooking = Self.makeJWT(exp: Date().addingTimeInterval(3_600))
        let fresh = Self.makeJWT(exp: Date().addingTimeInterval(86_400))
        MockURLProtocol.handler = { req in
            if req.url!.absoluteString == SoundCloudAPI.tokenURL.absoluteString {
                return Self.ok(req, #"{"access_token":"\#(fresh)"}"#)
            }
            if req.value(forHTTPHeaderField: "Authorization") == "OAuth \(fresh)" {
                return Self.ok(req, #"{"id":2,"username":"u"}"#)
            }
            return Self.status(req, 401)
        }
        let api = SoundCloudAPI(session: Self.mockSession())
        await api.configure(session: SoundCloudSession(oauthToken: validLooking, refreshToken: "rt", clientID: "cid"))
        let user = try await api.fetchCurrentUser()
        XCTAssertEqual(user.id, 2)
    }

    func testFollowUsesPOSTAndUnfollowUsesDELETE() async throws {
        let token = Self.makeJWT(exp: Date().addingTimeInterval(3_600))
        let methods = TokenBox()
        var seen: [String] = []
        MockURLProtocol.handler = { req in
            XCTAssertTrue(req.url!.path.hasSuffix("/me/followings/42"))
            seen.append(req.httpMethod ?? "?")
            methods.set(seen.joined(separator: ","), nil)
            // Only api-v2's verbs succeed.
            return Self.status(req, req.httpMethod == "POST" || req.httpMethod == "DELETE" ? 200 : 405)
        }
        let api = SoundCloudAPI(session: Self.mockSession())
        await api.configure(session: SoundCloudSession(oauthToken: token, refreshToken: "rt", clientID: "cid"))
        try await api.followUser(userID: 42)
        try await api.unfollowUser(userID: 42)
        XCTAssertEqual(methods.access, "POST,DELETE")
    }

    func testFollowFallsBackToPUTWhenPOSTNotAllowed() async throws {
        let token = Self.makeJWT(exp: Date().addingTimeInterval(3_600))
        let methods = TokenBox()
        var seen: [String] = []
        MockURLProtocol.handler = { req in
            seen.append(req.httpMethod ?? "?")
            methods.set(seen.joined(separator: ","), nil)
            return Self.status(req, req.httpMethod == "PUT" ? 200 : 405)
        }
        let api = SoundCloudAPI(session: Self.mockSession())
        await api.configure(session: SoundCloudSession(oauthToken: token, refreshToken: "rt", clientID: "cid"))
        try await api.followUser(userID: 42)
        XCTAssertEqual(methods.access, "POST,PUT")
    }

    func testRejectedRefreshTokenReportsSessionRejected() async {
        let expired = Self.makeJWT(exp: Date().addingTimeInterval(-60))
        MockURLProtocol.handler = { req in
            if req.url!.absoluteString == SoundCloudAPI.tokenURL.absoluteString {
                return Self.status(req, 400)
            }
            XCTFail("API should not be called with a dead session")
            return Self.status(req, 401)
        }
        let rejected = TokenBox()
        let api = SoundCloudAPI(session: Self.mockSession())
        await api.setOnSessionRejected { rejected.set("rejected", nil) }
        await api.configure(session: SoundCloudSession(oauthToken: expired, refreshToken: "dead", clientID: "cid"))
        do {
            _ = try await api.fetchCurrentUser()
            XCTFail("Expected unauthenticated")
        } catch {
            XCTAssertEqual(error as? SoundCloudAPIError, .unauthenticated)
        }
        XCTAssertEqual(rejected.access, "rejected")
    }
}

private final class TokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _access: String?
    private var _refresh: String?
    var access: String? { lock.withLock { _access } }
    var refresh: String? { lock.withLock { _refresh } }
    func set(_ a: String, _ r: String?) { lock.withLock { _access = a; _refresh = r } }
}

private final class MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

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
