import XCTest

@testable import FormbricksSDK

/// The real bundled SDK Core, through the public API, against a stub Formbricks server: setup fetches
/// the workspace, `track` shows the survey SDK Core picked, and the targeting rules that moved out of the
/// shell (here "show once") still hold. It is not the golden journey (`e2e/`), which needs a real server
/// and the real renderer; it proves the shell and the bundled copy work together in JavaScriptCore.
final class BundledSdkCoreJourneyTests: XCTestCase {
    private static let appUrl = "https://app.formbricks.test"
    private static let workspaceId = "workspace-1"

    private let logs = LogRecorder()
    private let storage = InMemorySdkCoreStorage()
    private let presenter = FakeSurveyPresenter()

    override func setUpWithError() throws {
        try super.setUpWithError()
        let bundled = try XCTUnwrap(BundledSdkCore.load())
        StubURLProtocol.answer(with: Self.server)
        Formbricks.shell = SdkCoreShell.forTesting(
            source: bundled, storage: storage, presenter: presenter, logs: logs,
            onWorkspaceRefreshed: Formbricks.postWorkspaceRefreshed)
        Formbricks.cleanup()
    }

    override func tearDown() {
        Formbricks.cleanup()
        Formbricks.shell.shutDown()
        Formbricks.shell = Formbricks.makeLiveShell()
        super.tearDown()
    }

    func testSetupTrackShowAndShowOnce() throws {
        let refreshed = expectation(forNotification: .workspaceRefreshed, object: nil)
        // Before setup, as a host pushing context at launch does.
        Formbricks.setEmbeddedData(["plan": "pro"])
        Formbricks.setup(
            with: FormbricksConfig.Builder(appUrl: Self.appUrl, workspaceId: Self.workspaceId)
                .setLogLevel(.debug).build())
        wait(for: [refreshed], timeout: eventTimeout)

        let environment = try XCTUnwrap(
            StubURLProtocol.requests.first { $0.url?.path.hasSuffix("/environment") == true }?.url)
        let query = URLComponents(url: environment, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(query.contains(URLQueryItem(name: "sdk", value: "ios")), "\(environment)")
        XCTAssertTrue(query.contains(URLQueryItem(name: "core", value: try XCTUnwrap(BundledSdkCore.load()).version)))

        // 1. The survey shows with SDK Core's props.
        track("checkout")
        waitUntil("the survey is shown") { self.presenter.presentedProps.count == 1 }
        let props = try XCTUnwrap(presenter.presentedProps.first)
        XCTAssertEqual((props["survey"] as? [String: Any])?["id"] as? String, "survey-once")
        XCTAssertEqual(props["appUrl"] as? String, Self.appUrl)
        XCTAssertEqual(props["workspaceId"] as? String, Self.workspaceId)
        XCTAssertEqual(props["overlay"] as? String, "none")
        XCTAssertEqual((props["hiddenFieldsRecord"] as? [String: Any])?["plan"] as? String, "pro")

        // 2. The respondent sees it and closes it; SDK Core records the display and saves it.
        presenter.send(.displayCreated)
        presenter.send(.closed)
        waitUntil("the display is saved") { self.storage.read()?.contains("survey-once") == true }
        waitUntil("the survey is dismissed") { self.presenter.dismissCount == 1 }

        // 3. "Show once": the same action shows nothing now.
        track("checkout")
        XCTAssertEqual(presenter.presentedProps.count, 1)
        XCTAssertEqual(logs.messages(at: .error), [])
    }

    private func track(_ action: String) {
        let done = expectation(description: "track \(action) completes")
        Formbricks.track(action) { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
    }

    // MARK: - Stub server

    private static func server(_ request: URLRequest, _ body: Data) -> StubURLProtocol.Reply? {
        guard let path = request.url?.path else { return nil }
        let json = ["Content-Type": "application/json"]
        if path == "/api/v1/client/\(workspaceId)/environment" {
            return .init(status: 200, headers: json, body: encode(["data": workspaceState]))
        }
        return .init(status: 404, headers: json, body: encode(["code": "not_found", "message": "Not found"]))
    }

    private static func encode(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value)) ?? Data()
    }

    private static var workspaceState: [String: Any] {
        let actionClass: [String: Any] = [
            "id": "action-checkout", "key": "checkout", "type": "code", "name": "checkout", "noCodeConfig": NSNull(),
        ]
        let survey: [String: Any] = [
            "id": "survey-once", "name": "Show once", "welcomeCard": NSNull(), "questions": [Any](),
            "variables": [Any](), "type": "app", "showLanguageSwitch": NSNull(), "endings": [Any](),
            "autoClose": NSNull(), "status": "inProgress", "recontactDays": NSNull(), "displayLimit": NSNull(),
            "displayOption": "displayOnce", "hiddenFields": ["enabled": false], "delay": 0,
            "workspaceOverwrites": NSNull(), "isBackButtonHidden": false, "isAutoProgressingEnabled": false,
            "recaptcha": NSNull(), "languages": [Any](), "triggers": [["actionClass": actionClass]],
            "displayPercentage": NSNull(), "segment": NSNull(),
        ]
        let settings: [String: Any] = [
            "recontactDays": 0, "clickOutsideClose": true, "overlay": "none", "placement": "bottomRight",
            "inAppSurveyBranding": true, "styling": ["allowStyleOverwrite": false],
        ]
        let expiresAt = ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
        return [
            "expiresAt": expiresAt,
            "data": ["surveys": [survey], "actionClasses": [actionClass], "settings": settings],
        ]
    }
}
