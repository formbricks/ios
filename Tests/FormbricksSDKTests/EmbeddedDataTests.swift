import XCTest

@testable import FormbricksSDK

/// The Embedded Data calls (ENG-1844 / ENG-2472). SDK Core keeps the bag, merges it, clears it on an
/// identity switch and snapshots it into the survey; these pin what the shell sends it: the four
/// scalars in their JSON form, `nil` as a removal, and nothing that would not encode.
final class EmbeddedDataTests: XCTestCase {
    private let logs = LogRecorder()

    override func setUp() {
        super.setUp()
        Formbricks.shell = SdkCoreShell.forTesting(source: RecordingSdkCore.source(), logs: logs)
        Formbricks.cleanup()
    }

    override func tearDown() {
        Formbricks.cleanup()
        Formbricks.shell.shutDown()
        Formbricks.shell = Formbricks.makeLiveShell()
        super.tearDown()
    }

    private func setUpSdk() {
        Formbricks.setup(
            with: FormbricksConfig.Builder(appUrl: "https://app.formbricks.com", workspaceId: "ws-1")
                .setLogLevel(.debug)
                .build())
    }

    private func sentCommands(_ name: String, count: Int) -> [[String: Any]] {
        waitUntil("\(count) \(name) calls reached SDK Core") {
            self.logs.receivedCommands.filter { $0.name == name }.count >= count
        }
        return logs.receivedCommands.filter { $0.name == name }.map(\.args)
    }

    func testEveryScalarIsSentInItsJsonForm() throws {
        setUpSdk()
        let signedUpAt = Date(timeIntervalSince1970: 1_787_000_000)

        Formbricks.setEmbeddedData([
            "plan": "pro",
            "seats": 25,
            "score": 9.5,
            "isTrial": false,
            "signedUpAt": .date(signedUpAt),
            "screen": nil,
        ])

        let data = try XCTUnwrap(sentCommands("setEmbeddedData", count: 1).first?["data"] as? [String: Any])
        XCTAssertEqual(data["plan"] as? String, "pro")
        XCTAssertEqual(data["seats"] as? Double, 25)
        XCTAssertEqual(data["score"] as? Double, 9.5)
        XCTAssertEqual(data["isTrial"] as? Bool, false)
        // ISO 8601 is what the renderer's ingest contract accepts for a `date` field.
        XCTAssertEqual(data["signedUpAt"] as? String, ISO8601DateFormatter().string(from: signedUpAt))
        // `nil` removes the key: SDK Core's `{ key: null }`.
        XCTAssertTrue(data["screen"] is NSNull)
    }

    func testANonFiniteNumberIsSkippedRatherThanCostingTheCall() throws {
        // JSON has no NaN or infinity: sending one would fail the whole call, so the key is dropped.
        setUpSdk()
        Formbricks.setEmbeddedData([
            "plan": "pro",
            "broken": .number(Double.nan),
            "alsoBroken": .number(Double.infinity),
        ])

        let data = try XCTUnwrap(sentCommands("setEmbeddedData", count: 1).first?["data"] as? [String: Any])
        XCTAssertEqual(data as NSDictionary, ["plan": "pro"] as NSDictionary)
    }

    func testWorksBeforeSetup() throws {
        // Unlike the methods that need a user: a host that pushes context at launch must not have the
        // value dropped because setup had not run yet. The call waits in the shell for SDK Core.
        XCTAssertFalse(Formbricks.isInitialized)
        Formbricks.setEmbeddedData(["plan": "pro"])
        setUpSdk()

        let data = try XCTUnwrap(sentCommands("setEmbeddedData", count: 1).first?["data"] as? [String: Any])
        XCTAssertEqual(data["plan"] as? String, "pro")
        _ = sentCommands("setup", count: 1)
        let names = logs.receivedCommands.map(\.name)
        XCTAssertLessThan(
            try XCTUnwrap(names.firstIndex(of: "setEmbeddedData")), try XCTUnwrap(names.firstIndex(of: "setup")),
            "the call waited and reached SDK Core in the order it was made")
    }

    func testClearOneKeyOrEverything() {
        setUpSdk()
        Formbricks.clearEmbeddedData("plan")
        Formbricks.clearEmbeddedData()

        let clears = sentCommands("clearEmbeddedData", count: 2)
        XCTAssertEqual(clears.first?["key"] as? String, "plan")
        XCTAssertNil(clears.last?["key"], "no key clears the whole bag")
    }

    func testLiteralsBuildTheMatchingCase() {
        let values: [String: EmbeddedDataValue] = ["s": "x", "i": 3, "d": 1.5, "b": true]
        XCTAssertEqual(values["s"], .string("x"))
        XCTAssertEqual(values["i"], .number(3))
        XCTAssertEqual(values["d"], .number(1.5))
        XCTAssertEqual(values["b"], .bool(true))
        XCTAssertNil(EmbeddedDataValue.number(.nan).jsonValue)
    }
}
