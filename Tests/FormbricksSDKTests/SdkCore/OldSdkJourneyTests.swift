import XCTest

@testable import FormbricksSDK

/// The storage migration with the real bundled SDK Core, through the public API: what the released 2.3
/// SDK saved (the captured `old-sdk-2.3-*.plist` fixtures) still decides which survey shows after the
/// update. The upgrade journey on a device (install the 2.3 Playground, install this build over it) is
/// manual; see `e2e/`.
final class OldSdkJourneyTests: XCTestCase {
    private typealias Server = BundledSdkCoreJourneyTests

    private let logs = LogRecorder()
    private let storage = InMemorySdkCoreStorage()
    private let presenter = FakeSurveyPresenter()
    private var oldDefaults: UserDefaults!
    private var oldSuiteName = ""
    private let lock = NSLock()
    private var userBodies: [[String: Any]] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        oldSuiteName = "test.old-sdk.\(UUID().uuidString)"
        oldDefaults = try XCTUnwrap(UserDefaults(suiteName: oldSuiteName))
        StubURLProtocol.answer { [weak self] request, body in self?.answer(request, body) }
    }

    override func tearDown() {
        Formbricks.cleanup()
        Formbricks.shell.shutDown()
        Formbricks.shell = Formbricks.makeLiveShell()
        oldDefaults.removePersistentDomain(forName: oldSuiteName)
        super.tearDown()
    }

    /// An anonymous user saw "show once" on 2.3: it stays hidden, the history is saved in the same order
    /// with the same dates, and no `/user` call is made.
    func testAMigratedShowOnceSurveyStaysHidden() throws {
        try useShell(withFixture: "old-sdk-2.3-anonymous")
        setUpFormbricks()

        track("checkout")
        XCTAssertEqual(presenter.presentedProps.count, 0)
        XCTAssertEqual(sentUsers.count, 0)

        let saved = try savedUser()
        XCTAssertNil(saved["expiresAt"] as? String)
        let data = try XCTUnwrap(saved["data"] as? [String: Any])
        XCTAssertEqual(
            data["displays"] as? NSArray, OldSdkMigrationTests.anonymousOldSdkData["displays"] as? NSArray)
        XCTAssertEqual(data["responses"] as? [String], ["survey-multiple"])
        XCTAssertEqual(data["lastDisplayAt"] as? String, "2026-12-03T06:59:32.482Z")
        XCTAssertEqual(logs.messages(at: .error), [])
    }

    /// An identified user carries over expired, so the first setup syncs `/user` for them at once, even
    /// when the app sets no user id.
    func testAnIdentifiedUserSyncsUserOnTheFirstSetup() throws {
        try useShell(withFixture: "old-sdk-2.3-identified")
        setUpFormbricks()

        waitUntil("the user is synced") { !self.sentUsers.isEmpty }
        XCTAssertEqual(sentUsers.first?["userId"] as? String, "user-123")
    }

    /// The live wiring, with the 2.3 keys in the app's real `UserDefaults.standard`: a whole session
    /// (setup, a save, a track, logout) adds and changes nothing there; it only removes old keys.
    func testNothingNewIsWrittenToStandardUserDefaults() throws {
        let standard = UserDefaults.standard
        let fixture = try OldSdkMigrationTests.fixture("old-sdk-2.3-anonymous")
        let suite = try XCTUnwrap(UserDefaults(suiteName: UserDefaultsSdkCoreStorage.suiteName))
        let newKeys = [UserDefaultsSdkCoreStorage.key, UserDefaultsSdkCoreStorage.markerKey]
        newKeys.forEach(suite.removeObject(forKey:))
        for (key, value) in fixture { standard.set(value, forKey: key) }
        addTeardownBlock {
            // Stopped first, so nothing saves into the Formbricks suite after it is cleared.
            Formbricks.isInitialized = false
            Formbricks.shell.shutDown()
            fixture.keys.forEach(standard.removeObject(forKey:))
            newKeys.forEach(suite.removeObject(forKey:))
        }
        let before = standard.dictionaryRepresentation() as NSDictionary

        Formbricks.shell = Formbricks.makeLiveShell(
            transport: URLSessionSdkCoreTransport(configuration: StubURLProtocol.configuration()))
        setUpFormbricks()
        waitUntil("SDK Core saved") { suite.string(forKey: UserDefaultsSdkCoreStorage.key) != nil }
        track("checkout")
        let loggedOut = expectation(description: "logout reached SDK Core")
        Formbricks.shell.call("logout") { _ in loggedOut.fulfill() }
        wait(for: [loggedOut], timeout: eventTimeout)

        let after = standard.dictionaryRepresentation() as NSDictionary
        // The simulator can write its own keyboard settings into the global domain mid-test; the SDK never writes there.
        let systemKeys = Set((standard.persistentDomain(forName: UserDefaults.globalDomain) ?? [:]).keys)
        for case let key as String in after.allKeys where !systemKeys.contains(key) {
            XCTAssertEqual(after[key] as? NSObject, before[key] as? NSObject, "\(key) was written")
        }
        XCTAssertNil(standard.object(forKey: "workspaceResponseObjectKey"))
        XCTAssertNil(standard.object(forKey: "displaysKey"), "logout clears the old user keys")
        XCTAssertEqual(standard.object(forKey: "host.onboardingDone") as? Bool, true)
        XCTAssertNotNil(suite.string(forKey: UserDefaultsSdkCoreStorage.key))
        XCTAssertEqual(suite.object(forKey: UserDefaultsSdkCoreStorage.markerKey) as? Bool, true)
    }

    // MARK: - Helpers

    private func useShell(withFixture name: String) throws {
        oldDefaults.setPersistentDomain(try OldSdkMigrationTests.fixture(name), forName: oldSuiteName)
        Formbricks.shell = SdkCoreShell.forTesting(
            source: try XCTUnwrap(BundledSdkCore.load()), storage: storage, presenter: presenter, logs: logs,
            migration: OldSdkMigration(storage: storage, oldDefaults: oldDefaults, log: logs.record),
            onWorkspaceRefreshed: Formbricks.postWorkspaceRefreshed)
        Formbricks.cleanup()
    }

    private func setUpFormbricks() {
        let refreshed = expectation(forNotification: .workspaceRefreshed, object: nil)
        Formbricks.setup(
            with: FormbricksConfig.Builder(appUrl: Server.appUrl, workspaceId: Server.workspaceId)
                .setLogLevel(.debug).build())
        wait(for: [refreshed], timeout: eventTimeout)
    }

    private func track(_ action: String) {
        let done = expectation(description: "track \(action) completes")
        Formbricks.track(action) { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
    }

    private func savedUser() throws -> [String: Any] {
        let saved = try XCTUnwrap(storage.read())
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(saved.utf8)) as? [String: Any])
        return try XCTUnwrap(json["user"] as? [String: Any])
    }

    private var sentUsers: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return userBodies
    }

    /// The journey's workspace, plus `/user` answered with the user it was sent.
    private func answer(_ request: URLRequest, _ body: Data) -> StubURLProtocol.Reply? {
        guard request.url?.path == "/api/v2/client/\(Server.workspaceId)/user" else {
            return Server.server(request, body)
        }
        let sent = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        lock.lock()
        userBodies.append(sent)
        lock.unlock()
        let state: [String: Any] = [
            "expiresAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600)),
            "data": [
                "userId": sent["userId"] ?? NSNull(), "contactId": "contact-123", "segments": ["segment-a"],
                "displays": [Any](), "responses": [Any](), "lastDisplayAt": NSNull(),
            ],
        ]
        return .init(
            status: 200, headers: ["Content-Type": "application/json"],
            body: Server.encode(["data": ["state": state]]))
    }
}
