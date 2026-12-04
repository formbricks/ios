import Foundation

/// What happened to a survey the shell is showing, as the survey page reports it.
enum SurveyShowEvent: Equatable {
    /// The renderer drew the survey. Until then the show is on a timer (see `SdkCoreSurveyShows`).
    case rendered
    case displayCreated
    case responseCreated(responseId: String?)
    case finished(responseId: String?)
    case closed
    /// It never showed, or broke while showing: the page could not be built or failed to load, the
    /// renderer threw or never rendered, the WebView's process died, or there was no window to show it in.
    case failed(reason: String)
}

/// Shows the survey SDK Core asked for. The shell decides nothing here: it passes SDK Core's
/// `survey.show` props through and reports what the page does. Called on the main thread.
protocol SdkCoreSurveyPresenting: AnyObject {
    /// `onEvent` may be called from any thread.
    func present(props: [String: Any], onEvent: @escaping (SurveyShowEvent) -> Void)
    func dismiss()
    /// `setAppearance` while the survey is open: `light`, `dark` or `system`.
    func updateAppearance(_ appearance: String)
}
