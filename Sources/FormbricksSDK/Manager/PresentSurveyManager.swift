import SwiftUI

/// The backdrop behind a survey, from SDK Core's `props.overlay`.
enum SurveyOverlay: String {
    case none
    case light
    case dark

    /// An unknown or missing value is `none`, the renderer's own default.
    init(props: [String: Any]) {
        self = (props["overlay"] as? String).flatMap(SurveyOverlay.init(rawValue:)) ?? .none
    }
}

/// Presents a survey webview from the top-most view controller in the key window.
final class PresentSurveyManager: SdkCoreSurveyPresenting {
    init() {
        // This empty initializer prevents external instantiation of the PresentSurveyManager class.
        // The class serves as a namespace for the present method, so instance creation is not needed and should be restricted.
    }

    /// The view controller that will present the survey window.
    private weak var viewController: UIViewController?

    /// Held strongly: a window with no other owner is released and the survey disappears. Only used
    /// for the no-overlay path, where the survey cannot be a presented view controller.
    private var passthroughWindow: PassthroughWindow?
    /// The modal whose present animation is still running. UIKit drops a dismiss made during it, so
    /// `dismissView` leaves that one to the presentation's completion (`modalDismissedWhilePresenting`).
    private weak var modalBeingPresented: UIViewController?
    private weak var modalDismissedWhilePresenting: UIViewController?

    /// Where a survey is shown. Swappable because unit tests run with no window scene, where the
    /// real lookup always comes back empty.
    var keyWindow: () -> UIWindow? = { UIApplication.safeKeyWindow }

    /// Wraps the survey view in the view controller that gets presented. Swappable so tests of
    /// where and how a survey is shown need not render it: rendering starts a `WKWebView`, and
    /// WebKit's first process launch blocks the main thread for seconds on a cold simulator.
    var makeSurveyController: (FormbricksView) -> UIViewController = {
        UIHostingController(rootView: $0)
    }

    /// Walks the active presentation/navigation/tab hierarchy and returns the leaf VC.
    /// Mirrors UIKit's own `presentedViewController` traversal so a single walker is enough.
    private func topMostViewController(from viewController: UIViewController) -> UIViewController {
        if let presented = viewController.presentedViewController,
            !presented.isBeingDismissed
        {
            return topMostViewController(from: presented)
        }
        if let navigation = viewController as? UINavigationController,
            let visible = navigation.visibleViewController
        {
            return topMostViewController(from: visible)
        }
        if let tabBar = viewController as? UITabBarController,
            let selected = tabBar.selectedViewController
        {
            return topMostViewController(from: selected)
        }
        return viewController
    }

    /// Shows the survey.
    ///
    /// A `light` or `dark` overlay is presented as a modal over the top-most view controller: the
    /// backdrop is meant to block the host app, so a full-screen barrier is correct. `overlay: none`
    /// cannot work that way — the survey is a corner card over a page the user is still using, and a
    /// presented view controller answers the hit test for the whole screen even when its content
    /// declines the touch. That case gets its own window instead, which can decline a touch and let
    /// UIKit carry on to the host app's window underneath.
    func present(props: [String: Any], onEvent: @escaping (SurveyShowEvent) -> Void) {
        let show = { [weak self] in
            guard let self = self else { return }
            let presented: Bool
            if SurveyOverlay(props: props) == .none {
                presented = self.presentPassthrough(props: props, onEvent: onEvent)
            } else {
                presented = self.presentModal(props: props, onEvent: onEvent)
            }
            if !presented {
                onEvent(.failed(reason: "the survey could not be presented: no window, or an alert is on top"))
            }
        }
        if Thread.isMainThread { show() } else { DispatchQueue.main.async(execute: show) }
    }

    func dismiss() {
        dismissView()
    }

    /// The open survey follows: `AppearanceState` tells its WebView, which resolves `system`.
    func updateAppearance(_ appearance: String) {
        guard let value = FormbricksAppearance(rawValue: appearance) else { return }
        AppearanceState.set(value)
    }

    /// The no-overlay path: its own window, masked to the card's rect.
    private func presentPassthrough(props: [String: Any], onEvent: @escaping (SurveyShowEvent) -> Void) -> Bool {
        guard let scene = keyWindow()?.windowScene else {
            Formbricks.logger?.error(
                "Survey present aborted: no window scene available.")
            return false
        }

        installPassthroughWindow(PassthroughWindow(windowScene: scene), props: props, onEvent: onEvent)
        return true
    }

    /// Puts the survey into `window`, wires the card rect to its touch region and shows it.
    ///
    /// Split out of `presentPassthrough` because unit tests run without a window scene: they hand in
    /// a frame-based window instead. Returns the relay so a test can play the renderer's part.
    @discardableResult
    func installPassthroughWindow(
        _ window: PassthroughWindow, props: [String: Any],
        onEvent: @escaping (SurveyShowEvent) -> Void = { _ in
            // No-op by default.
        }
    ) -> SurveyLayoutRelay {
        let relay = SurveyLayoutRelay()
        let viewModel = FormbricksViewModel(props: props, traitSource: keyWindow(), onEvent: onEvent)
        // No page: the view model has reported the show as failed, and an empty window would block touches.
        guard viewModel.htmlString != nil else { return relay }
        let view = FormbricksView(viewModel: viewModel, layoutRelay: relay)
        let hosting = makeSurveyController(view)
        hosting.view.backgroundColor = .clear

        window.rootViewController = hosting
        window.backgroundColor = .clear
        window.isOpaque = false
        // Above the app's own windows but below system UI like alerts and the status bar.
        window.windowLevel = .normal + 1

        // The reported rect is relative to the WebView's viewport. The WebView fills the hosting
        // controller, which fills this window, which covers the screen — and `ignoresSafeArea()`
        // means no inset shifts the origin — so viewport points and window points are the same
        // coordinate space and the rect needs no translation.
        relay.onCardRectChange = { [weak window] rect in
            window?.touchRegion = SurveyTouchRegion.forReported(rect: rect)
        }

        // Deliberately `isHidden`, not `makeKeyAndVisible()`. Taking key status would pull the
        // caret out of whatever the host app has focused — a survey appearing mid-form must not do
        // that, which is the entire complaint this fixes. UIKit promotes this window to key on its
        // own once the user actually taps into the survey, so text input still works.
        window.isHidden = false

        self.passthroughWindow = window
        self.viewController = hosting
        return relay
    }

    /// The overlay path, unchanged: a modal over the top-most view controller.
    private func presentModal(props: [String: Any], onEvent: @escaping (SurveyShowEvent) -> Void) -> Bool {
        guard let window = keyWindow(),
            let rootVC = window.rootViewController
        else {
            Formbricks.logger?.error(
                "Survey present aborted: no key window or root view controller available.")
            return false
        }

        let presenter = self.topMostViewController(from: rootVC)

        // UIAlertController/action-sheets/popovers cannot host a modal sheet — presenting on them either
        // crops the survey to the alert frame or is rejected by UIKit. Bail with a clear log so the host
        // app can dismiss the alert before triggering the survey.
        if presenter is UIAlertController {
            Formbricks.logger?.warning(
                "Survey present aborted: top-most VC is a UIAlertController. Dismiss it before triggering the survey."
            )
            return false
        }

        let viewModel = FormbricksViewModel(props: props, traitSource: presenter, onEvent: onEvent)
        // No page: the view model has reported the show as failed. An empty modal would block the app,
        // and dismissing one mid-transition does nothing.
        guard viewModel.htmlString != nil else { return true }
        let view = FormbricksView(viewModel: viewModel)
        let controller = makeSurveyController(view)
        controller.modalPresentationStyle = .overFullScreen
        controller.modalTransitionStyle = .crossDissolve
        controller.view.backgroundColor = .clear
        self.viewController = controller
        modalBeingPresented = controller
        presenter.present(controller, animated: true) { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.modalPresentationFinished(controller)
        }
        return true
    }

    /// The modal's present animation finished: a dismiss made during it runs now.
    func modalPresentationFinished(_ controller: UIViewController) {
        if modalBeingPresented === controller { modalBeingPresented = nil }
        guard modalDismissedWhilePresenting === controller else { return }
        modalDismissedWhilePresenting = nil
        controller.dismiss(animated: true)
    }

    /// Dismiss the webview, whichever way it was shown.
    func dismissView() {
        let tearDown = { [weak self] in
            guard let self = self else { return }
            if let modal = self.viewController, modal === self.modalBeingPresented {
                self.modalDismissedWhilePresenting = modal
            } else {
                self.viewController?.dismiss(animated: true)
            }
            // Drop the window as well, or a no-overlay survey leaves an invisible one over the app.
            // Clearing `rootViewController` first releases the hosting controller and the WebView.
            self.passthroughWindow?.isHidden = true
            self.passthroughWindow?.rootViewController = nil
            self.passthroughWindow = nil
        }

        if Thread.isMainThread {
            tearDown()
        } else {
            DispatchQueue.main.async(execute: tearDown)
        }
    }

    deinit {
        Formbricks.logger?.debug("Deinitializing \(self)")
    }
}
