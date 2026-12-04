import Foundation

internal enum FormbricksWorkspace {
    /// The survey renderer the app URL's server serves, or nil for a missing or non-web URL.
    static func surveyScriptUrlString(appUrl: String?) -> String? {
        guard let appUrl,
            let baseURL = URL(string: appUrl),
            baseURL.scheme == "https" || baseURL.scheme == "http"
        else {
            return nil
        }
        let surveyScriptURL = baseURL.appendingPathComponent("js").appendingPathComponent(
            "surveys.umd.cjs")
        return surveyScriptURL.absoluteString
    }
}
