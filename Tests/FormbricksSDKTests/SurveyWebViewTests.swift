import WebKit
import XCTest

@testable import FormbricksSDK

/// The survey page: what it hands the renderer, what it reports back, and what it must never touch.
final class SurveyWebViewTests: XCTestCase {

    // MARK: - The app's cookies and web data (ENG-7678)

    /// The survey's WebView keeps its cookies and storage to itself, for as long as it lives.
    func testTheSurveyRunsInItsOwnNonPersistentDataStore() {
        let configuration = SurveyWebView.makeConfiguration(userContentController: WKUserContentController())
        XCTAssertFalse(configuration.websiteDataStore.isPersistent)
        XCTAssertNotIdentical(configuration.websiteDataStore, WKWebsiteDataStore.default())
    }

    /// The 2.3 SDK wiped the app's cookies and web data every time a survey showed. Showing one now
    /// leaves both alone.
    func testShowingASurveyDeletesNothingTheAppKeeps() throws {
        let cookie = try XCTUnwrap(
            HTTPCookie(properties: [
                .domain: "host-app.example", .path: "/", .name: "session", .value: "keep-me",
                .expires: Date().addingTimeInterval(3600),
            ]))
        HTTPCookieStorage.shared.setCookie(cookie)
        addTeardownBlock { HTTPCookieStorage.shared.deleteCookie(cookie) }

        let window = PassthroughWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let manager = PresentSurveyManager()
        manager.installPassthroughWindow(window, props: SurveyProps.sample())
        window.layoutIfNeeded()
        let webView = try XCTUnwrap(firstWebView(in: window))
        XCTAssertFalse(webView.configuration.websiteDataStore.isPersistent)

        // Give a removal that would run on the main queue the chance to run.
        let settled = expectation(description: "main queue drained")
        DispatchQueue.main.async { settled.fulfill() }
        wait(for: [settled], timeout: eventTimeout)
        manager.dismissView()

        XCTAssertTrue(
            HTTPCookieStorage.shared.cookies?.contains { $0.name == "session" && $0.value == "keep-me" } == true,
            "The app's cookie must survive a survey")
    }

    // MARK: - Props

    /// The renderer gets SDK Core's props unchanged, plus what an older renderer still reads.
    func testTheRendererGetsSdkCorePropsUnchanged() throws {
        let props = SurveyProps.sample()
        let html = try XCTUnwrap(FormbricksViewModel(props: props).htmlString)
        let payload = try XCTUnwrap(SurveyProps.payload(of: html))

        for key in props.keys where key != "appearance" {
            XCTAssertEqual(
                payload[key] as? NSObject, props[key] as? NSObject, "\(key) must reach the renderer unchanged")
        }
        XCTAssertEqual(payload["isWebEnvironment"] as? Bool, false)
        XCTAssertEqual(payload["environmentId"] as? String, "workspace-1")
        XCTAssertTrue(html.contains("https://example.com/js/surveys.umd.cjs"), "the renderer comes from appUrl")
    }

    /// Security regression guard (ENG-1813): the survey payload must be embedded in the WebView HTML as
    /// a base64 blob, never spliced raw into a JS template literal. Base64 output cannot contain
    /// backticks, `${...}`, or quotes, so survey content can no longer break out of the string literal
    /// and run as code.
    func testWebViewPayloadIsBase64EncodedNotRawTemplateLiteral() throws {
        let html = try XCTUnwrap(
            FormbricksViewModel(props: SurveyProps.sample(survey: ["id": "s", "headline": "`${alert(1)}` \"x\""]))
                .htmlString)

        XCTAssertFalse(
            html.contains("const json = `"),
            "Payload must not be spliced into a JS template literal (script-injection risk).")
        let blob = try XCTUnwrap(SurveyProps.base64Payload(of: html))
        XCTAssertFalse(blob.isEmpty)
        let base64Charset = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=")
        XCTAssertTrue(
            blob.unicodeScalars.allSatisfy { base64Charset.contains($0) },
            "Embedded payload must be pure base64 — no characters that could break out of the JS string.")
        XCTAssertNotNil(SurveyProps.payload(of: html), "Base64 payload must decode to valid JSON.")
    }

    /// Regression guard (ENG-1813): double quotes and angle brackets in survey content survive the
    /// base64 round-trip verbatim.
    func testWebViewPayloadPreservesQuotesAndAngleBrackets() throws {
        let headline = #"<p class="fb-editor-paragraph">Hi</p>"#
        let html = try XCTUnwrap(
            FormbricksViewModel(props: SurveyProps.sample(survey: ["id": "s", "headline": headline])).htmlString)
        let survey = try XCTUnwrap(SurveyProps.payload(of: html)?["survey"] as? [String: Any])
        XCTAssertEqual(survey["headline"] as? String, headline)
    }

    // MARK: - Page events

    /// Each page event becomes the shell's show event; response ids pass through when the renderer
    /// sends them.
    func testPageEventsAreReportedToTheShell() {
        var events: [SurveyShowEvent] = []
        let handler = JsMessageHandler(onEvent: { events.append($0) })
        let controller = WKUserContentController()
        for payload in [
            #"{"event":"onDisplayCreated"}"#,
            #"{"event":"onResponseCreated","responseId":"response-1"}"#,
            #"{"event":"onResponseCreated"}"#,
            #"{"event":"onFinished","responseId":"response-1"}"#,
            #"{"event":"onClose"}"#,
            #"{"event":"onSurveyLibraryLoadError"}"#,
            #"{"event":"onSurveyRendered"}"#,
        ] {
            handler.userContentController(controller, didReceive: FakeScriptMessage(payload: payload))
        }

        XCTAssertEqual(
            events,
            [
                .displayCreated, .responseCreated(responseId: "response-1"), .responseCreated(responseId: nil),
                .finished(responseId: "response-1"), .closed,
                .failed(reason: "the survey renderer failed to load or threw"), .rendered,
            ])
    }

    /// Props the page cannot be built from end the show as failed instead of leaving it open.
    func testAPageThatCannotBeBuiltReportsAFailure() {
        var props = SurveyProps.sample()
        props["appUrl"] = "not a url"
        var events: [SurveyShowEvent] = []
        let viewModel = FormbricksViewModel(props: props, onEvent: { events.append($0) })
        XCTAssertNil(viewModel.htmlString)
        XCTAssertEqual(events, [.failed(reason: "the survey page could not be built")])
    }

    /// A page that fails to load, or whose web process dies, ends the show; a cancelled navigation does not.
    func testAFailedPageLoadOrADeadWebProcessReportsAFailure() {
        var events: [SurveyShowEvent] = []
        let coordinator = SurveyWebView.Coordinator(onEvent: { events.append($0) })
        let webView = WKWebView()
        coordinator.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
        coordinator.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.notConnectedToInternet))
        coordinator.webView(webView, didFail: nil, withError: URLError(.timedOut))
        coordinator.webViewWebContentProcessDidTerminate(webView)
        XCTAssertEqual(
            events,
            [
                .failed(reason: "the survey page failed to load"), .failed(reason: "the survey page failed to load"),
                .failed(reason: "the survey page's web process stopped"),
            ])
    }

    /// The page passes the renderer's response id on, for SDK Core's `responseSubmitted` event.
    func testThePageForwardsResponseIds() throws {
        let html = try XCTUnwrap(FormbricksViewModel(props: SurveyProps.sample()).htmlString)
        XCTAssertTrue(html.contains("function onResponseCreated(responseId)"))
        XCTAssertTrue(html.contains("function onFinished(responseId)"))
        XCTAssertTrue(html.contains("onFinished,"), "onFinished must be handed to renderSurvey")
    }

    // MARK: - Security

    /// Security regression guard: the survey WebView must delegate TLS certificate validation to the OS
    /// and must never force-trust the server certificate.
    func testWebViewAuthChallengeUsesDefaultHandlingAndDoesNotForceTrust() {
        assertChallengeUsesDefaultHandling(authenticationMethod: NSURLAuthenticationMethodServerTrust)
    }

    /// Non-serverTrust challenges (HTTP Basic auth, client certificate) also fall through to OS default
    /// handling rather than being answered with a credential.
    func testWebViewAuthChallengeUsesDefaultHandlingForNonServerTrustChallenges() {
        assertChallengeUsesDefaultHandling(authenticationMethod: NSURLAuthenticationMethodHTTPBasic)
        assertChallengeUsesDefaultHandling(authenticationMethod: NSURLAuthenticationMethodClientCertificate)
    }

    /// Security regression guard (ENG-1812): only the in-memory survey document loads in-frame; every
    /// other navigation is cancelled and routed through the http/https allowlist.
    func testWebViewNavigationPolicyOnlyLoadsInMemoryDocumentInFrame() throws {
        XCTAssertTrue(JsMessageHandler.shouldAllowInWebViewNavigation(to: URL(string: "about:blank")))
        XCTAssertTrue(JsMessageHandler.shouldAllowInWebViewNavigation(to: nil))

        for external in [
            "https://formbricks.com", "http://example.com/x",
            "tel:+123456789", "sms:+1", "mailto:a@b.com", "facetime:a@b.com",
            "itms-apps://apple.com", "myapp://do-something",
        ] {
            XCTAssertFalse(
                JsMessageHandler.shouldAllowInWebViewNavigation(to: try XCTUnwrap(URL(string: external))),
                "\(external) must not load in the survey frame")
        }
    }

    /// Security regression guard (ENG-1812): external URLs coming from survey content must be restricted
    /// to web schemes.
    func testExternalURLSchemeAllowlist() throws {
        for allowed in ["https://formbricks.com", "http://example.com/path?q=1", "HTTPS://UPPER.example"] {
            XCTAssertTrue(
                JsMessageHandler.isAllowedExternalURL(try XCTUnwrap(URL(string: allowed))), "\(allowed) allowed")
        }
        for blocked in [
            "tel:+123456789", "sms:+123456789", "mailto:a@b.com",
            "facetime:a@b.com", "file:///etc/passwd", "javascript:alert(1)",
            "whatsapp://send?text=hi", "myapp://do-something",
        ] {
            XCTAssertFalse(
                JsMessageHandler.isAllowedExternalURL(try XCTUnwrap(URL(string: blocked))), "\(blocked) blocked")
        }
    }

    // MARK: - Helpers

    private func assertChallengeUsesDefaultHandling(
        authenticationMethod: String, file: StaticString = #filePath, line: UInt = #line
    ) {
        let coordinator = SurveyWebView.Coordinator()
        let protectionSpace = URLProtectionSpace(
            host: "example.com", port: 443, protocol: NSURLProtectionSpaceHTTPS, realm: nil,
            authenticationMethod: authenticationMethod)
        let challenge = URLAuthenticationChallenge(
            protectionSpace: protectionSpace, proposedCredential: nil, previousFailureCount: 0,
            failureResponse: nil, error: nil, sender: NoopChallengeSender())

        var capturedDisposition: URLSession.AuthChallengeDisposition?
        var capturedCredential: URLCredential?
        let handlerCalled = expectation(description: "completion handler called")
        coordinator.webView(WKWebView(), didReceive: challenge) { disposition, credential in
            capturedDisposition = disposition
            capturedCredential = credential
            handlerCalled.fulfill()
        }
        wait(for: [handlerCalled], timeout: eventTimeout)

        XCTAssertEqual(capturedDisposition, .performDefaultHandling, file: file, line: line)
        XCTAssertNil(capturedCredential, file: file, line: line)
    }

    private func firstWebView(in view: UIView) -> WKWebView? {
        (view as? WKWebView) ?? view.subviews.lazy.compactMap(firstWebView(in:)).first
    }
}

/// Minimal sender so a `URLAuthenticationChallenge` can be constructed in tests.
private final class NoopChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}
