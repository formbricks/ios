import XCTest

@testable import FormbricksSDK

/// The public API over SDK Core: what each method sends it, what still happens natively (the setup
/// checks, the not-set-up guard), and how SDK Core's answers come back. The shell runs a recording fake
/// SDK Core in JavaScriptCore, so these go through the real bridge.
final class FormbricksSDKTests: XCTestCase {
    private let appUrl = "https://example.com"
    private let workspaceId = "workspaceId"
    private var logs = LogRecorder()
    private var storage = InMemorySdkCoreStorage()

    override func setUp() {
        super.setUp()
        // A timed-out wait for a command stops the test, so the indexing after it can't trap.
        continueAfterFailure = false
        useShell(source: RecordingSdkCore.source())
        Formbricks.cleanup()
    }

    override func tearDown() {
        Formbricks.cleanup()
        Formbricks.shell.shutDown()
        Formbricks.shell = Formbricks.makeLiveShell()
        super.tearDown()
    }

    private func useShell(source: SdkCoreSource?, readyTimeout: TimeInterval = 10) {
        logs = LogRecorder()
        Formbricks.shell = SdkCoreShell.forTesting(
            source: source, storage: storage, logs: logs, readyTimeout: readyTimeout,
            onWorkspaceRefreshed: Formbricks.postWorkspaceRefreshed)
    }

    private func setUpSdk(_ configure: (FormbricksConfig.Builder) -> FormbricksConfig.Builder = { $0 }) {
        Formbricks.setup(
            with: configure(FormbricksConfig.Builder(appUrl: appUrl, workspaceId: workspaceId).setLogLevel(.debug))
                .build())
    }

    private func commands(waitingFor name: String, count: Int = 1) -> [(name: String, args: [String: Any])] {
        waitUntil("\(count) \(name) call(s) reached SDK Core") {
            self.logs.receivedCommands.filter { $0.name == name }.count >= count
        }
        return logs.receivedCommands
    }

    // MARK: - setup

    func testSetupStartsSdkCoreAndSendsTheConfig() throws {
        setUpSdk {
            $0.set(userId: "user-1").set(attributes: ["plan": "pro", "seats": 3, "language": "de"])
                .set(appearance: .dark)
        }

        XCTAssertTrue(Formbricks.isInitialized)
        let sent = commands(waitingFor: "setAttributes")
        XCTAssertEqual(sent.map(\.name), ["setup", "setUserId", "setAttributes"])
        let setup = sent[0].args
        XCTAssertEqual(setup["appUrl"] as? String, appUrl)
        XCTAssertEqual(setup["workspaceId"] as? String, workspaceId)
        XCTAssertEqual(setup["appearance"] as? String, "dark")
        XCTAssertNil(setup["force"])
        XCTAssertEqual(sent[1].args["userId"] as? String, "user-1")
        let attributes = try XCTUnwrap(sent[2].args["attributes"] as? [String: Any])
        XCTAssertEqual(attributes["plan"] as? String, "pro")
        XCTAssertEqual(attributes["seats"] as? Double, 3, "numbers stay numbers")
        XCTAssertEqual(Formbricks.language, "de")
    }

    func testASecondSetupIsRefusedUnlessForced() {
        setUpSdk()
        setUpSdk()
        Formbricks.setup(with: FormbricksConfig.Builder(appUrl: appUrl, workspaceId: "other").build(), force: true)

        let setups = commands(waitingFor: "setup", count: 2).filter { $0.name == "setup" }
        XCTAssertEqual(setups.count, 2, "the repeat without force never reaches SDK Core")
        XCTAssertEqual(setups[1].args["force"] as? Bool, true)
        XCTAssertEqual(setups[1].args["workspaceId"] as? String, "other")
    }

    func testSetupRefusesAnHttpOrInvalidAppUrl() {
        Formbricks.setup(with: FormbricksConfig.Builder(appUrl: "http://example.com", workspaceId: workspaceId).build())
        XCTAssertFalse(Formbricks.isInitialized)
        Formbricks.setup(with: FormbricksConfig.Builder(appUrl: "not a url", workspaceId: workspaceId).build())
        XCTAssertFalse(Formbricks.isInitialized)
        XCTAssertEqual(Formbricks.shell.currentState, .idle, "SDK Core never starts")
    }

    @available(*, deprecated)
    func testSetupWithDeprecatedEnvironmentId() {
        let legacyId = "legacy-env-id"
        let config = FormbricksConfig.Builder(appUrl: appUrl, environmentId: legacyId).build()
        Formbricks.setup(with: config)

        XCTAssertTrue(Formbricks.isInitialized)
        XCTAssertEqual(Formbricks.workspaceId, legacyId, "environmentId should be stored as workspaceId")
        XCTAssertTrue(config.usedDeprecatedEnvironmentId)
        XCTAssertEqual(commands(waitingFor: "setup").first?.args["workspaceId"] as? String, legacyId)
    }

    @available(*, deprecated)
    func testLegacyEnvironmentIdAccessorMirrorsWorkspaceId() {
        setUpSdk()
        XCTAssertEqual(Formbricks.environmentId, workspaceId)
    }

    func testLanguageSetBeforeSetupIsAppliedBySetup() {
        Formbricks.setLanguage("fr")
        XCTAssertEqual(Formbricks.language, "fr")
        setUpSdk()

        let sent = commands(waitingFor: "setLanguage")
        XCTAssertEqual(sent.map(\.name), ["setup", "setLanguage"])
        XCTAssertEqual(sent[1].args["language"] as? String, "fr")
    }

    // MARK: - Methods that need setup

    func testMethodsThatNeedSetupLogTheErrorAndSendNothing() {
        Formbricks.setUserId("user-1")
        Formbricks.setAttribute("pro", forKey: "plan")
        Formbricks.logout()
        let tracked = expectation(description: "track completes")
        Formbricks.track("action") { tracked.fulfill() }
        wait(for: [tracked], timeout: eventTimeout)

        setUpSdk()
        let sent = commands(waitingFor: "setup")
        XCTAssertEqual(sent.map(\.name), ["setup"])
    }

    func testUserCallsAreSentConverted() throws {
        setUpSdk()
        let signup = Date(timeIntervalSince1970: 1_787_000_000)
        Formbricks.setUserId("user-1")
        Formbricks.setAttribute("pro", forKey: "plan")
        Formbricks.setAttribute(42.5, forKey: "score")
        Formbricks.setAttribute(signup, forKey: "signedUpAt")
        Formbricks.setAttributes(["a": "b", "n": 1])
        Formbricks.setLanguage("de")
        Formbricks.setLanguage("de")
        Formbricks.logout()

        let sent = commands(waitingFor: "logout")
        XCTAssertEqual(
            sent.map(\.name),
            [
                "setup", "setUserId", "setAttributes", "setAttributes", "setAttributes", "setAttributes", "setLanguage",
                "logout",
            ],
            "the same language twice is sent once")
        let attributes = sent.compactMap { $0.args["attributes"] as? [String: Any] }
        XCTAssertEqual(attributes.count, 4, "every setAttributes call carries its attributes")
        XCTAssertEqual(attributes[0]["plan"] as? String, "pro")
        XCTAssertEqual(attributes[1]["score"] as? Double, 42.5)
        XCTAssertEqual(attributes[2]["signedUpAt"] as? String, ISO8601DateFormatter().string(from: signup))
        XCTAssertEqual(attributes[3] as NSDictionary, ["a": "b", "n": 1] as NSDictionary)
    }

    /// SDK Core drops the language with the user, so the same language after `logout` is sent again.
    func testLogoutForgetsTheLanguage() {
        setUpSdk()
        Formbricks.setLanguage("de")
        Formbricks.logout()
        XCTAssertEqual(Formbricks.language, "default")
        Formbricks.setLanguage("de")

        let sent = commands(waitingFor: "setLanguage", count: 2)
        XCTAssertEqual(sent.map(\.name), ["setup", "setLanguage", "logout", "setLanguage"])
    }

    // MARK: - track

    /// The completion runs for every result, on the main thread.
    func testTrackCompletionRunsForEveryResult() {
        setUpSdk()
        for code in ["action", "fail:network_error", "fail:not_setup"] {
            let done = expectation(description: "\(code) completes")
            Formbricks.track(code) {
                XCTAssertTrue(Thread.isMainThread)
                done.fulfill()
            }
            wait(for: [done], timeout: eventTimeout)
        }
        XCTAssertEqual(
            logs.receivedCommands.filter { $0.name == "track" }.map { $0.args["code"] as? String },
            ["action", "fail:network_error", "fail:not_setup"])
    }

    // MARK: - Errors

    /// SDK Core's codes map onto the public error types, with no new case.
    func testErrorCodesMapOntoThePublicErrors() {
        func sdkType(_ code: String, _ command: String = "track") -> FormbricksSDKErrorType? {
            (SdkCoreErrorMapping.error(forCode: code, command: command) as? FormbricksSDKError)?.type
        }
        XCTAssertEqual(sdkType("not_setup"), .sdkIsNotInitialized)
        XCTAssertEqual(sdkType(SdkCoreCommandResult.droppedCode), .sdkIsNotInitialized)
        XCTAssertEqual(sdkType("network_error"), .networkError)
        XCTAssertEqual(sdkType("invalid_input", "setup"), .invalidAppUrl)
        XCTAssertEqual(sdkType("invalid_input"), .invalidJavascriptMessage)
        XCTAssertEqual(sdkType("unsupported"), .invalidJavascriptMessage)
        XCTAssertEqual(sdkType("a_code_from_a_newer_core"), .invalidJavascriptMessage)
        let forbidden = SdkCoreErrorMapping.error(forCode: "forbidden", command: "track") as? FormbricksAPIClientError
        XCTAssertEqual(forbidden?.type, .responseError)
        XCTAssertEqual(forbidden?.statusCodeInt, 403)
    }

    // MARK: - Workspace refreshed

    /// Both notification names are posted after every workspace fetch, also a failed one.
    @available(*, deprecated)
    func testWorkspaceRefreshedPostsBothNamesOkOrNot() {
        let core = """
            var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function (json) {
              var m = JSON.parse(json);
              if (m.type === "start") {
                host.send(JSON.stringify({ type: "ready", protocol: 1, coreVersion: "0.0.0-test" }));
                host.send(JSON.stringify({ type: "event", name: "workspace_refreshed", payload: { ok: false } }));
              }
            } }; } };
            """
        useShell(source: RecordingSdkCore.source(core))
        let workspaceRefreshed = expectation(forNotification: .workspaceRefreshed, object: nil)
        let environmentRefreshed = expectation(forNotification: .environmentRefreshed, object: nil)
        setUpSdk()
        wait(for: [workspaceRefreshed, environmentRefreshed], timeout: eventTimeout)
    }

    // MARK: - cleanup

    /// `cleanup` sends SDK Core `cleanup`, then `stop`, and a setup right after starts a fresh copy.
    func testCleanupThenStopThenAFreshStart() throws {
        setUpSdk()
        _ = commands(waitingFor: "setup")

        let cleanedUp = expectation(description: "cleanup completes")
        Formbricks.cleanup(waitForOperations: true) {
            XCTAssertTrue(Thread.isMainThread)
            cleanedUp.fulfill()
        }
        XCTAssertFalse(Formbricks.isInitialized, "a setup right after cleanup is not refused")
        setUpSdk()
        wait(for: [cleanedUp], timeout: eventTimeout)

        let received = logs.received
        let cleanup = received.firstIndex { $0["name"] as? String == "cleanup" }
        let stop = received.firstIndex { $0["type"] as? String == "stop" }
        XCTAssertEqual(
            received.first { $0["name"] as? String == "cleanup" }?["args"] as? NSDictionary, ["waitForOperations": true]
        )
        XCTAssertNotNil(cleanup)
        XCTAssertNotNil(stop)
        if let cleanup, let stop { XCTAssertLessThan(cleanup, stop) }

        // The setup made during the cleanup reached a new copy: a second `start`, then its `setup`.
        waitUntil("the second copy started and got setup") {
            self.logs.received.filter { $0["type"] as? String == "start" }.count == 2
                && self.logs.receivedCommands.filter { $0.name == "setup" }.count == 2
        }
        let afterRestart = logs.received
        let restart = afterRestart.indices.last { afterRestart[$0]["type"] as? String == "start" }
        XCTAssertLessThan(try XCTUnwrap(stop), try XCTUnwrap(restart), "the old copy stops before the new one starts")
        XCTAssertEqual(Formbricks.shell.currentState, .ready)
    }

    func testCleanupBeforeSetupCompletesAtOnce() {
        let done = expectation(description: "cleanup completes")
        Formbricks.cleanup { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
    }

    // MARK: - SDK Core that fails

    /// A copy that throws while it loads: one error, every call ends as not set up, no crash, and the
    /// next setup tries again.
    func testABrokenCopyEndsEveryCallAndRetriesOnTheNextSetup() {
        useShell(source: RecordingSdkCore.source("throw new Error('boom');"))
        setUpSdk()
        let done = expectation(description: "track completes")
        Formbricks.track("action") { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)

        XCTAssertEqual(Formbricks.shell.currentState, .broken)
        let errors = logs.messages(at: .error)
        XCTAssertEqual(errors.filter { $0.contains("could not start") }.count, 1, "one error for the broken copy")
        XCTAssertTrue(errors.contains { $0.contains("boom") })

        // The next setup loads again, without `force`.
        setUpSdk()
        waitUntil("the second load failed too") {
            self.logs.messages(at: .error).filter { $0.contains("could not start") }.count == 2
        }
    }
}
