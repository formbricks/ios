import XCTest

@testable import FormbricksSDK

/// The real bundled SDK Core after a failed first setup. SDK Core then saves a 10-minute error state, and
/// a plain `setup` waits it out. `cleanup` drops it and a forced `setup` skips it, so a host can recover
/// right away; these tests prove the shell lets both through.
final class BundledSdkCoreErrorStateTests: XCTestCase {
    private let logs = LogRecorder()
    private let storage = InMemorySdkCoreStorage()
    private let presenter = FakeSurveyPresenter()
    private let server = FailingServer()

    override func setUpWithError() throws {
        try super.setUpWithError()
        StubURLProtocol.answer(with: server.answer)
        Formbricks.shell = try makeShell()
        Formbricks.cleanup()
    }

    override func tearDown() {
        Formbricks.cleanup()
        Formbricks.shell.shutDown()
        Formbricks.shell = Formbricks.makeLiveShell()
        super.tearDown()
    }

    func testCleanupAfterAFailedSetupLetsTheNextSetupRun() {
        let failedRequests = failFirstSetup()

        let cleanedUp = expectation(description: "cleanup completes")
        Formbricks.cleanup { cleanedUp.fulfill() }
        wait(for: [cleanedUp], timeout: eventTimeout)
        XCTAssertNil(storage.read(), "cleanup drops the saved error state")

        setup()
        waitUntil("setup fetches the workspace again") { self.workspaceRequests > failedRequests }
        trackShowsTheSurvey()
    }

    func testAForcedSetupSkipsTheErrorStateAndAPlainOneWaitsItOut() throws {
        let failedRequests = failFirstSetup()

        // The app restarts with the error state saved.
        Formbricks.shell.shutDown()
        Formbricks.shell = try makeShell()
        Formbricks.isInitialized = false

        setup()
        waitUntil("SDK Core skips the plain setup") {
            self.logs.messages(at: .error).contains { $0.contains("Error state is not expired") }
        }
        XCTAssertEqual(workspaceRequests, failedRequests)

        setup(force: true)
        waitUntil("the forced setup fetches the workspace again") { self.workspaceRequests > failedRequests }
        trackShowsTheSurvey()
    }

    // MARK: - Helpers

    /// SDK Core asks for the Targeting list first and falls back to `/environment` on a 404, so a failing
    /// server only ever sees the `/targeting` request.
    private var workspaceRequests: Int {
        StubURLProtocol.requests.filter {
            guard let path = $0.url?.path else { return false }
            return path.hasSuffix("/targeting") || path.hasSuffix("/environment")
        }.count
    }

    private func makeShell() throws -> SdkCoreShell {
        SdkCoreShell.forTesting(
            source: try XCTUnwrap(BundledSdkCore.load()), storage: storage, presenter: presenter, logs: logs,
            onWorkspaceRefreshed: Formbricks.postWorkspaceRefreshed)
    }

    /// The server fails the first setup's workspace fetch (SDK Core retries it), then answers again.
    /// Returns how many workspace requests the failed setup made.
    private func failFirstSetup(file: StaticString = #filePath, line: UInt = #line) -> Int {
        server.isFailing = true
        setup()
        waitUntil("SDK Core saves the error state", file: file, line: line) {
            self.storage.read()?.contains(#""error""#) == true
        }
        server.isFailing = false
        XCTAssertGreaterThan(workspaceRequests, 0, file: file, line: line)
        return workspaceRequests
    }

    private func setup(force: Bool = false) {
        Formbricks.setup(
            with: FormbricksConfig.Builder(
                appUrl: BundledSdkCoreJourneyTests.appUrl, workspaceId: BundledSdkCoreJourneyTests.workspaceId
            ).setLogLevel(.debug).build(),
            force: force)
    }

    private func trackShowsTheSurvey(file: StaticString = #filePath, line: UInt = #line) {
        let done = expectation(description: "track completes")
        Formbricks.track("checkout") { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
        waitUntil("the survey is shown", file: file, line: line) { self.presenter.presentedProps.count == 1 }
    }
}

/// `BundledSdkCoreJourneyTests.server`, or a 500 for every request while `isFailing` is set.
private final class FailingServer {
    private let lock = NSLock()
    private var failing = false

    var isFailing: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }

    func answer(_ request: URLRequest, _ body: Data) -> StubURLProtocol.Reply? {
        guard !isFailing else {
            return .init(
                status: 500, headers: ["Content-Type": "application/json"],
                body: BundledSdkCoreJourneyTests.encode(["code": "internal_server_error", "message": "Down"]))
        }
        return BundledSdkCoreJourneyTests.server(request, body)
    }
}
