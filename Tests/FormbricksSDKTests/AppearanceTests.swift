import XCTest

@testable import FormbricksSDK

final class AppearanceTests: XCTestCase {
    private let logs = LogRecorder()

    override func setUp() {
        super.setUp()
        Formbricks.shell = SdkCoreShell.forTesting(source: RecordingSdkCore.source(), logs: logs)
        Formbricks.cleanup()
        AppearanceState.set(.light)
    }

    override func tearDown() {
        AppearanceState.set(.light)
        Formbricks.cleanup()
        Formbricks.shell.shutDown()
        Formbricks.shell = Formbricks.makeLiveShell()
        super.tearDown()
    }

    private func traits(_ style: UIUserInterfaceStyle) -> UITraitCollection {
        UITraitCollection(userInterfaceStyle: style)
    }

    func testDefaultsToLight() {
        XCTAssertEqual(AppearanceState.current, .light)
        XCTAssertEqual(AppearanceState.resolved(traits: traits(.dark)), "light")
    }

    func testSetAppearanceWorksBeforeSetup() {
        XCTAssertFalse(Formbricks.isInitialized)
        Formbricks.setAppearance("dark")
        XCTAssertEqual(AppearanceState.current, .dark)
        XCTAssertEqual(AppearanceState.resolved(traits: traits(.light)), "dark")
    }

    func testSystemFollowsTheAppTheme() {
        Formbricks.setAppearance(.system)
        XCTAssertEqual(AppearanceState.resolved(traits: traits(.dark)), "dark")
        XCTAssertEqual(AppearanceState.resolved(traits: traits(.light)), "light")
    }

    func testUnknownValueFallsBackToLight() {
        Formbricks.setAppearance("dark")
        Formbricks.setAppearance("sepia")
        XCTAssertEqual(AppearanceState.current, .light)
    }

    func testSetupConfigAppliesAppearanceAndLogoutKeepsIt() {
        let config = FormbricksConfig.Builder(appUrl: "https://app.formbricks.com", workspaceId: "ws")
            .set(appearance: .dark)
            .build()
        Formbricks.setup(with: config)
        XCTAssertEqual(AppearanceState.current, .dark)

        Formbricks.logout()
        XCTAssertEqual(AppearanceState.current, .dark)

        // SDK Core gets it with setup, so the props of the first survey carry it.
        waitUntil("setup reached SDK Core") { self.logs.receivedCommands.contains { $0.name == "logout" } }
        let setup = logs.receivedCommands.first { $0.name == "setup" }
        XCTAssertEqual(setup?.args["appearance"] as? String, "dark")
    }

    /// SDK Core owns the appearance in the survey props, so every change reaches it, even before setup:
    /// the call waits in the shell and SDK Core takes `setAppearance` without a setup.
    func testSetAppearanceReachesSdkCore() {
        Formbricks.setAppearance("dark")
        Formbricks.setAppearance("sepia")
        Formbricks.setAppearance(.system)
        Formbricks.setup(
            with: FormbricksConfig.Builder(appUrl: "https://app.formbricks.com", workspaceId: "ws").build())

        waitUntil("the appearance calls reached SDK Core") {
            self.logs.receivedCommands.filter { $0.name == "setAppearance" }.count == 3
        }
        XCTAssertEqual(
            logs.receivedCommands.filter { $0.name == "setAppearance" }.map { $0.args["appearance"] as? String },
            ["dark", "light", "system"], "An unknown value falls back to light, as before")
    }

    /// SDK Core keeps the app's appearance: a setup without one sends the current one (a new copy after
    /// `cleanup` starts at light), and a refused repeat setup still passes its own on.
    func testSdkCoreAlwaysGetsTheCurrentAppearance() {
        Formbricks.setAppearance(.dark)
        let builder = { FormbricksConfig.Builder(appUrl: "https://app.formbricks.com", workspaceId: "ws") }
        Formbricks.setup(with: builder().build())
        Formbricks.setup(with: builder().set(appearance: .system).build())

        waitUntil("both reached SDK Core") {
            self.logs.receivedCommands.filter { $0.name == "setAppearance" }.count == 2
        }
        let calls = logs.receivedCommands.filter { $0.name == "setup" || $0.name == "setAppearance" }
        XCTAssertEqual(calls.map(\.name), ["setAppearance", "setup", "setAppearance"])
        XCTAssertEqual(calls.map { $0.args["appearance"] as? String }, ["dark", "dark", "system"])
    }

    func testChangeIsAnnouncedToOpenSurveys() {
        let announced = expectation(forNotification: AppearanceState.didChange, object: nil)
        Formbricks.setAppearance("dark")
        wait(for: [announced], timeout: 1)
    }

    func testSwitchScriptToleratesAnOlderRenderer() {
        XCTAssertEqual(
            AppearanceState.switchScript(for: "dark"),
            "window.formbricksSurveys?.setAppearance?.('dark');")
    }

    // MARK: - Changes made while the survey loads

    func testSurveyRenderedEventDecodes() throws {
        let message = try JSONDecoder().decode(JsMessageData.self, from: Data(#"{"event":"onSurveyRendered"}"#.utf8))
        XCTAssertEqual(message.event, .onSurveyRendered)
    }

    /// The handshake must fire after `renderSurvey`, or a held-back change is sent to no renderer.
    func testHtmlAnnouncesTheRenderAfterRenderSurvey() throws {
        let html = try XCTUnwrap(FormbricksViewModel(props: SurveyProps.sample()).htmlString)
        let render = try XCTUnwrap(html.range(of: "window.formbricksSurveys.renderSurvey(surveyProps);"))
        let rendered = try XCTUnwrap(html.range(of: #"event: "onSurveyRendered""#))
        XCTAssertLessThan(render.upperBound, rendered.lowerBound)
    }

    // MARK: - The app's theme for `.system`

    /// The host app can pin its window dark on a light phone; `.system` must follow the window.
    func testSystemFollowsTheTraitSourceOverride() throws {
        Formbricks.setAppearance(.system)
        let hostWindow = UIWindow(frame: .zero)
        hostWindow.overrideUserInterfaceStyle = .dark
        XCTAssertNotEqual(
            UIView().traitCollection.userInterfaceStyle, .dark, "precondition: default traits are not dark")

        let viewModel = FormbricksViewModel(props: SurveyProps.sample(appearance: "system"), traitSource: hostWindow)
        XCTAssertEqual(viewModel.initialAppearance, "dark")
    }

    /// SDK Core's `props.appearance` decides; the renderer only ever gets `light` or `dark`.
    func testThePropsAppearanceIsResolvedForTheRenderer() throws {
        let hostWindow = UIWindow(frame: .zero)
        hostWindow.overrideUserInterfaceStyle = .dark
        XCTAssertEqual(FormbricksViewModel(props: SurveyProps.sample(appearance: "dark")).initialAppearance, "dark")
        XCTAssertEqual(
            FormbricksViewModel(props: SurveyProps.sample(appearance: "system"), traitSource: hostWindow)
                .initialAppearance, "dark")

        let viewModel = FormbricksViewModel(props: SurveyProps.sample(appearance: "system"), traitSource: hostWindow)
        let payload = try XCTUnwrap(SurveyProps.payload(of: try XCTUnwrap(viewModel.htmlString)))
        XCTAssertEqual(payload["appearance"] as? String, "dark")
    }

    func testTraitSourceIsNotRetained() throws {
        var hostWindow: UIWindow? = UIWindow(frame: .zero)
        let viewModel = FormbricksViewModel(props: SurveyProps.sample(), traitSource: hostWindow)
        hostWindow = nil
        XCTAssertNil(viewModel.traitSource)
    }
}
