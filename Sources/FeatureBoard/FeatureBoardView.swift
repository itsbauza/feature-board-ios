import SwiftUI
import WebKit

/// Presents the hosted board within the app. The provider calls YOUR authenticated
/// backend to obtain a short-lived board token. Never put a board server secret here.
@MainActor
public struct FeatureBoardView: View {
    private let url: URL
    private let allowLocalhostHTTP: Bool
    private let tokenProvider: @MainActor () async throws -> String
    private let support: (label: LocalizedStringKey, action: () -> Void)?
    private let appearance: FeatureBoardAppearance?
    private let onCanGoBackChange: ((Bool) -> Void)?
    @State private var isLoading = true
    @State private var failed = false
    /// Why the last session request failed; the board stays readable, since reading is public.
    @State private var signInFailure: (any Error)?
    @State private var retryID = UUID()

    /// - Parameter contactSupport: Offered whenever something fails, so people can still reach you:
    ///   on the failure screen when the board can't open, and on the notice when they can read but
    ///   not post (no subscription, sign-in unavailable).
    public init(
        url: URL,
        allowLocalhostHTTP: Bool = false,
        appearance: FeatureBoardAppearance? = nil,
        contactSupport: (label: LocalizedStringKey, action: () -> Void)? = nil,
        onCanGoBackChange: ((Bool) -> Void)? = nil,
        tokenProvider: @escaping @MainActor () async throws -> String
    ) {
        self.url = url
        self.allowLocalhostHTTP = allowLocalhostHTTP
        self.appearance = appearance
        self.onCanGoBackChange = onCanGoBackChange
        self.support = contactSupport
        self.tokenProvider = tokenProvider
    }

    /// For apps without a backend: members sign in with their App Store subscription, which the
    /// board verifies with Apple. Turn on "App Store subscriptions" in the board's dashboard first.
    /// - Parameter productIDs: Only these subscriptions are offered to the board; nil offers any.
    public init(
        url: URL,
        appStoreProductIDs productIDs: Set<String>? = nil,
        allowLocalhostHTTP: Bool = false,
        appearance: FeatureBoardAppearance? = nil,
        contactSupport: (label: LocalizedStringKey, action: () -> Void)? = nil,
        onCanGoBackChange: ((Bool) -> Void)? = nil
    ) {
        let sessions = AppStoreSessions(board: url, productIDs: productIDs)
        self.init(url: url, allowLocalhostHTTP: allowLocalhostHTTP, appearance: appearance, contactSupport: contactSupport,
                  onCanGoBackChange: onCanGoBackChange) {
            try await sessions.token()
        }
    }

    public var body: some View {
        ZStack {
            BoardWebView(
                url: url,
                allowLocalhostHTTP: allowLocalhostHTTP,
                appearanceJSON: appearance?.json(),
                tokenProvider: tokenProvider,
                onContactSupport: support?.action,
                onLoading: { isLoading = $0 },
                onFailure: { failed = true; isLoading = false },
                onCanGoBack: { onCanGoBackChange?($0) },
                onSignIn: { signInFailure = $0 }
            )
            .id(retryID)
            // A page that couldn't load shows nothing useful behind the failure screen.
            .opacity(failed ? 0 : 1)
            .safeAreaInset(edge: .bottom) {
                if let signInFailure, !failed { signInNotice(for: signInFailure) }
            }

            if isLoading && !failed {
                ProgressView("Loading feedback…")
                    .padding(24)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            if failed {
                VStack(spacing: 16) {
                    Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                    Text("Couldn't open feedback").font(.headline)
                    Text("Check your connection and account access, then try again.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    Button("Try again", action: retry)
                        .buttonStyle(.borderedProminent)
                    supportButton
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(appearance?.background ?? Color(uiColor: .systemBackground))
            }
        }
    }

    private func retry() {
        failed = false
        signInFailure = nil
        isLoading = true
        retryID = UUID()
    }

    @ViewBuilder private var supportButton: some View {
        if let support {
            Button(support.label, action: support.action)
                .accessibilityIdentifier("featureBoard.contactSupport")
        }
    }

    private func signInNotice(for error: any Error) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(Self.signInMessage(for: error))
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 20) {
                Button("Try again", action: retry)
                supportButton
            }
            .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("featureBoard.signInNotice")
    }

    private static func signInMessage(for error: any Error) -> LocalizedStringKey {
        switch error as? AppStoreSessions.Failure {
        case .noSubscription, .rejected(status: 403):
            "You can read requests. Posting and voting are for members with an active subscription."
        default:
            "You can read requests, but posting and voting aren't available right now."
        }
    }
}

/// The locked-down web view behind both the board and the support chat.
@MainActor
struct BoardWebView: UIViewRepresentable {
    let url: URL
    let allowLocalhostHTTP: Bool
    /// The app's colors, read by the page before it draws; nil keeps the board's own theme.
    let appearanceJSON: String?
    /// nil: the page never gets a session from the app (an anonymous support chat).
    let tokenProvider: (@MainActor () async throws -> String)?
    /// The board's "Contact us" link, shown only when the app passes `contactSupport`.
    let onContactSupport: (() -> Void)?
    let onLoading: (Bool) -> Void
    let onFailure: () -> Void
    /// Whether the board shows a page of its own to go back from (a request, the new-request form).
    let onCanGoBack: (Bool) -> Void
    /// nil once a session was handed to the board, otherwise why none could be fetched.
    let onSignIn: ((any Error)?) -> Void
    /// Added to `url` when it loads (the chat's `source`). Never credentials.
    var query: [URLQueryItem] = []
    /// Keeps the page's local storage between launches: an anonymous chat visitor finds their conversation again.
    var persistentStorage = false
    /// The page's own ✕, shown only when this is set (the chat presented as a sheet).
    var onClose: (() -> Void)? = nil
    /// The chat's notification offer: "ask" shows it, "off" asks for nothing (not even an email). nil: no offer.
    var notifications: String? = nil
    /// Whether this device gets the app's notifications ("on", "off", "not_asked"), for the team to see.
    var notificationStatus: String? = nil
    /// Runs when people tap "Turn on notifications"; the page hears back whether they allowed them.
    var onEnableNotifications: (@MainActor () async -> Bool)? = nil
    /// A chat card's "View offer" was tapped: the app shows the offer with this ID. nil: the page says to open the app.
    var onOpenOffer: (@MainActor (String) -> Void)? = nil
    /// The chat page's own token for an anonymous person (nil: none any more), to count their unseen messages.
    var onAnonymousToken: ((String?) -> Void)? = nil

    private var loadURL: URL {
        guard !query.isEmpty, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.queryItems = query
        return components.url ?? url
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = persistentStorage ? .default() : .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.add(context.coordinator, name: "featureBoard")
        if let appearanceJSON {
            // JSON of hex strings, numbers and booleans is a valid script literal; the page validates it again.
            configuration.userContentController.addUserScript(WKUserScript(
                source: "window.FeatureBoardAppearance = \(appearanceJSON);",
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        var capabilities: [String: Any] = [:]
        if onContactSupport != nil { capabilities["contactSupport"] = true }
        if onClose != nil { capabilities["close"] = true }
        if let notifications { capabilities["notifications"] = notifications }
        if let notificationStatus { capabilities["notificationStatus"] = notificationStatus }
        if onOpenOffer != nil { capabilities["offers"] = true }
        if !capabilities.isEmpty, let data = try? JSONSerialization.data(withJSONObject: capabilities, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            // JSON of booleans and fixed strings is a valid script literal.
            configuration.userContentController.addUserScript(WKUserScript(
                source: "window.FeatureBoardHostCapabilities = \(json);",
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        // With an appearance the page paints its own background (or none), so the app shows through.
        let background: UIColor = appearanceJSON == nil ? .systemBackground : .clear
        webView.backgroundColor = background
        webView.scrollView.backgroundColor = background
        webView.scrollView.keyboardDismissMode = .interactive
        context.coordinator.webView = webView
        // The board's own back button handles its pages; hosts hide theirs meanwhile, so there is one.
        context.coordinator.backObservation = webView.observe(\.canGoBack, options: [.initial, .new]) { [weak coordinator = context.coordinator] view, _ in
            let canGoBack = view.canGoBack
            Task { @MainActor in coordinator?.parent.onCanGoBack(canGoBack) }
        }
        if context.coordinator.isConfiguredURLSafe {
            webView.load(URLRequest(url: loadURL))
        } else {
            Task { @MainActor in onFailure() }
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Keep the provider current after the host app's state changes.
        context.coordinator.parent = self
        if context.coordinator.loadedURL != url {
            context.coordinator.invalidate()
            context.coordinator.loadedURL = url
            if context.coordinator.isConfiguredURLSafe {
                uiView.load(URLRequest(url: loadURL))
            } else {
                uiView.stopLoading()
                Task { @MainActor in onFailure() }
            }
        }
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.backObservation = nil
        coordinator.invalidate()
        uiView.stopLoading()
        uiView.navigationDelegate = nil
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: "featureBoard")
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: BoardWebView
        var loadedURL: URL
        weak var webView: WKWebView?
        var backObservation: NSKeyValueObservation?
        private var tokenTask: Task<Void, Never>?
        private var generation = UUID()

        init(parent: BoardWebView) {
            self.parent = parent
            self.loadedURL = parent.url
        }

        var isConfiguredURLSafe: Bool {
            guard let host = parent.url.host?.lowercased(),
                  parent.url.user == nil, parent.url.password == nil,
                  parent.url.query == nil, parent.url.fragment == nil else { return false }
            if parent.url.scheme?.lowercased() == "https" { return true }
            return parent.allowLocalhostHTTP && parent.url.scheme == "http"
                && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
        }

        private func matchesOrigin(_ url: URL?) -> Bool {
            guard isConfiguredURLSafe, let url,
                  url.user == nil, url.password == nil else { return false }
            func port(_ url: URL) -> Int { url.port ?? (url.scheme == "https" ? 443 : 80) }
            return url.scheme?.lowercased() == parent.url.scheme?.lowercased()
                && url.host?.lowercased() == parent.url.host?.lowercased()
                && port(url) == port(parent.url)
        }

        func invalidate() {
            generation = UUID()
            tokenTask?.cancel()
            tokenTask = nil
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "featureBoard", message.frameInfo.isMainFrame,
                  matchesOrigin(message.frameInfo.request.url), matchesOrigin(webView?.url),
                  let body = message.body as? [String: Any] else { return }
            if body["type"] as? String == "contactSupport" { parent.onContactSupport?(); return }
            if body["type"] as? String == "close" { parent.onClose?(); return }
            if body["type"] as? String == "anonymousToken" { parent.onAnonymousToken?(body["token"] as? String); return }
            if body["type"] as? String == "openOffer" {
                if let id = body["offerId"] as? String, Self.isOfferID(id) { parent.onOpenOffer?(id) }
                return
            }
            if body["type"] as? String == "enableNotifications", let enable = parent.onEnableNotifications {
                Task { @MainActor [weak self] in
                    let granted = await enable()
                    guard let self, let webView, matchesOrigin(webView.url) else { return }
                    _ = try? await webView.callAsyncJavaScript("window.FeatureBoard.setNotifications(granted);", arguments: ["granted": granted], contentWorld: .page)
                }
                return
            }
            guard body["type"] as? String == "tokenRequired", tokenTask == nil, let tokenProvider = parent.tokenProvider else { return }
            let currentGeneration = generation
            tokenTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer { if generation == currentGeneration { tokenTask = nil } }
                do {
                    let token = try await tokenProvider()
                    try Task.checkCancellation()
                    guard !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          token.count <= 8_192, !token.contains("\r"), !token.contains("\n") else {
                        throw URLError(.userAuthenticationRequired)
                    }
                    guard generation == currentGeneration, let webView, matchesOrigin(webView.url) else { return }
                    // Arguments are serialized by WebKit. The token is never interpolated into source.
                    webView.callAsyncJavaScript(
                        "window.FeatureBoard.setToken(token);",
                        arguments: ["token": token], in: nil, in: .page
                    ) { [weak self] result in
                        guard let self, generation == currentGeneration else { return }
                        if case .failure = result { parent.onFailure() } else { parent.onSignIn(nil) }
                    }
                } catch is CancellationError {
                    // A dismissed/reloaded board must not receive a stale account token.
                } catch {
                    // Reading is public, so the board stays; only posting needs the session.
                    if generation == currentGeneration { parent.onSignIn(error) }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            // A chat card's "Rate on the App Store" opens a new window to the App Store: the App Store app opens it instead.
            if action.targetFrame == nil, action.navigationType == .linkActivated, let url = action.request.url, Self.isAppStoreLink(url) {
                Self.openExternally(url)
                decisionHandler(.cancel)
                return
            }
            // New windows, subframes, external origins, and custom schemes cannot access the bridge.
            decisionHandler(action.targetFrame?.isMainFrame == true && matchesOrigin(action.request.url) ? .allow : .cancel)
        }

        /// The App Store's own pages only, so nothing else in a page can send people out of the app.
        static func isAppStoreLink(_ url: URL) -> Bool {
            url.scheme?.lowercased() == "https" && url.host?.lowercased() == "apps.apple.com" && url.user == nil && url.password == nil && url.port == nil
        }

        /// The IDs the dashboard accepts for offers.
        static func isOfferID(_ id: String) -> Bool {
            (1...64).contains(id.count) && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_.:-".unicodeScalars.contains($0)) }
        }

        /// Tests replace it.
        static var openExternally: @MainActor (URL) -> Void = { UIApplication.shared.open($0) }

        func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
            decisionHandler(response.isForMainFrame && matchesOrigin(response.response.url) ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            invalidate()
            parent.onLoading(true)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { parent.onLoading(false) }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failUnlessCancelled(error) }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failUnlessCancelled(error) }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            invalidate()
            parent.onFailure()
        }

        private func failUnlessCancelled(_ error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { parent.onFailure() }
        }
    }
}
