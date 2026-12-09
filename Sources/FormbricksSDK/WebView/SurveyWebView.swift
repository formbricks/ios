import JavaScriptCore
import SafariServices
import SwiftUI
@preconcurrency import WebKit

/// SwiftUI wrapper for the WKWebView to display a survey.
struct SurveyWebView: UIViewRepresentable {
    let htmlString: String
    /// What the survey opened with (`light` / `dark`), so the first change is only sent when it differs.
    var initialAppearance: String = "light"
    /// Where `.system` reads the app's theme — see `FormbricksViewModel.traitSource`.
    weak var traitSource: UITraitEnvironment?
    /// Only set for a no-overlay survey — see `FormbricksView`.
    var layoutRelay: SurveyLayoutRelay?
    var onEvent: (SurveyShowEvent) -> Void = { _ in
        // No-op by default.
    }

    /// Assemble the WKWebView with the necessary configuration.
    public func makeUIView(context: Context) -> WKWebView {
        // Add javascript message handlers
        let userContentController = WKUserContentController()
        userContentController.add(LoggingMessageHandler(), name: "logging")
        let coordinator = context.coordinator
        userContentController.add(
            JsMessageHandler(
                layoutRelay: layoutRelay, onEvent: onEvent,
                onSurveyRendered: { [weak coordinator] in coordinator?.surveyDidRender() }), name: "jsMessage")
        userContentController.addUserScript(
            WKUserScript(source: overrideConsole, injectionTime: .atDocumentStart, forMainFrameOnly: true))

        let webViewConfig = Self.makeConfiguration(userContentController: userContentController)

        let webView = SurveyWKWebView(frame: .zero, configuration: webViewConfig)
        webView.configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        webView.isOpaque = false
        webView.backgroundColor = UIColor.clear
        // Web Inspector is a debugging aid only; never expose the survey WebView
        // to inspection in release builds (avoids leaking payload/responses and
        // allowing DOM/JS tampering on production devices).
        #if DEBUG
            if #available(iOS 16.4, *) {
                webView.isInspectable = true
            }
        #endif
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.attach(to: webView, appliedAppearance: initialAppearance, traitSource: traitSource)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // SwiftUI calls this on every update, and loading again restarts the survey and loses the
        // respondent's answers. Load once per document.
        guard context.coordinator.loadedHTML != htmlString else { return }
        context.coordinator.loadedHTML = htmlString
        webView.loadHTMLString(htmlString, baseURL: nil)
    }

    func makeCoordinator() -> Coordinator {
        return Coordinator(onEvent: onEvent)
    }

    /// Called automatically by SwiftUI when the view is torn down.
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        let userContentController = uiView.configuration.userContentController
        userContentController.removeScriptMessageHandler(forName: "logging")
        userContentController.removeScriptMessageHandler(forName: "jsMessage")

        coordinator.detach()
        uiView.navigationDelegate = nil
        uiView.uiDelegate = nil
        Formbricks.logger?.debug("SurveyWebView: Dismantled")
    }

    /// The survey's own configuration. Its data store is non-persistent: the survey's cookies and
    /// storage live only as long as the WebView, and nothing the host app keeps in its own cookies or
    /// web data is read or deleted (the 2.3 SDK wiped both on every survey; ENG-7678).
    static func makeConfiguration(userContentController: WKUserContentController) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = userContentController
        configuration.websiteDataStore = .nonPersistent()
        // Full-size iPads would otherwise load the survey in desktop-class mode, where WebKit ignores
        // the page's `-webkit-text-size-adjust` and the text stops following Dynamic Type
        // (see `SurveyTextScale`). iPhones and the iPad mini are in mobile mode already.
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile
        return configuration
    }
}

extension SurveyWebView {
    class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate {
        var loadedHTML: String?
        private weak var webView: SurveyWKWebView?
        private var appliedAppearance = "light"
        /// Until the survey has rendered there is no `formbricksSurveys.setAppearance` to call;
        /// changes wait, and `surveyDidRender` sends the latest one.
        private var surveyRendered = false
        private weak var traitSource: UITraitEnvironment?
        private var observers: [NSObjectProtocol] = []
        private var stopObservingTraitSource: (() -> Void)?
        private let onEvent: (SurveyShowEvent) -> Void

        init(
            onEvent: @escaping (SurveyShowEvent) -> Void = { _ in
                // No-op by default.
            }
        ) {
            self.onEvent = onEvent
        }

        /// Follows `Formbricks.setAppearance` and, for `system`, the app's theme. Every listener
        /// lives exactly as long as the WebView: `detach` runs when the survey is dismantled.
        func attach(to webView: SurveyWKWebView, appliedAppearance: String, traitSource: UITraitEnvironment? = nil) {
            self.webView = webView
            self.appliedAppearance = appliedAppearance
            self.traitSource = traitSource
            webView.onTraitChange = { [weak self] in self?.syncAppearance() }
            observers = [AppearanceState.didChange, UIScene.willEnterForegroundNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.syncAppearance()
                }
            }
            // A no-overlay survey sits in its own window, which does not inherit the host window's
            // `overrideUserInterfaceStyle`, so the WebView's trait changes miss the app's theme.
            // iOS 16 has no API for this; the foreground observer above re-syncs there instead.
            if #available(iOS 17.0, *), let observable = traitSource as? UITraitChangeObservable {
                let registration = observable.registerForTraitChanges([UITraitUserInterfaceStyle.self]) {
                    [weak self] (_: UITraitEnvironment, _: UITraitCollection) in self?.syncAppearance()
                }
                stopObservingTraitSource = { [weak traitSource] in
                    (traitSource as? UITraitChangeObservable)?.unregisterForTraitChanges(registration)
                }
            }
        }

        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            stopObservingTraitSource?()
            stopObservingTraitSource = nil
            webView?.onTraitChange = nil
        }

        /// Sends the resolved value into the open survey, only when it actually changed.
        func syncAppearance() {
            guard surveyRendered, let webView else { return }  // hold until the renderer exists
            let resolved = AppearanceState.resolved(traits: traitSource?.traitCollection ?? webView.traitCollection)
            guard resolved != appliedAppearance else { return }
            appliedAppearance = resolved
            webView.evaluateJavaScript(AppearanceState.switchScript(for: resolved), completionHandler: nil)
        }

        func surveyDidRender() {
            surveyRendered = true
            syncAppearance()  // sends only if the value changed while loading
        }

        // A page that never loads, or whose process dies, would otherwise leave the show open.
        func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) {
            pageFailedToLoad(error)
        }

        func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
            pageFailedToLoad(error)
        }

        func webViewWebContentProcessDidTerminate(_: WKWebView) {
            onEvent(.failed(reason: "the survey page's web process stopped"))
        }

        private func pageFailedToLoad(_ error: Error) {
            // A navigation this delegate cancelled (an external link) is not the survey failing; 102 is
            // WebKit's "frame load interrupted by policy change". The render timer still backs both.
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102) {
                return
            }
            Formbricks.logger?.error("The survey page failed to load: \(error.localizedDescription)")
            onEvent(.failed(reason: "the survey page failed to load"))
        }

        // webView function handles Javascipt alert
        func webView(
            _: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
            initiatedByFrame _: WKFrameInfo, completionHandler: @escaping () -> Void
        ) {
            let alertController = UIAlertController(title: "", message: message, preferredStyle: .alert)
            alertController.addAction(
                UIAlertAction(title: "OK", style: .default) { _ in
                    // This closure is intentionally empty since we only need a simple OK button
                    // to dismiss the alert. The alert dismissal is handled automatically by the
                    // system when the button is tapped.
                })
            UIApplication.safeKeyWindow?.rootViewController?.presentedViewController?.present(
                alertController, animated: true)
            completionHandler()
        }

        func webView(
            _: WKWebView, didReceive _: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            // Let the OS perform standard certificate-chain validation. Never force-trust
            // arbitrary certificates, as that would disable TLS validation and expose the
            // survey WebView traffic to man-in-the-middle interception.
            completionHandler(.performDefaultHandling, nil)
        }

        func webView(
            _: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            let url = navigationAction.request.url
            // The survey is an in-memory document (loaded via loadHTMLString) rendered by the
            // JS library; it never legitimately navigates its own frame. Allow that base
            // document, and treat any other navigation — a link tap, window.location, meta
            // refresh or form submit from survey markup — as an attempt to leave the survey.
            // Route those through the same http/https allowlist as the JS bridge so a
            // `<a href="tel:...">` (etc.) can't reach WKWebView's native scheme handling and
            // trigger unexpected native actions.
            if JsMessageHandler.shouldAllowInWebViewNavigation(to: url) {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if let url {
                    JsMessageHandler.openExternalURL(url)
                }
            }
        }
    }
}

// MARK: - Javascript --> Native message handler -
/// Handle messages coming from the Javascript in the WebView.
final class JsMessageHandler: NSObject, WKScriptMessageHandler {

    /// Where card rects go. Nil for an overlaid survey, whose backdrop blocks the host app anyway.
    private let layoutRelay: SurveyLayoutRelay?
    private let onEvent: (SurveyShowEvent) -> Void
    private let onSurveyRendered: (() -> Void)?

    init(
        layoutRelay: SurveyLayoutRelay? = nil,
        onEvent: @escaping (SurveyShowEvent) -> Void = { _ in
            // No-op by default.
        },
        onSurveyRendered: (() -> Void)? = nil
    ) {
        self.layoutRelay = layoutRelay
        self.onEvent = onEvent
        self.onSurveyRendered = onSurveyRendered
    }

    /// Whether an external URL from survey content is safe to hand to the OS.
    /// Only web links are allowed; other schemes (tel, sms, custom app deep links,
    /// etc.) are refused so survey content cannot trigger unexpected native actions.
    static func isAllowedExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Whether a WebView navigation to `url` may proceed in-place. Only the in-memory
    /// survey document (`about:blank`, i.e. loaded with a nil base URL) loads in-frame;
    /// every other navigation is handled as an external link (see `openExternalURL`).
    static func shouldAllowInWebViewNavigation(to url: URL?) -> Bool {
        guard let scheme = url?.scheme?.lowercased() else { return true }
        return scheme == "about"
    }

    /// Opens an external URL through the http/https allowlist, or blocks and logs it.
    /// Shared by the JS bridge (`onOpenExternalURL`) and the navigation delegate so the
    /// scheme allowlist is enforced on both paths.
    static func openExternalURL(_ url: URL) {
        guard isAllowedExternalURL(url) else {
            Formbricks.logger?.warning("Blocked external URL with disallowed scheme: \(url.scheme ?? "nil")")
            return
        }
        UIApplication.shared.open(url)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        Formbricks.logger?.debug(message.body)

        if let body = message.body as? String, let data = body.data(using: .utf8),
            let obj = try? JSONDecoder().decode(JsMessageData.self, from: data)
        {
            handle(obj, data: data, body: body)
        } else {
            let error = FormbricksSDKError(type: .invalidJavascriptMessage)
            Formbricks.logger?.error("\(error.message): \(message.body)")
        }
    }

    /// `data` is the raw payload, for events that carry more than their name.
    private func handle(_ message: JsMessageData, data: Data, body: String) {
        switch message.event {
        case .onResponseCreated:
            onEvent(.responseCreated(responseId: message.responseId))

        case .onDisplayCreated:
            onEvent(.displayCreated)

        /// The survey is completed and the finished response has been accepted by the backend. The
        /// survey window is still closed by `onClose`.
        case .onFinished:
            onEvent(.finished(responseId: message.responseId))

        /// The user closed the survey with the close button.
        case .onClose:
            onEvent(.closed)

        /// The survey wants to open an external link in the default browser.
        case .onOpenExternalURL:
            if let message = try? JSONDecoder().decode(OpenExternalUrlMessage.self, from: data),
                let url = URL(string: message.onOpenExternalURLParams.url)
            {
                JsMessageHandler.openExternalURL(url)
            }

        /// The renderer failed to load, or threw while rendering.
        case .onSurveyLibraryLoadError:
            onEvent(.failed(reason: "the survey renderer failed to load or threw"))

        /// renderSurvey returned: appearance changes held back while loading can now be sent, and the
        /// shell stops its render timer.
        case .onSurveyRendered:
            onSurveyRendered?()
            onEvent(.rendered)

        /// Happens whenever the survey card moves or resizes, and once more with no rect when it
        /// leaves the screen. Only a no-overlay survey acts on it; see `SurveyTouchRegion`.
        case .onCardRectChange:
            // A payload that does not decode says nothing about where the card is. Passing it on
            // as `nil` would read as "the card left the screen" and make the visible card
            // untappable, so it is logged and the current region kept.
            guard let cardRectMessage = try? JSONDecoder().decode(CardRectMessage.self, from: data) else {
                Formbricks.logger?.error("Ignoring an onCardRectChange payload that does not decode: \(body)")
                return
            }
            layoutRelay?.onCardRectChange?(cardRectMessage.rect)
        }
    }
}

// MARK: - Handle Javascript console.log -
/// Handle and send console.log messages from the Javascript to the local logger.
final class LoggingMessageHandler: NSObject, WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        Formbricks.logger?.debug(message.body)
    }
}

extension SurveyWebView {
    // https://stackoverflow.com/a/61489361
    fileprivate var overrideConsole: String {
        return
            """
                function log(emoji, type, args) {
                  window.webkit.messageHandlers.logging.postMessage(
                    `${emoji} JS ${type}: ${Object.values(args)
                      .map(v => typeof(v) === "undefined" ? "undefined" : typeof(v) === "object" ? JSON.stringify(v) : v.toString())
                      .map(v => v.substring(0, 3000)) // Limit msg to 3000 chars
                      .join(", ")}`
                  )
                }

                let originalLog = console.log
                let originalWarn = console.warn
                let originalError = console.error
                let originalDebug = console.debug

                console.log = function() { log("📗", "log", arguments); originalLog.apply(null, arguments) }
                console.warn = function() { log("📙", "warning", arguments); originalWarn.apply(null, arguments) }
                console.error = function() { log("📕", "error", arguments); originalError.apply(null, arguments) }
                console.debug = function() { log("📘", "debug", arguments); originalDebug.apply(null, arguments) }

                window.addEventListener("error", function(e) {
                    window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onSurveyLibraryLoadError" }));
                    log("💥", "Uncaught", [`${e.message} at ${e.filename}:${e.lineno}:${e.colno}`])
                })
            """
    }
}

/// A `WKWebView` that reports changes of the app's theme, which is how `system` appearance stays live.
final class SurveyWKWebView: WKWebView {
    var onTraitChange: (() -> Void)?

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            onTraitChange?()
        }
    }
}
