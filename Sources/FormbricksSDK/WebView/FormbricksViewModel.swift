import SwiftUI

/// A view model for the Formbricks WebView.
/// It generates the HTML string with the necessary data to render the survey.
final class FormbricksViewModel: ObservableObject {
    @Published var htmlString: String?

    /// The appearance the survey opened with, `light` or `dark`. The HTML is built once and never
    /// rebuilt (a new `htmlString` reloads the WebView and loses the answers), so later changes
    /// reach the open survey through `evaluateJavaScript` instead.
    let initialAppearance: String

    /// Where the survey reads the app's traits — its theme for `.system`, and its Dynamic Type size:
    /// the host key window (no overlay) or the presenting view controller (overlay). Not the WebView,
    /// whose own window ignores the host's overrides.
    private(set) weak var traitSource: UITraitEnvironment?

    /// Where the page's events go: displays, responses, the close button, a renderer that failed.
    let onEvent: (SurveyShowEvent) -> Void

    /// `props` is SDK Core's `survey.show` props, passed to the renderer unchanged apart from the
    /// fields a shell may add (see `rendererProps`).
    init(
        props: [String: Any], traitSource: UITraitEnvironment? = nil,
        onEvent: @escaping (SurveyShowEvent) -> Void = { _ in
            // No-op by default.
        }
    ) {
        self.traitSource = traitSource
        self.onEvent = onEvent
        let requested = (props["appearance"] as? String).flatMap(FormbricksAppearance.init(rawValue:))
        self.initialAppearance = AppearanceState.resolved(
            requested ?? AppearanceState.current, traits: traitSource?.traitCollection)
        // Read once, at presentation; a Dynamic Type change while the survey is open applies to the
        // next one. Without a trait source the page keeps the default size (see `SurveyTextScale`).
        let textSizeAdjust = SurveyTextScale.textSizeAdjust(
            for: traitSource?.traitCollection.preferredContentSizeCategory ?? .unspecified)
        let rendererProps = Self.rendererProps(props, appearance: initialAppearance)
        if JSONSerialization.isValidJSONObject(rendererProps),
            let webviewData = try? JSONSerialization.data(withJSONObject: rendererProps),
            let surveyScriptUrl = FormbricksWorkspace.surveyScriptUrlString(appUrl: props["appUrl"] as? String)
        {
            // Base64-encode the payload before injecting it into the HTML. Base64 output is
            // limited to [A-Za-z0-9+/=], so survey content can no longer contain characters
            // (backticks, `${...}`, quotes) that would break out of the surrounding JS string
            // literal and execute as code. The WebView decodes it back to JSON at runtime.
            let webviewDataBase64 = webviewData.base64EncodedString()
            htmlString = htmlTemplate.replacingOccurrences(of: "{{WEBVIEW_DATA}}", with: webviewDataBase64)
                .replacingOccurrences(of: "{{SURVEY_SCRIPT_URL}}", with: surveyScriptUrl)
                .replacingOccurrences(of: "{{TEXT_SIZE_ADJUST}}", with: textSizeAdjust)
        } else {
            Formbricks.logger?.error("The survey from SDK Core could not be turned into a survey page")
            onEvent(.failed(reason: "the survey page could not be built"))
        }
    }

    /// SDK Core's props plus what this shell adds (a shell may add fields, never change one, except
    /// `appearance`): the renderer takes only `light` or `dark`, so `system` is resolved here against
    /// the app's theme. `isWebEnvironment` and `environmentId` keep the renderer an older self-hosted
    /// server serves working.
    static func rendererProps(_ props: [String: Any], appearance: String) -> [String: Any] {
        var result = props
        result["appearance"] = appearance
        result["isWebEnvironment"] = false
        if result["environmentId"] == nil, let workspaceId = props["workspaceId"] {
            result["environmentId"] = workspaceId
        }
        return result
    }
}

extension FormbricksViewModel {
    /// The HTML template to render the Formbricks WebView.
    fileprivate var htmlTemplate: String {
        return """
            <!doctype html>
            <html>
                <meta name="viewport" content="initial-scale=1.0, maximum-scale=1.0">

                <head>
                    <title>Formbricks WebView Survey</title>
                    <style>
                        /* Follows Dynamic Type; see SurveyTextScale. */
                        html { -webkit-text-size-adjust: {{TEXT_SIZE_ADJUST}}; }
                    </style>
                </head>

                <body style="overflow: hidden; height: 100vh; margin: 0; background: transparent;">
                    <div id="formbricks-react-native" style="width: 100%; height: 100%;"></div>
                </body>

                <script type="text/javascript">
                    // {{WEBVIEW_DATA}} is a base64-encoded JSON string (see FormbricksViewModel).
                    // Decode it as UTF-8 and parse it as JSON; it is never interpreted as code.
                    const json = new TextDecoder().decode(Uint8Array.from(atob("{{WEBVIEW_DATA}}"), c => c.charCodeAt(0)));
                    let surveyProps = '';

                    function onClose() {
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onClose" }));
                    };

                    function onDisplayCreated() {
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onDisplayCreated" }));
                    };

                    // Newer renderers pass the server's response id; older ones pass nothing.
                    function onResponseCreated(responseId) {
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onResponseCreated", responseId: typeof responseId === "string" ? responseId : undefined }));
                    };

                    // Fires once the finished response has been accepted by the backend — the
                    // surveys library gates this on `isResponseSendingFinished`, and we supply
                    // `getSetIsResponseSendingFinished` below, so it starts out false.
                    function onFinished(responseId) {
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onFinished", responseId: typeof responseId === "string" ? responseId : undefined }));
                    };

                    function onOpenExternalURL(url) {
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onOpenExternalURL", onOpenExternalURLParams: { url: url } }));
                    };

                    // Where the survey card is. The native side cannot work this out for itself — CSS
                    // decides it inside the page — and it needs it to pass touches outside the card
                    // through to the host app. `rect` is null when no card is on screen.
                    //
                    // Only the renderer shipped with Formbricks 6.0+ calls this. Against an older
                    // self-hosted server it simply never fires, and the native side keeps its previous
                    // behaviour of taking every touch.
                    function onCardRectChange(rect) {
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onCardRectChange", rect: rect }));
                    };

                    let setResponseFinished = null;
                    function getSetIsResponseSendingFinished(callback) {
                        setResponseFinished = callback;
                    }

                    function loadSurvey() {
                        const options = JSON.parse(json);
                        surveyProps = {
                            ...options,
                            getSetIsResponseSendingFinished,
                            onDisplayCreated,
                            onResponseCreated,
                            onFinished,
                            onClose,
                            onOpenExternalURL,
                            onCardRectChange,
                        };
                        window.formbricksSurveys.renderSurvey(surveyProps);
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onSurveyRendered" }));
                    }

                    const script = document.createElement("script");
                    script.src = "{{SURVEY_SCRIPT_URL}}";
                    script.async = true;
                    script.onload = () => loadSurvey();
                    script.onerror = (error) => {
                        window.webkit.messageHandlers.jsMessage.postMessage(JSON.stringify({ event: "onSurveyLibraryLoadError" }));
                        console.error("Failed to load Formbricks Surveys library:", error);
                    };
                    document.head.appendChild(script);
                </script>
            </html>
            """
    }

}
