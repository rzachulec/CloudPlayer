import Observation
import OSLog
import SwiftUI
import UIKit
import WebKit

struct iOSAuthPopup: Identifiable {
    let id = UUID()
    let title: String
    let webView: WKWebView
}

@MainActor
@Observable
final class iOSLoginController: NSObject {
    private(set) var isCapturing = false
    private(set) var webView: WKWebView?
    var activePopup: iOSAuthPopup?

    private var cookieCheckWork: DispatchWorkItem?
    private var cookiePollTimer: Timer?
    private var capturedClientID = ""
    private var completed = false
    private var onAuthenticated: ((SoundCloudSession) -> Void)?
    private let logger = Logger(subsystem: "local.cloudplayer", category: "iOSLogin")

    func start(onAuthenticated: @escaping (SoundCloudSession) -> Void) {
        teardown()
        self.onAuthenticated = onAuthenticated
        self.completed = false
        self.isCapturing = false
        self.capturedClientID = ""

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true

        let ucc = config.userContentController
        ucc.add(WeakIOSLoginMessageHandler(self), name: "cpLogin")
        ucc.addUserScript(WKUserScript(
            source: Self.clientIDCaptureScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        #if DEBUG
        wv.isInspectable = true
        #endif

        config.websiteDataStore.httpCookieStore.add(self)
        self.webView = wv
        cookiePollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkSessionCookies() }
        }
        logger.info("Starting disposable iOS WebKit login")
        wv.load(URLRequest(url: URL(string: "https://soundcloud.com/signin")!))
    }

    func reload() {
        webView?.load(URLRequest(url: URL(string: "https://soundcloud.com/signin")!))
    }

    func teardown() {
        cookiePollTimer?.invalidate()
        cookiePollTimer = nil
        cookieCheckWork?.cancel()
        cookieCheckWork = nil
        activePopup = nil

        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.uiDelegate = nil
            wv.configuration.websiteDataStore.httpCookieStore.remove(self)
            wv.configuration.userContentController.removeScriptMessageHandler(forName: "cpLogin")
            wv.configuration.userContentController.removeAllUserScripts()
            wv.load(URLRequest(url: URL(string: "about:blank")!))
            wv.removeFromSuperview()
        }
        webView = nil
        isCapturing = false
    }

    private func scheduleCookieCheck() {
        guard !completed else { return }
        cookieCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in await self?.checkSessionCookies() }
        }
        cookieCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func checkSessionCookies() async {
        guard !completed, let store = webView?.configuration.websiteDataStore.httpCookieStore else { return }
        let cookies = await store.allCookies()
        let now = Date()
        let scCookies = cookies.filter {
            ($0.domain == "soundcloud.com" || $0.domain.hasSuffix(".soundcloud.com"))
                && !$0.value.isEmpty
                && ($0.expiresDate.map { $0 > now } ?? true)
        }
        guard let oauth = scCookies.first(where: { $0.name == "oauth_token" })?.value else {
            return
        }
        let refresh = scCookies.first(where: { $0.name == "oauth_refresh_token" })?.value
        completed = true
        isCapturing = true
        logger.info("Captured SoundCloud session cookies on iOS (hasRefresh=\(refresh != nil), hasClientID=\(!self.capturedClientID.isEmpty))")

        let session = SoundCloudSession(
            oauthToken: oauth,
            refreshToken: refresh,
            clientID: capturedClientID
        )
        let callback = onAuthenticated
        onAuthenticated = nil
        teardown()
        callback?(session)
    }

    private static let clientIDCaptureScript = """
    (function() {
        if (window.__cpIOSClientIDHooked) return;
        window.__cpIOSClientIDHooked = true;
        function reportClientID(url) {
            if (!url) return;
            try {
                var m = String(url).match(/[?&]client_id=([a-zA-Z0-9_-]{16,})/);
                if (m && m[1] && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.cpLogin) {
                    window.webkit.messageHandlers.cpLogin.postMessage({ clientId: m[1] });
                }
            } catch (e) {}
        }
        var origFetch = window.fetch;
        if (origFetch) {
            window.fetch = function(input) {
                reportClientID(typeof input === 'string' ? input : (input && input.url));
                return origFetch.apply(this, arguments);
            };
        }
        var origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, url) {
            reportClientID(url);
            return origOpen.apply(this, arguments);
        };
    })();
    """
}

extension iOSLoginController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any],
              let cid = dict["clientId"] as? String, !cid.isEmpty else { return }
        capturedClientID = cid
    }
}

extension iOSLoginController: WKHTTPCookieStoreObserver {
    nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        Task { @MainActor in
            self.scheduleCookieCheck()
        }
    }
}

extension iOSLoginController: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        scheduleCookieCheck()
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let url = navigationAction.request.url
        let host = url?.host?.lowercased() ?? ""

        if !host.isEmpty && !Self.isAuthHost(host) {
            if let url { UIApplication.shared.open(url) }
            return nil
        }

        let popup = WKWebView(frame: .zero, configuration: configuration)
        popup.uiDelegate = self
        activePopup = iOSAuthPopup(title: Self.providerTitle(host), webView: popup)
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if activePopup?.webView === webView {
            activePopup = nil
        }
    }

    private static func isAuthHost(_ host: String) -> Bool {
        let hosts = [
            "accounts.google.com",
            "appleid.apple.com",
            "facebook.com",
            "secure.soundcloud.com",
            "api-auth.soundcloud.com",
        ]
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func providerTitle(_ host: String) -> String {
        if host.contains("google") { return "Sign in with Google" }
        if host.contains("apple") { return "Sign in with Apple" }
        if host.contains("facebook") { return "Sign in with Facebook" }
        return "Sign in to SoundCloud"
    }
}

private final class WeakIOSLoginMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: iOSLoginController?
    init(_ target: iOSLoginController) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

private struct iOSWebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct iOSLoginView: View {
    let errorMessage: String?
    let onAuthenticated: (SoundCloudSession) -> Void

    @State private var login = iOSLoginController()

    var body: some View {
        NavigationStack {
            ZStack {
                if let webView = login.webView {
                    iOSWebViewHost(webView: webView)
                        .ignoresSafeArea(edges: .bottom)
                } else {
                    ProgressView("Loading SoundCloud…")
                }

                if login.isCapturing {
                    Color(.systemBackground).opacity(0.85)
                        .ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Signing in…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Sign in to SoundCloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        login.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
            .safeAreaInset(edge: .top) {
                if let errorMessage, !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .iOSGlassCapsule(interactive: false)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }
            }
            .sheet(item: $login.activePopup) { popup in
                NavigationStack {
                    iOSWebViewHost(webView: popup.webView)
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle(popup.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close") { login.activePopup = nil }
                            }
                        }
                }
            }
            .onAppear {
                login.start(onAuthenticated: onAuthenticated)
            }
            .onDisappear {
                login.teardown()
            }
        }
    }
}
