import CryptoKit
import XCTest

@testable import FormbricksSDK

/// The shell's side of the bridge, message by message (spec sections 3, 5 and 7). The conformance
/// script covers the same rules end to end; these pin each one on its own.
final class SdkCoreShellTests: XCTestCase {
    private static let appUrl = "https://app.formbricks.test"

    private static let puppetCore = PuppetSdkCore.script

    private let logs = LogRecorder()
    private let storage = InMemorySdkCoreStorage()
    private let presenter = FakeSurveyPresenter()
    private var shell: SdkCoreShell?

    override func tearDown() {
        shell?.shutDown()
        shell = nil
        super.tearDown()
    }

    private func startShell(
        _ code: String = puppetCore, logLevel: LogLevel = .debug, readyTimeout: TimeInterval = 10,
        surveyRenderTimeout: TimeInterval = 15, preferredLanguages: [String] = []
    ) -> SdkCoreShell {
        let shell = SdkCoreShell.forTesting(
            source: RecordingSdkCore.source(code), storage: storage, presenter: presenter, logs: logs,
            readyTimeout: readyTimeout, surveyRenderTimeout: surveyRenderTimeout,
            preferredLanguages: preferredLanguages)
        shell.start(appUrl: Self.appUrl, logLevel: logLevel)
        self.shell = shell
        return shell
    }

    /// Makes the puppet send `messages` and waits until it has.
    private func puppetSends(_ messages: [[String: Any]], through shell: SdkCoreShell) {
        XCTAssertEqual(callAndWait(shell, "send", args: ["messages": messages]), .ok)
    }

    private func sentToCore(ofType type: String) -> [[String: Any]] {
        logs.received.filter { $0["type"] as? String == type }
    }

    // MARK: - start

    /// The `start` message matches the committed monorepo fixture for this release exactly.
    func testTheStartMessageMatchesTheCommittedFixture() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "shell-start-ios-2.4.0", withExtension: "json"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary)

        _ = startShell(logLevel: .error)
        waitUntil("start was sent") { !self.sentToCore(ofType: "start").isEmpty }

        XCTAssertEqual(sentToCore(ofType: "start").first as NSDictionary?, fixture)
        XCTAssertEqual(fixture["sdkVersion"] as? String, SdkCoreStartMessage.sdkVersion)
    }

    /// verbose/debug → debug, info → info, warning → warn, error/none → error.
    func testTheLogSettingMapsOntoSdkCoreLevels() {
        let mapped = [LogLevel.verbose, .debug, .info, .warning, .error, .none].map(SdkCoreStartMessage.coreLogLevel)
        XCTAssertEqual(mapped, ["debug", "debug", "info", "warn", "error", "error"])
    }

    /// What SDK Core saved last comes back as `start.saved`, and `oldSdkData` only comes with a migration
    /// (`OldSdkMigrationTests`).
    func testSavedDataComesBackAtStart() throws {
        storage.save(#"{"workspaceId":"ws"}"#)
        _ = startShell()
        waitUntil("start was sent") { !self.sentToCore(ofType: "start").isEmpty }
        let start = try XCTUnwrap(sentToCore(ofType: "start").first)
        XCTAssertEqual(start["saved"] as? String, #"{"workspaceId":"ws"}"#)
        XCTAssertNil(start["oldSdkData"])

        let message = SdkCoreStartMessage.make(saved: nil, oldSdkData: ["userId": "u-1"], logLevel: .info)
        XCTAssertEqual(message["oldSdkData"] as? NSDictionary, ["userId": "u-1"])
        XCTAssertTrue(message["saved"] is NSNull)
    }

    /// The device's languages go out as `start.preferredLanguages`, in order, as iOS gives them.
    func testPreferredLanguagesGoOutAtStart() throws {
        _ = startShell(preferredLanguages: ["fr-CH", "de-CH", "en"])
        waitUntil("start was sent") { !self.sentToCore(ofType: "start").isEmpty }
        let start = try XCTUnwrap(sentToCore(ofType: "start").first)
        XCTAssertEqual(start["preferredLanguages"] as? [String], ["fr-CH", "de-CH", "en"])
    }

    /// Repeats are dropped without case (the first one's text stays), and so are empty strings and `und`.
    func testPreferredLanguagesDropRepeatsEmptyAndUndTags() {
        let message = SdkCoreStartMessage.make(
            saved: nil, oldSdkData: nil, logLevel: .info,
            preferredLanguages: ["de-CH", "", "und", "en-US", "DE-ch", "UND", "pt-BR", "en-us"])
        XCTAssertEqual(message["preferredLanguages"] as? [String], ["de-CH", "en-US", "pt-BR"])
    }

    /// No languages means no key, never an empty list or a made-up default.
    func testNoPreferredLanguagesLeavesTheKeyOut() {
        for languages in [[], [""], ["", "und"]] {
            let message = SdkCoreStartMessage.make(
                saved: nil, oldSdkData: nil, logLevel: .info, preferredLanguages: languages)
            XCTAssertNil(message["preferredLanguages"], "\(languages)")
        }
        XCTAssertNil(SdkCoreStartMessage.make(saved: nil, oldSdkData: nil, logLevel: .info)["preferredLanguages"])
    }

    /// The shell's default reads the device's list.
    func testTheShellDefaultReadsTheDeviceLanguages() {
        let dependencies = SdkCoreShell.Dependencies(
            loader: FixedSdkCoreLoader(nil), storage: InMemorySdkCoreStorage(),
            transport: URLSessionSdkCoreTransport(configuration: StubURLProtocol.configuration()),
            presenter: FakeSurveyPresenter(), log: logs.record, onWorkspaceRefreshed: {})
        XCTAssertEqual(dependencies.preferredLanguages(), Locale.preferredLanguages)
    }

    /// After `ready`, one `info` line names the copy and the protocol.
    func testOneInfoLineAfterReady() {
        let shell = startShell()
        waitUntil("ready") { shell.currentState == .ready }
        XCTAssertEqual(
            logs.messages(at: .info).filter { $0.hasPrefix("SDK Core") }, ["SDK Core 0.0.0-puppet (test), protocol 1"])
    }

    // MARK: - The bundled copy

    /// CI checks the committed file against its recorded hash.
    func testTheBundledCopyMatchesItsRecordedHash() throws {
        let bundled = try XCTUnwrap(BundledSdkCore.load(), "the bundled copy ships in the SDK's resources")
        let digest = SHA256.hash(data: Data(bundled.code.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, bundled.sha256)
        XCTAssertEqual(bundled.kind, .bundled)
        XCTAssertFalse(bundled.version.isEmpty)
    }

    /// The real bundled SDK Core starts in JavaScriptCore and says so in one line.
    func testTheBundledCopyRunsInJavaScriptCore() throws {
        let bundled = try XCTUnwrap(BundledSdkCore.load())
        let shell = SdkCoreShell.forTesting(source: bundled, storage: storage, presenter: presenter, logs: logs)
        self.shell = shell
        shell.start(appUrl: Self.appUrl, logLevel: .debug)

        waitUntil("the bundled copy is ready") { shell.currentState == .ready }
        XCTAssertTrue(
            logs.messages(at: .info).contains("SDK Core \(bundled.version) (bundled), protocol 1"),
            "\(logs.messages(at: .info))")
        XCTAssertEqual(logs.messages(at: .error), [])
    }

    // MARK: - Failures

    func testNoReadyInTimeBreaksTheCopy() {
        let silent = "var formbricksSdkCore = { createSdkCore: function () { return { receive: function () {} }; } };"
        let shell = startShell(silent, readyTimeout: 0.3)
        let result = callAndWait(shell, "track", args: ["code": "a"])

        guard case .failure(let code, let message) = result else { return XCTFail("the call must fail") }
        XCTAssertEqual(code, "not_setup")
        XCTAssertTrue(message.contains("sent no ready"), message)
        XCTAssertEqual(shell.currentState, .broken)
        XCTAssertEqual(sentToCore(ofType: "stop").count, 1, "the copy is told to stop")
        XCTAssertEqual(sentToCore(ofType: "command").count, 0, "no call reaches a copy that never got ready")
    }

    func testAnotherProtocolIsRefused() {
        let other = """
            var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function (json) {
              if (JSON.parse(json).type === "start") {
                host.send(JSON.stringify({ type: "ready", protocol: 2, coreVersion: "2.0.0" }));
              }
            } }; } };
            """
        let shell = startShell(other)
        guard case .failure(let code, let message) = callAndWait(shell, "track", args: ["code": "a"]) else {
            return XCTFail("the call must fail")
        }
        XCTAssertEqual(code, "not_setup")
        XCTAssertTrue(message.contains("protocol 2"), message)
        XCTAssertEqual(sentToCore(ofType: "stop").count, 1)
        XCTAssertEqual(sentToCore(ofType: "command").count, 0)
    }

    /// A throw during `start` breaks the copy; a throw after `ready` is logged and the shell carries on.
    func testAThrowAfterReadyIsLoggedAndTheShellCarriesOn() {
        let shell = startShell()
        guard case .failure(_, let message) = callAndWait(shell, "throw") else {
            return XCTFail("a command SDK Core threw on still ends")
        }
        XCTAssertTrue(message.contains("thrown on purpose"), message)
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "a"]), .ok)
        XCTAssertEqual(shell.currentState, .ready)
    }

    func testAThrowDuringStartBreaksTheCopy() {
        let throwing = """
            var formbricksSdkCore = { createSdkCore: function () { return { receive: function () {
              throw new Error("start failed");
            } }; } };
            """
        let shell = startShell(throwing)
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "a"]).map(isNotSetup), true)
        XCTAssertEqual(shell.currentState, .broken)
        XCTAssertEqual(logs.messages(at: .error).filter { $0.contains("start failed") }.count, 1)
    }

    func testALogoutWaitingWhenTheCopyBreaksRemovesTheSavedState() {
        storage.save("user-1")
        let silent = "var formbricksSdkCore = { createSdkCore: function () { return { receive: function () {} }; } };"
        let shell = startShell(silent, readyTimeout: 0.3)

        XCTAssertEqual(callAndWait(shell, "logout").map(isNotSetup), true)
        XCTAssertEqual(shell.currentState, .broken)
        XCTAssertNil(storage.read())
    }

    func testALogoutWhileBrokenRemovesTheSavedStateAndSucceeds() {
        let silent = "var formbricksSdkCore = { createSdkCore: function () { return { receive: function () {} }; } };"
        let shell = startShell(silent, readyTimeout: 0.3)
        waitUntil("broken") { shell.currentState == .broken }
        storage.save("user-1")

        XCTAssertEqual(callAndWait(shell, "logout"), .ok)
        XCTAssertNil(storage.read())
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "a"]).map(isNotSetup), true)
    }

    private func isNotSetup(_ result: SdkCoreCommandResult) -> Bool {
        if case .failure(let code, _) = result { return code == "not_setup" }
        return false
    }

    // MARK: - Storage

    func testStorageMessagesAreAppliedInOrder() {
        let shell = startShell()
        puppetSends(
            [
                ["type": "storage.save", "value": "1"], ["type": "storage.remove"],
                ["type": "storage.save", "value": "2"],
            ], through: shell)
        XCTAssertEqual(storage.read(), "2")
        XCTAssertEqual(storage.operations, ["save", "remove", "save"])
    }

    /// Writes before `ready` wait for it: a refused copy changes nothing, an accepted one keeps its order.
    func testStorageWritesBeforeReadyWaitForIt() {
        let script = { (proto: Int) in
            """
            var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function (json) {
              var m = JSON.parse(json);
              if (m.type === "start") {
                host.send(JSON.stringify({ type: "storage.remove" }));
                host.send(JSON.stringify({ type: "storage.save", value: "early" }));
                host.send(JSON.stringify({ type: "ready", protocol: \(proto), coreVersion: "0.0.0" }));
              } else if (m.type === "command") {
                host.send(JSON.stringify({ type: "command.result", id: m.id, ok: true }));
              }
            } }; } };
            """
        }
        storage.save("saved")
        let refused = startShell(script(2))
        waitUntil("refused") { refused.currentState == .broken }
        XCTAssertEqual(storage.read(), "saved")
        refused.shutDown()

        let accepted = startShell(script(1))
        waitUntil("ready") { accepted.currentState == .ready }
        XCTAssertEqual(storage.read(), "early")
        XCTAssertEqual(storage.operations, ["save", "remove", "save"])
    }

    /// `formbricks-ios` in the Formbricks-only suite, and nothing in the app's `UserDefaults.standard`.
    func testTheStorageKeyLivesInTheFormbricksSuite() throws {
        let suite = try XCTUnwrap(UserDefaults(suiteName: "com.formbricks.sdk"))
        suite.removeObject(forKey: "formbricks-ios")
        // `save` also writes the migration marker. Left behind on a simulator, it makes a later
        // upgrade from the Old SDK skip the hand-over, so it goes back to how it was.
        let hadMarker = suite.object(forKey: "formbricks-ios-migrated") != nil
        addTeardownBlock {
            suite.removeObject(forKey: "formbricks-ios")
            if !hadMarker { suite.removeObject(forKey: "formbricks-ios-migrated") }
        }
        let storage = UserDefaultsSdkCoreStorage(log: logs.record)

        storage.save("saved by SDK Core")
        XCTAssertEqual(suite.string(forKey: "formbricks-ios"), "saved by SDK Core")
        XCTAssertNil(UserDefaults.standard.object(forKey: "formbricks-ios"))
        XCTAssertEqual(storage.read(), "saved by SDK Core")
        storage.remove()
        XCTAssertNil(suite.string(forKey: "formbricks-ios"))
    }

    // MARK: - HTTP

    func testOnlyTheAppUrlOriginIsAnsweredAndBodiesAreNeverLogged() throws {
        StubURLProtocol.answer { _, _ in
            .init(status: 200, headers: ["X-Answer": "yes"], body: Data("server body".utf8))
        }
        let shell = startShell()
        puppetSends(
            [
                [
                    "type": "http.request", "id": "same", "method": "POST", "url": "\(Self.appUrl)/api/v2/x",
                    "headers": ["content-type": "application/json"], "body": "secret request body", "timeoutMs": 10000,
                ],
                [
                    "type": "http.request", "id": "other", "method": "GET", "url": "https://elsewhere.test/api",
                    "headers": [String: String](), "timeoutMs": 10000,
                ],
            ], through: shell)
        waitUntil("both answered") { self.sentToCore(ofType: "http.response").count == 2 }

        let responses = Dictionary(
            uniqueKeysWithValues: sentToCore(ofType: "http.response").map { ($0["id"] as? String ?? "", $0) })
        XCTAssertEqual(responses["same"]?["status"] as? Int, 200)
        XCTAssertEqual(responses["same"]?["body"] as? String, "server body")
        XCTAssertEqual((responses["same"]?["headers"] as? [String: String])?["x-answer"], "yes", "names lower-case")
        XCTAssertEqual(responses["other"]?["error"] as? String, "network")
        XCTAssertEqual(StubURLProtocol.requests.map { $0.url?.host }, ["app.formbricks.test"])
        XCTAssertEqual(StubURLProtocol.requests.first?.httpMethod, "POST")
        XCTAssertTrue(logs.messages(at: .warning).contains { $0.contains("elsewhere.test") })

        let everything = logs.all.map(\.message).joined(separator: "\n")
        XCTAssertFalse(everything.contains("secret request body"))
        XCTAssertFalse(everything.contains("server body"))
    }

    /// SDK Core refuses a setup for another app URL while it runs, so the shell keeps answering the first one.
    func testAStartForAnotherAppUrlWhileRunningKeepsTheFirstOrigin() {
        StubURLProtocol.answer { _, _ in .init(status: 200, headers: [:], body: Data()) }
        let shell = startShell()
        waitUntil("ready") { shell.currentState == .ready }
        shell.start(appUrl: "https://other.formbricks.test", logLevel: .debug)
        puppetSends(
            [
                [
                    "type": "http.request", "id": "first", "method": "GET", "url": "\(Self.appUrl)/x",
                    "headers": [String: String](), "timeoutMs": 10000,
                ],
                [
                    "type": "http.request", "id": "other", "method": "GET", "url": "https://other.formbricks.test/x",
                    "headers": [String: String](), "timeoutMs": 10000,
                ],
            ], through: shell)
        waitUntil("both answered") { self.sentToCore(ofType: "http.response").count == 2 }

        let responses = Dictionary(
            uniqueKeysWithValues: sentToCore(ofType: "http.response").map { ($0["id"] as? String ?? "", $0) })
        XCTAssertEqual(responses["first"]?["status"] as? Int, 200)
        XCTAssertEqual(responses["other"]?["error"] as? String, "network")
        XCTAssertEqual(StubURLProtocol.requests.map { $0.url?.host }, ["app.formbricks.test"])
    }

    func testANetworkFailureIsANetworkError() {
        StubURLProtocol.answer { _, _ in nil }
        let shell = startShell()
        puppetSends(
            [
                [
                    "type": "http.request", "id": "r", "method": "GET", "url": "\(Self.appUrl)/x", "headers": [:],
                    "timeoutMs": 1000,
                ]
            ],
            through: shell)
        waitUntil("answered") { !self.sentToCore(ofType: "http.response").isEmpty }
        XCTAssertEqual(sentToCore(ofType: "http.response").first?["error"] as? String, "network")
    }

    func testARedirectIsFollowedOnlyOnTheSameOrigin() throws {
        let transport = URLSessionSdkCoreTransport()
        let task = URLSession(configuration: .ephemeral).dataTask(with: try XCTUnwrap(URL(string: "\(Self.appUrl)/a")))
        let response = try XCTUnwrap(
            HTTPURLResponse(
                url: try XCTUnwrap(task.originalRequest?.url), statusCode: 302, httpVersion: nil, headerFields: nil))
        func followed(to target: String) throws -> URLRequest? {
            var followed: URLRequest?
            transport.urlSession(
                .shared, task: task, willPerformHTTPRedirection: response,
                newRequest: URLRequest(url: try XCTUnwrap(URL(string: target)))
            ) { followed = $0 }
            return followed
        }
        XCTAssertEqual(try followed(to: "\(Self.appUrl)/b")?.url?.absoluteString, "\(Self.appUrl)/b")
        XCTAssertNil(try followed(to: "https://elsewhere.test/b"))
    }

    func testOrigins() {
        XCTAssertEqual(SdkCoreOrigin("https://A.example.com/path"), SdkCoreOrigin("https://a.example.com:443"))
        XCTAssertNotEqual(SdkCoreOrigin("https://a.example.com"), SdkCoreOrigin("http://a.example.com"))
        XCTAssertNotEqual(SdkCoreOrigin("https://a.example.com"), SdkCoreOrigin("https://a.example.com:8443"))
        XCTAssertNil(SdkCoreOrigin("file:///etc/passwd"))
    }

    // MARK: - Surveys

    private let props = SurveyProps.sample(appUrl: SdkCoreShellTests.appUrl)
    private lazy var show1: [String: Any] = ["type": "survey.show", "id": "show-1", "props": props]
    private lazy var show2: [String: Any] = ["type": "survey.show", "id": "show-2", "props": props]

    private func ends(of id: String) -> [[String: Any]] {
        logs.received.filter {
            ($0["type"] as? String == "survey.closed" || $0["type"] as? String == "survey.failed")
                && $0["id"] as? String == id
        }
    }

    /// The props reach the presenter unchanged; a second show while one is open is `busy`.
    func testAShowIsPresentedAndASecondOneIsBusy() {
        let shell = startShell()
        puppetSends([show1, show2], through: shell)
        waitUntil("presented") { self.presenter.presentedProps.count == 1 && !self.ends(of: "show-2").isEmpty }

        XCTAssertEqual(presenter.presentedProps.first as NSDictionary?, props as NSDictionary)
        XCTAssertEqual(ends(of: "show-2").first?["reason"] as? String, "busy")
        XCTAssertTrue(ends(of: "show-1").isEmpty)
    }

    /// The page loads the renderer from `appUrl`, so a show for another origin fails and never presents.
    func testAShowForAnotherOriginFails() {
        let shell = startShell()
        let foreign = SurveyProps.sample(appUrl: "https://elsewhere.test")
        puppetSends([["type": "survey.show", "id": "show-1", "props": foreign]], through: shell)
        waitUntil("failed") { !self.ends(of: "show-1").isEmpty }
        XCTAssertEqual(ends(of: "show-1").first?["type"] as? String, "survey.failed")
        XCTAssertTrue(presenter.presentedProps.isEmpty)
    }

    /// Exactly one end per show, whoever closes it first, and none for a show never sent.
    func testEveryShowEndsExactlyOnce() {
        let shell = startShell()
        puppetSends([show1], through: shell)
        waitUntil("presented") { self.presenter.presentedProps.count == 1 }

        presenter.send(.displayCreated)
        presenter.send(.responseCreated(responseId: "response-1"))
        presenter.send(.closed)
        presenter.send(.failed(reason: "late"))
        puppetSends(
            [["type": "survey.close", "id": "show-1"], ["type": "survey.close", "id": "never-sent"]], through: shell)
        waitUntil("closed") { !self.ends(of: "show-1").isEmpty }
        _ = callAndWait(shell, "track", args: ["code": "settle"])

        XCTAssertEqual(ends(of: "show-1").map { $0["type"] as? String }, ["survey.closed"])
        XCTAssertTrue(ends(of: "never-sent").isEmpty)
        XCTAssertEqual(sentToCore(ofType: "survey.displayCreated").first?["id"] as? String, "show-1")
        XCTAssertEqual(sentToCore(ofType: "survey.responseCreated").first?["responseId"] as? String, "response-1")
        waitUntil("dismissed") { self.presenter.dismissCount >= 1 }

        // Not busy any more.
        puppetSends([show2], through: shell)
        waitUntil("the next show is presented") { self.presenter.presentedProps.count == 2 }
        XCTAssertTrue(ends(of: "show-2").isEmpty)
    }

    /// A save can return after the respondent closed the survey. SDK Core still counts it for that show.
    func testADisplayOrResponseAfterTheCloseStillReachesSdkCore() {
        let shell = startShell()
        puppetSends([show1], through: shell)
        waitUntil("presented") { self.presenter.presentedProps.count == 1 }
        presenter.send(.closed)
        waitUntil("closed") { !self.ends(of: "show-1").isEmpty }

        presenter.send(.displayCreated)
        presenter.send(.responseCreated(responseId: "response-1"))
        _ = callAndWait(shell, "track", args: ["code": "settle"])

        XCTAssertEqual(sentToCore(ofType: "survey.displayCreated").map { $0["id"] as? String }, ["show-1"])
        let responses = sentToCore(ofType: "survey.responseCreated")
        XCTAssertEqual(responses.map { $0["id"] as? String }, ["show-1"])
        XCTAssertEqual(responses.first?["responseId"] as? String, "response-1")
    }

    /// An event from a show of an engine that has gone never reaches the next one.
    func testAnEventFromBeforeAResetIsDropped() {
        let shell = startShell()
        puppetSends([show1], through: shell)
        waitUntil("presented") { self.presenter.presentedProps.count == 1 }
        let cleanedUp = expectation(description: "cleaned up")
        shell.cleanup(waitForOperations: false) { cleanedUp.fulfill() }
        wait(for: [cleanedUp], timeout: eventTimeout)
        shell.start(appUrl: Self.appUrl, logLevel: .debug)
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "ready"]), .ok)

        presenter.send(.displayCreated)
        presenter.send(.responseCreated(responseId: "response-1"))
        presenter.send(.finished(responseId: "response-1"))
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "settle"]), .ok)

        for type in ["survey.displayCreated", "survey.responseCreated", "survey.finished"] {
            XCTAssertTrue(sentToCore(ofType: type).isEmpty, type)
        }
    }

    func testARendererThatFailsEndsTheShowAsFailed() {
        presenter.failsEveryShow = true
        let shell = startShell()
        puppetSends([show1], through: shell)
        waitUntil("failed") { !self.ends(of: "show-1").isEmpty }
        XCTAssertEqual(ends(of: "show-1").first?["type"] as? String, "survey.failed")
        XCTAssertEqual(ends(of: "show-1").first?["reason"] as? String, "load error")
    }

    /// A renderer that never reports `rendered` ends the show as failed, once, and takes it off screen.
    func testAShowThatNeverRendersEndsAsFailed() {
        let shell = startShell(surveyRenderTimeout: 0.2)
        puppetSends([show1], through: shell)
        waitUntil("timed out") { !self.ends(of: "show-1").isEmpty }
        waitUntil("dismissed") { self.presenter.dismissCount == 1 }

        presenter.send(.closed)
        _ = callAndWait(shell, "track", args: ["code": "settle"])
        XCTAssertEqual(ends(of: "show-1").map { $0["type"] as? String }, ["survey.failed"])
        XCTAssertEqual(ends(of: "show-1").first?["reason"] as? String, "the survey did not render within 0.2 s")
    }

    /// Once the page reports `rendered`, the timer is off: the show stays open until it is closed.
    func testARenderedShowDoesNotTimeOut() {
        let shell = startShell(surveyRenderTimeout: 2)
        puppetSends([show1], through: shell)
        waitUntil("presented") { self.presenter.presentedProps.count == 1 }
        presenter.send(.rendered)

        // Queued on the shell's queue behind the timer's deadline, so the timer has had its turn.
        let pastDeadline = expectation(description: "past the render deadline")
        shell.queue.asyncAfter(deadline: .now() + 2.5) { pastDeadline.fulfill() }
        wait(for: [pastDeadline], timeout: eventTimeout)
        XCTAssertTrue(ends(of: "show-1").isEmpty)

        presenter.send(.closed)
        waitUntil("closed") { !self.ends(of: "show-1").isEmpty }
        XCTAssertEqual(ends(of: "show-1").map { $0["type"] as? String }, ["survey.closed"])
    }

    func testCloseAndUpdateReachThePresenter() {
        let shell = startShell()
        puppetSends([show1, ["type": "survey.update", "id": "show-1", "appearance": "dark"]], through: shell)
        waitUntil("updated") { self.presenter.updatedAppearances == ["dark"] }

        puppetSends([["type": "survey.close", "id": "show-1"]], through: shell)
        waitUntil("closed and dismissed") { self.ends(of: "show-1").count == 1 && self.presenter.dismissCount == 1 }
    }

    // MARK: - Unknown messages

    func testUnknownMessagesAndFieldsAreIgnored() {
        let shell = startShell()
        puppetSends(
            [
                ["type": "something.new", "id": "x"],
                ["type": "command.result", "id": "never-sent", "ok": true],
                ["type": "log", "level": "info", "message": "still here", "extra": 1],
            ], through: shell)
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "a"]), .ok)
        XCTAssertTrue(logs.messages(at: .info).contains("still here"))
    }

    // MARK: - The queue before ready

    func testOnlyTheNewestHundredCallsWaitForReady() {
        let slowReady = """
            var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function (json) {
              var m = JSON.parse(json);
              if (m.type === "start") {
                setTimeout(function () {
                  host.send(JSON.stringify({ type: "ready", protocol: 1, coreVersion: "0.0.0-slow" }));
                }, 300);
              } else if (m.type === "command") {
                host.send(JSON.stringify({ type: "command.result", id: m.id, ok: true }));
              }
            } }; } };
            """
        let shell = startShell(slowReady)
        let answers = MessageCollector()
        let all = expectation(description: "every call answered")
        all.expectedFulfillmentCount = 103
        for call in 1...103 {
            shell.call("track", args: ["code": "\(call)"]) { result in
                answers.append(result == .ok ? "ok \(call)" : "dropped \(call)")
                all.fulfill()
            }
        }
        wait(for: [all], timeout: eventTimeout)

        XCTAssertEqual(answers.messages.filter { $0.hasPrefix("dropped") }, ["dropped 1", "dropped 2", "dropped 3"])
        XCTAssertEqual(
            sentToCore(ofType: "command").map { ($0["args"] as? [String: Any])?["code"] as? String },
            (4...103).map { "\($0)" })
        XCTAssertEqual(logs.messages(at: .warning).filter { $0.hasPrefix("Dropped") }.count, 3)
    }

    /// A cleanup that doesn't wait drops the calls still waiting for `ready`, as 2.3 cancelled its queue;
    /// only the cleanup reaches SDK Core, which logs the user out.
    func testACleanupThatDoesNotWaitDropsTheCallsWaitingForReady() {
        let (answers, commands) = cleanUpBeforeReady(waitForOperations: false)
        XCTAssertEqual(answers, ["failed setup", "failed track"])
        XCTAssertEqual(commands, ["cleanup"])
    }

    func testACleanupThatWaitsSendsTheCallsWaitingForReadyFirst() {
        let (answers, commands) = cleanUpBeforeReady(waitForOperations: true)
        XCTAssertEqual(answers, ["ok setup", "ok track"])
        XCTAssertEqual(commands, ["setup", "track", "cleanup"])
    }

    /// Calls `setup` and `track`, then `cleanup`, all before a slow `ready`. Returns how the two calls
    /// ended and the commands SDK Core got.
    private func cleanUpBeforeReady(waitForOperations: Bool) -> (answers: [String], commands: [String]) {
        let slowReady = """
            var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function (json) {
              var m = JSON.parse(json);
              if (m.type === "start") {
                setTimeout(function () {
                  host.send(JSON.stringify({ type: "ready", protocol: 1, coreVersion: "0.0.0-slow" }));
                }, 300);
              } else if (m.type === "command") {
                host.send(JSON.stringify({ type: "command.result", id: m.id, ok: true }));
              }
            } }; } };
            """
        let shell = startShell(slowReady)
        let answers = MessageCollector()
        let done = expectation(description: "cleaned up")
        done.expectedFulfillmentCount = 3
        for name in ["setup", "track"] {
            shell.call(name) { result in
                answers.append(result == .ok ? "ok \(name)" : "failed \(name)")
                done.fulfill()
            }
        }
        shell.cleanup(waitForOperations: waitForOperations) { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
        return (answers.messages, sentToCore(ofType: "command").compactMap { $0["name"] as? String })
    }
}
