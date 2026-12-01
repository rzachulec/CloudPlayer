import AppKit
import Darwin
import OSLog
import WebKit

/// PROTOTYPE: follows/unfollows an artist by driving soundcloud.com's own Follow button inside a
/// short-lived, off-screen `WKWebView`.
///
/// Why: api-v2 follow requests have to carry a request signature that only SoundCloud's web client
/// produces. Here their real app runs, signed in as the user, and their own code sends (and signs)
/// the request. We never compute or forge the signature ourselves.
///
/// Keeping the footprint small:
/// - The view is created on demand and torn down as soon as the follow request resolves (or times out),
///   so WebKit's WebContent process exits.
/// - A `WKContentRuleList` blocks images, media/HLS, fonts, stylesheets and ad/analytics hosts. Their
///   app JS, api-v2 XHRs and DataDome's script still load.
/// - The off-screen view is phone-sized (480×320) to keep layout and backing stores small.
///
/// Measured (Nov 2026): ~1.3–1.4 s per follow, WebContent peak ~320 MB, released on teardown; the app
/// itself grows <10 MB. Lockdown Mode got the peak to ~250 MB but SoundCloud then rejected the
/// follow with 403, so it is deliberately not used.
/// - It uses a non-persistent data store, with the Keychain `oauth_token` seeded as a cookie so their
///   app starts already authenticated.
@MainActor
final class FollowWebBridge: NSObject {
    enum BridgeError: LocalizedError {
        case missingProfileURL
        case signedOut
        case followButtonNotFound
        case challenged
        case requestFailed(Int)
        case timedOut
        case loadFailed(String)

        var errorDescription: String? {
            switch self {
            case .missingProfileURL: "No profile URL for this artist."
            case .signedOut: "soundcloud.com did not accept the session."
            case .followButtonNotFound: "Couldn't find the Follow button on the profile page."
            case .challenged: "SoundCloud asked for a bot check (captcha)."
            case .requestFailed(let code): "SoundCloud rejected the follow (HTTP \(code))."
            case .timedOut: "Timed out waiting for soundcloud.com."
            case .loadFailed(let msg): "Page load failed: \(msg)"
            }
        }
    }

    static let shared = FollowWebBridge()

    private let logger = Logger(subsystem: "local.cloudplayer", category: "FollowWebBridge")
    private var webView: WKWebView?
    private var hostWindow: NSWindow?
    private var pending: CheckedContinuation<Void, Error>?
    private var targetUserID = 0
    private var wantFollow = true
    private var clickTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var startedAt = Date()
    /// Serialises calls: at most one webview at a time.
    private var queueTail: Task<Void, Never>?

    /// Bump the version suffix whenever `ruleListJSON` changes so the compiled list gets recompiled.
    private static let ruleListID = "cp-follow-bridge-rules-v2"
    private static let timeout: Duration = .seconds(30)

    func setFollowing(_ follow: Bool, userID: Int, profileURL: URL?, oauthToken: String) async throws {
        guard let profileURL else { throw BridgeError.missingProfileURL }
        let previous = queueTail
        let job = Task { @MainActor [weak self] () throws -> Void in
            await previous?.value
            guard let self else { return }
            try await self.run(follow: follow, userID: userID, profileURL: profileURL, oauthToken: oauthToken)
        }
        queueTail = Task { _ = try? await job.value }
        try await job.value
    }

    // MARK: - Lifecycle

    private func run(follow: Bool, userID: Int, profileURL: URL, oauthToken: String) async throws {
        startedAt = Date()
        targetUserID = userID
        wantFollow = follow
        let appBefore = Self.ownFootprint()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        config.mediaTypesRequiringUserActionForPlayback = .all
        if let rules = await Self.ruleList(id: Self.ruleListID, json: Self.ruleListJSON) {
            config.userContentController.add(rules)
        } else {
            logger.error("Content rule list unavailable; loading unfiltered")
        }
        config.userContentController.add(WeakFollowMessageHandler(self), name: "cpFollow")
        config.userContentController.addUserScript(WKUserScript(
            source: Self.observerScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        ))

        // Seed the session so their app starts signed in (the login sheet only keeps oauth_token in the Keychain).
        if let cookie = HTTPCookie(properties: [
            .domain: ".soundcloud.com",
            .path: "/",
            .name: "oauth_token",
            .value: oauthToken,
            .secure: "TRUE",
            .expires: Date().addingTimeInterval(3600),
        ]) {
            await config.websiteDataStore.httpCookieStore.setCookie(cookie)
        }
        // Come back as the same device, like a browser does: a fresh DataDome identity on every follow
        // looks like a new, unknown client each time and starts getting 403s after a few follows.
        if let dd = Self.savedDataDomeCookie() {
            await config.websiteDataStore.httpCookieStore.setCookie(dd)
            logger.notice("Reusing saved DataDome cookie")
        }

        // Off-screen host window: a view outside any window is treated as hidden and throttled harder.
        // 480×320 instead of a desktop-size view saved ~54 MB peak in testing; the button is still found.
        let frame = NSRect(x: -20_000, y: -20_000, width: 480, height: 320)
        let wv = WKWebView(frame: NSRect(origin: .zero, size: frame.size), configuration: config)
        wv.navigationDelegate = self
        #if DEBUG
        wv.isInspectable = true
        #endif
        let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.ignoresMouseEvents = true
        win.hasShadow = false
        win.isExcludedFromWindowsMenu = true
        win.collectionBehavior = [.transient, .ignoresCycle]
        win.contentView = wv
        win.orderBack(nil)
        webView = wv
        hostWindow = win

        logger.notice("Bridge start: \(follow ? "follow" : "unfollow", privacy: .public) user=\(userID) url=\(profileURL.absoluteString, privacy: .public)")

        let result: Result<Void, Error>
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                pending = cont
                timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.timeout)
                    guard !Task.isCancelled else { return }
                    self?.finish(.failure(BridgeError.timedOut))
                }
                wv.load(URLRequest(url: profileURL))
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await saveDataDomeCookie(from: config.websiteDataStore.httpCookieStore)
        teardown(appBefore: appBefore)
        try result.get()
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let cont = pending else { return }
        pending = nil
        timeoutTask?.cancel()
        clickTask?.cancel()
        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
        switch result {
        case .success:
            logger.notice("Bridge done in \(ms) ms")
        case .failure(let error):
            logger.error("Bridge failed after \(ms) ms: \(error.localizedDescription, privacy: .public)")
        }
        cont.resume(with: result)
    }

    private func teardown(appBefore: UInt64) {
        if let wv = webView {
            logMemory(webView: wv, appBefore: appBefore)
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "cpFollow")
            wv.configuration.userContentController.removeAllUserScripts()
            wv.configuration.userContentController.removeAllContentRuleLists()
            wv.load(URLRequest(url: URL(string: "about:blank")!))
            wv.removeFromSuperview()
        }
        hostWindow?.contentView = nil
        hostWindow?.close()
        hostWindow = nil
        webView = nil
        clickTask = nil
        timeoutTask = nil
    }

    // MARK: - Driving the page

    /// Waits for their app to render the profile header, then clicks Follow if its state differs.
    private func driveFollowButton() {
        guard clickTask == nil, let wv = webView else { return }
        clickTask = Task { @MainActor [weak self, weak wv] in
            guard let self, let wv else { return }
            do {
                let raw = try await wv.callAsyncJavaScript(
                    Self.clickScript,
                    arguments: ["want": self.wantFollow],
                    in: nil,
                    contentWorld: .defaultClient
                )
                let outcome = raw as? String ?? "unknown"
                self.logger.notice("Click script: \(outcome, privacy: .public)")
                switch outcome {
                case "clicked": break // wait for the observed api-v2 response
                case "already": self.finish(.success(()))
                case "signedOut": self.finish(.failure(BridgeError.signedOut))
                case "challenged": self.finish(.failure(BridgeError.challenged))
                default: self.finish(.failure(BridgeError.followButtonNotFound))
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.finish(.failure(BridgeError.loadFailed(error.localizedDescription)))
            }
        }
    }

    fileprivate func handle(_ body: Any) {
        guard let dict = body as? [String: Any], let status = dict["status"] as? Int else { return }
        let method = (dict["method"] as? String ?? "").uppercased()
        let path = dict["path"] as? String ?? ""
        logger.notice("Observed \(method, privacy: .public) \(path, privacy: .public) → \(status)")
        if let errBody = dict["body"] as? String, !errBody.isEmpty {
            logger.notice("  response body: \(errBody, privacy: .public)")
        }
        guard path.hasSuffix("/followings/\(targetUserID)") else { return }
        let matchesIntent = wantFollow ? (method == "POST" || method == "PUT") : method == "DELETE"
        guard matchesIntent else { return }
        if (200...299).contains(status) {
            finish(.success(()))
        } else {
            finish(.failure(BridgeError.requestFailed(status)))
        }
    }

    // MARK: - DataDome cookie

    /// Only DataDome's device cookie is kept between runs (never the session, which lives in the Keychain).
    private static let dataDomeDefaultsKey = "cp.followBridge.datadomeCookie"

    private static func savedDataDomeCookie() -> HTTPCookie? {
        guard let saved = UserDefaults.standard.dictionary(forKey: dataDomeDefaultsKey),
              let value = saved["value"] as? String, !value.isEmpty,
              let domain = saved["domain"] as? String else { return nil }
        let expires = (saved["expires"] as? Date) ?? Date().addingTimeInterval(86_400)
        guard expires > Date() else { return nil }
        return HTTPCookie(properties: [
            .name: "datadome",
            .value: value,
            .domain: domain,
            .path: (saved["path"] as? String) ?? "/",
            .secure: "TRUE",
            .expires: expires,
        ])
    }

    private func saveDataDomeCookie(from store: WKHTTPCookieStore) async {
        let cookies = await store.allCookies()
        guard let dd = cookies.first(where: {
            $0.name == "datadome" && ($0.domain == "soundcloud.com" || $0.domain.hasSuffix(".soundcloud.com"))
        }), !dd.value.isEmpty else { return }
        var saved: [String: Any] = ["value": dd.value, "domain": dd.domain, "path": dd.path]
        if let exp = dd.expiresDate { saved["expires"] = exp }
        UserDefaults.standard.set(saved, forKey: Self.dataDomeDefaultsKey)
    }

    /// Call on sign-out so the next account doesn't inherit this device cookie.
    static func forgetDeviceCookie() {
        UserDefaults.standard.removeObject(forKey: dataDomeDefaultsKey)
    }

    // MARK: - Measurement

    /// Logs peak memory for the WebContent process (DEBUG only; uses a private KVC key for the pid)
    /// plus how much the app's own footprint grew. The shared Networking process isn't included.
    private func logMemory(webView: WKWebView, appBefore: UInt64) {
        let appNow = Self.ownFootprint()
        let appDelta = Int64(appNow) - Int64(appBefore)
        #if DEBUG
        if let pid = (webView.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 {
            var info = rusage_info_v4()
            let rc = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
                }
            }
            if rc == 0 {
                logger.notice("""
                Memory: WebContent pid=\(pid) now=\(Self.mb(info.ri_phys_footprint), privacy: .public) \
                peak=\(Self.mb(info.ri_lifetime_max_phys_footprint), privacy: .public); \
                app Δ=\(Self.mb(UInt64(max(appDelta, 0))), privacy: .public)
                """)
                return
            }
        }
        #endif
        logger.notice("Memory: app Δ=\(Self.mb(UInt64(max(appDelta, 0))), privacy: .public) (WebContent not sampled)")
    }

    private static func ownFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static func mb(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }

    // MARK: - Content blocking

    private static func ruleList(id: String, json: String) async -> WKContentRuleList? {
        guard let store = WKContentRuleListStore.default() else { return nil }
        if let existing = try? await store.contentRuleList(forIdentifier: id) {
            return existing
        }
        do {
            return try await store.compileContentRuleList(forIdentifier: id, encodedContentRuleList: json)
        } catch {
            Logger(subsystem: "local.cloudplayer", category: "FollowWebBridge")
                .error("Rule list compile failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// WebKit's rule regexes have no `|`, so each host gets its own rule.
    /// Deliberately NOT blocked: soundcloud.com / a-v2.sndcdn.com app JS, api-v2, and DataDome
    /// (*.datadome.co, captcha-delivery.com). Blocking those either stops their app from booting or looks like a bot.
    static let ruleListJSON: String = {
        var rules: [[String: Any]] = [
            ["trigger": ["url-filter": ".*", "resource-type": ["image", "media", "font", "style-sheet"]],
             "action": ["type": "block"]],
        ]
        let blockedHosts = [
            // audio / HLS / waveform
            "cf-hls-media\\.sndcdn\\.com", "cf-hls-opus-media\\.sndcdn\\.com", "cf-media\\.sndcdn\\.com",
            "wave\\.sndcdn\\.com", "wis\\.sndcdn\\.com", "media-streaming\\.soundcloud\\.cloud",
            // ads / analytics / telemetry
            "google-analytics\\.com", "googletagmanager\\.com", "doubleclick\\.net",
            "googlesyndication\\.com", "googleadservices\\.com",
            "scorecardresearch\\.com", "quantserve\\.com", "quantcount\\.com",
            "connect\\.facebook\\.net", "amazon-adsystem\\.com", "adnxs\\.com",
            "adsrvr\\.org", "criteo\\.com", "criteo\\.net", "pubmatic\\.com",
            "rubiconproject\\.com", "moatads\\.com", "sentry\\.io", "nr-data\\.net",
            "branch\\.io", "app\\.link", "hotjar\\.com",
        ]
        for host in blockedHosts {
            rules.append([
                "trigger": ["url-filter": "^https?://([^/]*\\.)?\(host)"],
                "action": ["type": "block"],
            ])
        }
        let data = (try? JSONSerialization.data(withJSONObject: rules)) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }()

    // MARK: - Scripts

    /// Page world, document start: reports the status of follow-related api-v2 calls their app makes.
    /// Read-only: it wraps fetch/XHR to watch for `/followings/` responses and never changes requests.
    private static let observerScript = """
    (() => {
      if (window.__cpFollowObs) return;
      window.__cpFollowObs = true;
      const post = (m) => { try { window.webkit.messageHandlers.cpFollow.postMessage(m); } catch (e) {} };
      const watch = (method, url, status, body) => {
        try {
          const u = new URL(url, location.href);
          if (u.hostname !== 'api-v2.soundcloud.com' || u.pathname.indexOf('/followings/') < 0) return;
          const m = { method: String(method || 'GET'), path: u.pathname, status: status | 0 };
          if ((status < 200 || status > 299) && typeof body === 'string') m.body = body.slice(0, 400);
          post(m);
        } catch (e) {}
      };
      const origFetch = window.fetch;
      window.fetch = function (input, init) {
        const url = typeof input === 'string' ? input : (input && input.url) || '';
        const method = (init && init.method) || (input && input.method) || 'GET';
        return origFetch.apply(this, arguments).then((r) => {
          if (r.ok) { watch(method, url, r.status); return r; }
          r.clone().text().then((t) => watch(method, url, r.status, t), () => watch(method, url, r.status));
          return r;
        });
      };
      const origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, url) {
        this.addEventListener('loadend', () => {
          let t;
          try { if (this.responseType === '' || this.responseType === 'text') t = this.responseText; } catch (e) {}
          watch(method, url, this.status, t);
        });
        return origOpen.apply(this, arguments);
      };
    })();
    """

    /// Isolated world: waits for the profile header's Follow button and clicks it if its state differs.
    /// Returns "clicked" | "already" | "signedOut" | "challenged" | "notFound".
    private static let clickScript = """
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
    const isFollowing = (b) => b.classList.contains('sc-button-selected')
      || /following/i.test(b.getAttribute('title') || '')
      || /following/i.test(b.getAttribute('aria-label') || '');
    const find = () => {
      const scoped = document.querySelector(
        '.userInfoBar__buttons button.sc-button-follow, .profileHeader button.sc-button-follow, .userInfoBar button.sc-button-follow'
      );
      return scoped || null;
    };
    for (let i = 0; i < 80; i++) {
      if (document.querySelector('iframe[src*="captcha-delivery.com"]')) return 'challenged';
      const b = find();
      if (b) {
        if (isFollowing(b) === want) return 'already';
        b.click();
        return 'clicked';
      }
      if (i > 20 && document.querySelector('.header__loginMenu button.loginButton, button.loginButton')
          && !document.querySelector('.header__userNav')) return 'signedOut';
      await sleep(250);
    }
    return 'notFound';
    """
}

// MARK: - WKNavigationDelegate

extension FollowWebBridge: WKNavigationDelegate {
    /// Start polling for the button as soon as the document arrives; the click script waits for it to render.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
        logger.notice("Page committed in \(ms) ms")
        driveFollowButton()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
        logger.notice("Page loaded in \(ms) ms")
        driveFollowButton() // no-op if already polling
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        finish(.failure(BridgeError.loadFailed(error.localizedDescription)))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        finish(.failure(BridgeError.loadFailed(error.localizedDescription)))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        finish(.failure(BridgeError.loadFailed("WebContent process terminated")))
    }
}

private final class WeakFollowMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: FollowWebBridge?
    init(_ target: FollowWebBridge) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated { target?.handle(message.body) }
    }
}
