import XCTest

@testable import FormbricksSDK

/// The no-overlay presentation path: the survey's own window, and which overlay picks that path.
///
/// Tests run without a window scene, so `present` itself can only reach its guard here. The window
/// wiring is driven through `installPassthroughWindow` with a frame-based window instead.
final class PassthroughPresentationTests: XCTestCase {
    /// SDK Core resolves the overlay (survey override, then workspace setting) and sends it in the props.
    private func props(overlay: String = "none") -> [String: Any] {
        SurveyProps.sample(overlay: overlay)
    }

    /// A manager whose survey is a plain view controller. These tests are about where and how the
    /// survey is shown, not what it renders, and rendering it starts WebKit: on a cold CI simulator
    /// that blocked the main thread for 20+ seconds and timed the presentation test out.
    private func makeManager() -> PresentSurveyManager {
        let manager = PresentSurveyManager()
        manager.makeSurveyController = { _ in UIViewController() }
        return manager
    }

    // MARK: - Passthrough window

    func testPassthroughWindowShowsAboveTheAppAndBlocksUntilACardIsReported() throws {
        let window = PassthroughWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))

        makeManager().installPassthroughWindow(
            window, props: props())

        XCTAssertFalse(window.isHidden)
        XCTAssertEqual(window.windowLevel, .normal + 1)
        XCTAssertFalse(window.isOpaque)
        XCTAssertNotNil(window.rootViewController)
        // No rect yet — or never, from an older server — so it blocks like the SDK always did.
        XCTAssertEqual(window.touchRegion, .everything)
    }

    func testReportedCardRectDecidesWhichTouchesTheWindowTakes() throws {
        let window = PassthroughWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let relay = makeManager().installPassthroughWindow(
            window, props: props())

        relay.onCardRectChange?(CardRect(x: 16, y: 500, width: 368, height: 280))
        XCTAssertEqual(window.touchRegion, .card(CGRect(x: 16, y: 500, width: 368, height: 280)))

        // Card animating out: nothing on screen, so nothing is claimed.
        relay.onCardRectChange?(nil)
        XCTAssertEqual(window.touchRegion, .nothing)
    }

    func testDismissTearsTheWindowDown() throws {
        let window = PassthroughWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let manager = makeManager()
        manager.installPassthroughWindow(window, props: props())

        // On the main thread, so the teardown runs synchronously.
        manager.dismissView()

        XCTAssertTrue(window.isHidden, "a leftover window would sit invisibly over the app")
        XCTAssertNil(window.rootViewController)
    }

    func testOverlayPresentAbortsWithoutAKeyWindow() throws {
        let done = expectation(description: "The show ends as failed")
        // Held for the whole test: `present` hops to the main queue holding `self` weakly.
        let manager = PresentSurveyManager()

        manager.present(props: props(overlay: "dark")) { event in
            if case .failed = event { done.fulfill() }
        }
        wait(for: [done], timeout: eventTimeout)
    }

    // MARK: - Modal path (light / dark overlay)

    /// A visible window whose root is `root`, handed to the manager in place of the scene lookup.
    private func manager(presentingIn root: UIViewController) -> (PresentSurveyManager, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = root
        window.makeKeyAndVisible()
        // Lay the container views out now: UIKit refuses to present from a view not yet in a window.
        window.layoutIfNeeded()
        let manager = makeManager()
        manager.keyWindow = { window }
        return (manager, window)
    }

    func testOverlaySurveyIsPresentedOnTheTopMostViewController() throws {
        // Tab bar -> navigation stack -> leaf: the walker has to go through both containers.
        let leaf = UIViewController()
        let tabs = UITabBarController()
        tabs.viewControllers = [UINavigationController(rootViewController: leaf)]
        let (manager, window) = manager(presentingIn: tabs)
        let survey = UIViewController()
        // The presenter is also where the survey reads its traits from, which is the one place
        // the walker's choice is visible: UIKit reports the modal on every controller in the chain.
        var traitSource: UITraitEnvironment?
        manager.makeSurveyController = { view in
            traitSource = view.viewModel.traitSource
            return survey
        }

        manager.present(props: props(overlay: "dark")) { _ in }
        // `present` hops to the main queue once; this block is queued behind it. UIKit records the
        // presentation synchronously, but the test runner's scene is never foreground-active, so
        // the presentation's own completion never runs and cannot be waited on.
        let presented = expectation(description: "Present ran")
        DispatchQueue.main.async { presented.fulfill() }
        wait(for: [presented], timeout: eventTimeout)

        XCTAssertIdentical(leaf.presentedViewController, survey)
        XCTAssertIdentical(traitSource, leaf)
        manager.dismissView()
        withExtendedLifetime(window) {}
    }

    /// Records dismissals instead of running them: the test runner's scene never finishes a transition.
    private final class DismissRecorder: UIViewController {
        var dismissals = 0
        override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
            dismissals += 1
        }
    }

    func testAnOverlaySurveyClosedDuringItsPresentAnimationIsDismissedOnceItIsUp() throws {
        let (manager, window) = manager(presentingIn: UIViewController())
        let survey = DismissRecorder()
        manager.makeSurveyController = { _ in survey }
        manager.present(props: props(overlay: "dark")) { _ in }
        let presented = expectation(description: "Present ran")
        DispatchQueue.main.async { presented.fulfill() }
        wait(for: [presented], timeout: eventTimeout)

        // A logout or user switch lands during the cross-dissolve: UIKit would drop this dismiss.
        manager.dismissView()
        XCTAssertEqual(survey.dismissals, 0, "held until the present animation finishes")

        manager.modalPresentationFinished(survey)
        XCTAssertEqual(survey.dismissals, 1)

        // Once it is up, a dismiss runs at once.
        manager.dismissView()
        XCTAssertEqual(survey.dismissals, 2)
        withExtendedLifetime(window) {}
    }

    func testOverlaySurveyIsNotPresentedOverAnAlert() throws {
        let alert = UIAlertController(title: "Busy", message: nil, preferredStyle: .alert)
        let (manager, window) = manager(presentingIn: alert)
        let done = expectation(description: "The show ends as failed: UIKit cannot host a modal on an alert")

        manager.present(props: props(overlay: "light")) { event in
            if case .failed = event { done.fulfill() }
        }
        wait(for: [done], timeout: eventTimeout)
        withExtendedLifetime(window) {}
    }

    func testNoOverlaySurveyGetsItsOwnWindowInsteadOfAModal() throws {
        let root = UIViewController()
        let (manager, window) = manager(presentingIn: root)
        var events: [SurveyShowEvent] = []
        manager.present(props: props(overlay: "none")) { events.append($0) }
        let presented = expectation(description: "Present ran")
        DispatchQueue.main.async { presented.fulfill() }
        wait(for: [presented], timeout: eventTimeout)
        XCTAssertEqual(events, [], "the show did not fail")

        // Not a presented view controller: that would answer the hit test for the whole screen.
        XCTAssertNil(root.presentedViewController)
        let surveyWindow = window.windowScene?.windows.first { $0 is PassthroughWindow }
        XCTAssertEqual(surveyWindow?.windowLevel, .normal + 1)

        manager.dismissView()
        XCTAssertEqual(surveyWindow?.isHidden, true)
    }

    // MARK: - Overlay

    func testTheOverlayComesFromThePropsAndDefaultsToNone() {
        XCTAssertEqual(SurveyOverlay(props: props(overlay: "dark")), .dark)
        XCTAssertEqual(SurveyOverlay(props: props(overlay: "light")), .light)
        XCTAssertEqual(SurveyOverlay(props: props(overlay: "none")), SurveyOverlay.none)
        XCTAssertEqual(SurveyOverlay(props: [:]), SurveyOverlay.none)
        XCTAssertEqual(SurveyOverlay(props: props(overlay: "sepia")), SurveyOverlay.none)
    }
}
