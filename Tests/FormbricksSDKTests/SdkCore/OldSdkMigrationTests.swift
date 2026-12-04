import XCTest

@testable import FormbricksSDK

/// The storage migration (spec section 4, ENG-7625): what the released 2.3 SDK saved in the app's
/// `UserDefaults.standard` reaches SDK Core once, as `start.oldSdkData`.
///
/// The `old-sdk-2.3-*.plist` fixtures are what the 2.3 SDK wrote: release/2.3 at d1cf4f3 (2.3.1) ran in
/// the iOS simulator, through its own `Formbricks.setup`, `UserManager.onDisplay`/`onResponse` and a
/// mocked `/user` answer, and its keys were dumped as they were stored. `old-sdk-2.3-broken.plist` is
/// the anonymous capture with values damaged by hand, plus the pre-2.0 `environmentResponseObjectKey`.
final class OldSdkMigrationTests: XCTestCase {
    private static let appUrl = "https://app.formbricks.test"
    private static let userKeys = [
        "userIdKey", "contactIdKey", "segmentsKey", "displaysKey", "responsesKey", "lastDisplayedAtKey",
        "expiresAtKey",
    ]
    private static let hostKey = "host.onboardingDone"

    /// The anonymous capture as SDK Core must receive it: same displays in the same order, the dates
    /// as written, and `lastDisplayedAtKey` (seconds) as the ISO date of the last display.
    static let anonymousOldSdkData: NSDictionary = [
        "displays": [
            ["surveyId": "survey-once", "createdAt": "2026-12-03T06:59:31.966Z"],
            ["surveyId": "survey-multiple", "createdAt": "2026-12-03T06:59:32.225Z"],
            ["surveyId": "survey-once", "createdAt": "2026-12-03T06:59:32.482Z"],
        ],
        "responses": ["survey-multiple"],
        "lastDisplayAt": "2026-12-03T06:59:32.482Z",
    ]

    private let logs = LogRecorder()
    private var oldDefaults: UserDefaults!
    private var oldSuiteName = ""
    private var shell: SdkCoreShell?

    override func setUpWithError() throws {
        try super.setUpWithError()
        oldSuiteName = "test.old-sdk.\(UUID().uuidString)"
        oldDefaults = try XCTUnwrap(UserDefaults(suiteName: oldSuiteName))
    }

    override func tearDown() {
        shell?.shutDown()
        shell = nil
        oldDefaults.removePersistentDomain(forName: oldSuiteName)
        super.tearDown()
    }

    // MARK: - Reading the old keys

    func testAnonymousHistoryCarriesOverInTheSameOrderWithExactDates() throws {
        try loadFixture("old-sdk-2.3-anonymous")
        let data = migration().handOver()
        XCTAssertEqual(data as NSDictionary?, Self.anonymousOldSdkData)
        XCTAssertEqual(logs.messages(at: .warning), [])
    }

    /// The `/user` history and a display shown on the device after it, without the old `expiresAt`.
    func testAnIdentifiedUserCarriesOver() throws {
        try loadFixture("old-sdk-2.3-identified")
        let data = migration().handOver()
        let expected: NSDictionary = [
            "userId": "user-123",
            "contactId": "contact-123",
            "segments": ["segment-a", "segment-b"],
            "displays": [
                ["surveyId": "survey-once", "createdAt": "2026-11-20T08:00:01.250Z"],
                ["surveyId": "survey-multiple", "createdAt": "2026-11-28T09:15:42.120Z"],
                ["surveyId": "survey-local", "createdAt": "2026-12-03T06:59:33.026Z"],
            ],
            "responses": ["survey-multiple"],
            "lastDisplayAt": "2026-12-03T06:59:33.026Z",
        ]
        XCTAssertEqual(data as NSDictionary?, expected)
    }

    /// Each value that doesn't decode is left out with one `warn` naming its key, never its value; the
    /// rest still comes over.
    func testABrokenValueIsSkippedWithAWarning() throws {
        try loadFixture("old-sdk-2.3-broken")
        let data = migration().handOver()
        XCTAssertEqual(data as NSDictionary?, ["userId": "user-broken", "responses": ["survey-multiple"]])

        let warnings = logs.messages(at: .warning)
        XCTAssertEqual(warnings.count, 3, "\(warnings)")
        for key in ["displaysKey", "lastDisplayedAtKey", "segmentsKey"] {
            XCTAssertEqual(warnings.filter { $0.contains(key) }.count, 1, "\(key) in \(warnings)")
        }
        XCTAssertFalse(warnings.contains { $0.contains("user-broken") || $0.contains("yesterday") })
    }

    /// A display time the 2.3 formatter wrote under the device's locale (it had no fixed locale) is read
    /// back the same way and handed over as an ISO date; one that can't be read at all is dropped.
    func testDisplayTimesAreHandedOverAsIsoDates() throws {
        oldDefaults.set(
            #"[{"surveyId":"a","createdAt":"2026-11-20T08:00:01Z"},{"surveyId":"b","createdAt":"not a date"}]"#,
            forKey: "displaysKey")
        let data = migration().handOver()
        XCTAssertEqual(
            data as NSDictionary?, ["displays": [["surveyId": "a", "createdAt": "2026-11-20T08:00:01.000Z"]]])
        XCTAssertEqual(logs.messages(at: .warning).count, 1)
    }

    /// 2.3 saved a `/user` answer without displays as the JSON `null`, and read 0 as "never shown":
    /// no history, and nothing broken.
    func testDisplaysSavedAsNullAndALastDisplayOfZeroAreNoHistory() {
        oldDefaults.set("null", forKey: "displaysKey")
        oldDefaults.set(0.0, forKey: "lastDisplayedAtKey")
        XCTAssertNil(migration().handOver())
        XCTAssertEqual(logs.messages(at: .warning), [])
    }

    func testNothingIsHandedOverOnAFreshInstall() {
        XCTAssertNil(migration().handOver())
    }

    // MARK: - Old keys

    func testOldWorkspaceKeysAreDeletedAndOldUserKeysStayUnchanged() throws {
        let fixture = try loadFixture("old-sdk-2.3-broken")
        _ = migration().handOver()

        XCTAssertNil(oldDefaults.object(forKey: "workspaceResponseObjectKey"))
        XCTAssertNil(oldDefaults.object(forKey: "environmentResponseObjectKey"))
        for key in Self.userKeys {
            XCTAssertEqual(oldDefaults.object(forKey: key) as? NSObject, fixture[key] as? NSObject, key)
        }
        XCTAssertEqual(oldDefaults.object(forKey: Self.hostKey) as? Bool, true)
    }

    func testClearingTheOldUserLeavesTheAppsOwnKeys() throws {
        try loadFixture("old-sdk-2.3-identified")
        migration().clearOldUserKeys()
        for key in Self.userKeys {
            XCTAssertNil(oldDefaults.object(forKey: key), key)
        }
        XCTAssertEqual(oldDefaults.object(forKey: Self.hostKey) as? Bool, true)
    }

    // MARK: - Trigger and marker

    /// Saved data wins: no handover, and the old keys are left alone.
    func testNoHandOverWhenSavedDataExists() throws {
        try loadFixture("old-sdk-2.3-anonymous")
        let storage = InMemorySdkCoreStorage(#"{"workspaceId":"ws"}"#)
        XCTAssertNil(migration(storage: storage).handOver())
        XCTAssertNotNil(oldDefaults.object(forKey: "workspaceResponseObjectKey"))
    }

    /// The marker sits next to `formbricks-ios`, is written by the first save and never removed.
    func testTheMarkerIsWrittenByTheFirstSaveAndNeverRemoved() throws {
        let suiteName = "test.formbricks.sdk.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { suite.removePersistentDomain(forName: suiteName) }
        let storage = UserDefaultsSdkCoreStorage(suiteName: suiteName, log: logs.record)

        XCTAssertFalse(storage.hasMigrationMarker)
        storage.save("saved by SDK Core")
        XCTAssertTrue(storage.hasMigrationMarker)
        XCTAssertEqual(suite.object(forKey: "formbricks-ios-migrated") as? Bool, true)
        storage.remove()
        XCTAssertNil(storage.read())
        XCTAssertTrue(storage.hasMigrationMarker)
        XCTAssertNil(UserDefaults.standard.object(forKey: "formbricks-ios-migrated"))
    }

    /// Through the shell: the handover rides on `start`; an app killed before the first save hands the
    /// same data over again; after a save, a reset that removes the saved data doesn't bring it back.
    func testTheMarkerStopsASecondMigrationOnlyAfterTheFirstSave() throws {
        try loadFixture("old-sdk-2.3-anonymous")
        let suiteName = "test.formbricks.sdk.\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { suite.removePersistentDomain(forName: suiteName) }
        let storage = UserDefaultsSdkCoreStorage(suiteName: suiteName, log: logs.record)

        _ = startShell(storage: storage)
        XCTAssertEqual(try oldSdkData(ofStart: 1), Self.anonymousOldSdkData)
        shell?.shutDown()  // Killed before SDK Core saved anything.
        XCTAssertFalse(storage.hasMigrationMarker)

        let restarted = startShell(storage: storage)
        XCTAssertEqual(try oldSdkData(ofStart: 2), Self.anonymousOldSdkData)
        XCTAssertEqual(
            callAndWait(restarted, "send", args: ["messages": [["type": "storage.save", "value": "{}"]]]), .ok)
        XCTAssertTrue(storage.hasMigrationMarker)
        restarted.shutDown()

        // A reset that removes the saved data.
        storage.remove()
        _ = startShell(storage: storage)
        XCTAssertNil(try oldSdkData(ofStart: 3))
    }

    /// `logout` and `cleanup` (which logs out) clear the old user keys, so a rollback to 2.3 can't bring
    /// back a user who logged out.
    func testLogoutPassedThroughClearsTheOldUserKeys() throws {
        try loadFixture("old-sdk-2.3-identified")
        let shell = startShell(storage: InMemorySdkCoreStorage())
        waitUntil("ready") { shell.currentState == .ready }
        XCTAssertEqual(oldDefaults.string(forKey: "userIdKey"), "user-123")

        XCTAssertEqual(callAndWait(shell, "logout"), .ok)
        for key in Self.userKeys {
            XCTAssertNil(oldDefaults.object(forKey: key), key)
        }
        XCTAssertEqual(oldDefaults.object(forKey: Self.hostKey) as? Bool, true)
    }

    func testCleanupClearsTheOldUserKeys() throws {
        try loadFixture("old-sdk-2.3-identified")
        let shell = startShell(storage: InMemorySdkCoreStorage())
        waitUntil("ready") { shell.currentState == .ready }

        let done = expectation(description: "cleaned up")
        shell.cleanup(waitForOperations: false) { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
        XCTAssertNil(oldDefaults.object(forKey: "userIdKey"))
    }

    /// A `cleanup` before any setup leaves the old user alone: 2.3 didn't touch it then, and nothing has
    /// been handed over yet.
    func testCleanupBeforeSetupKeepsTheOldUserKeys() throws {
        try loadFixture("old-sdk-2.3-identified")
        let shell = SdkCoreShell.forTesting(
            source: RecordingSdkCore.source(PuppetSdkCore.script), logs: logs, migration: migration())
        self.shell = shell
        let done = expectation(description: "cleaned up")
        shell.cleanup(waitForOperations: false) { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
        XCTAssertEqual(oldDefaults.string(forKey: "userIdKey"), "user-123")
    }

    /// A setup ran even though SDK Core failed to start, so `cleanup` still logs the old user out.
    func testCleanupAfterAFailedStartClearsTheOldUserKeys() throws {
        try loadFixture("old-sdk-2.3-identified")
        let shell = SdkCoreShell.forTesting(source: nil, logs: logs, migration: migration())
        self.shell = shell
        shell.start(appUrl: Self.appUrl, logLevel: .debug)
        waitUntil("broken") { shell.currentState == .broken }

        let done = expectation(description: "cleaned up")
        shell.cleanup(waitForOperations: false) { done.fulfill() }
        wait(for: [done], timeout: eventTimeout)
        XCTAssertNil(oldDefaults.object(forKey: "userIdKey"))
    }

    // MARK: - Helpers

    private func migration(storage: SdkCoreStorage = InMemorySdkCoreStorage()) -> OldSdkMigration {
        OldSdkMigration(storage: storage, oldDefaults: oldDefaults, log: logs.record)
    }

    /// Loads a captured fixture into this test's stand-in for `UserDefaults.standard`.
    @discardableResult
    private func loadFixture(_ name: String) throws -> [String: Any] {
        let fixture = try Self.fixture(name)
        oldDefaults.setPersistentDomain(fixture, forName: oldSuiteName)
        return fixture
    }

    static func fixture(_ name: String) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "plist"))
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    private func startShell(storage: SdkCoreStorage) -> SdkCoreShell {
        let shell = SdkCoreShell.forTesting(
            source: RecordingSdkCore.source(PuppetSdkCore.script), storage: storage, logs: logs,
            migration: migration(storage: storage))
        shell.start(appUrl: Self.appUrl, logLevel: .debug)
        self.shell = shell
        return shell
    }

    /// `oldSdkData` of the `number`th `start` the shell sent in this test.
    private func oldSdkData(ofStart number: Int) throws -> NSDictionary? {
        let starts = { self.logs.received.filter { $0["type"] as? String == "start" } }
        waitUntil("start \(number) was sent") { starts().count >= number }
        let all = starts()
        XCTAssertEqual(all.count, number)
        return try XCTUnwrap(all.last)["oldSdkData"] as? NSDictionary
    }
}
