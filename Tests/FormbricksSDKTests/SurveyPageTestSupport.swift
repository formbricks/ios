import Foundation
import WebKit

@testable import FormbricksSDK

/// `WKScriptMessage` cannot be constructed with a payload, but `body` is overridable, so the
/// real `JsMessageHandler` can be driven end to end without a live WebView.
final class FakeScriptMessage: WKScriptMessage {
    private let payload: Any

    init(payload: Any) {
        self.payload = payload
        super.init()
    }

    override var body: Any { payload }
}

/// `survey.show` props shaped like the ones SDK Core sends.
enum SurveyProps {
    static func sample(
        overlay: String = "none", appearance: String = "light", survey: [String: Any]? = nil,
        appUrl: String = "https://example.com"
    ) -> [String: Any] {
        [
            "survey": survey ?? ["id": "survey-1", "name": "Sample", "questions": [Any]()],
            "appUrl": appUrl,
            "workspaceId": "workspace-1",
            "contactId": "contact-1",
            "isBrandingEnabled": true,
            "languageCode": "default",
            "placement": "bottomRight",
            "clickOutside": false,
            "overlay": overlay,
            "styling": ["roundness": 8],
            "appearance": appearance,
            "customCss": ["workspace": ["light": ".a{color:red}"]],
            "hiddenFieldsRecord": ["plan": "pro"],
        ]
    }

    /// The base64 payload embedded as `atob("...")` in the survey page.
    static func base64Payload(of html: String) -> String? {
        guard let start = html.range(of: "atob(\"")?.upperBound,
            let end = html[start...].firstIndex(of: "\"")
        else { return nil }
        return String(html[start..<end])
    }

    /// The props the survey page hands the renderer.
    static func payload(of html: String) -> [String: Any]? {
        base64Payload(of: html)
            .flatMap { Data(base64Encoded: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}
