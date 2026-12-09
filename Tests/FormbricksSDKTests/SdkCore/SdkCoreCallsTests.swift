import XCTest

@testable import FormbricksSDK

final class SdkCoreCallsTests: XCTestCase {
    /// SDK Core refuses every other call until a setup has run, so a full queue drops the oldest call after it.
    func testAFullQueueNeverDropsAWaitingSetup() {
        var warnings: [String] = []
        var dropped: [String] = []
        let calls = SdkCoreCalls { _, message in warnings.append(message) }
        func call(_ id: String, _ name: String) -> SdkCoreCall {
            SdkCoreCall(id: id, name: name, args: [:]) { result in
                if result != .ok { dropped.append(id) }
            }
        }

        calls.wait(call("setup", "setup"))
        for number in 1...100 { calls.wait(call("\(number)", "track")) }

        XCTAssertEqual(dropped, ["1"])
        XCTAssertEqual(calls.takeWaiting().map(\.id), ["setup"] + (2...100).map { "\($0)" })
        XCTAssertEqual(warnings, ["Dropped \"track\": 100 calls already wait for SDK Core"])
    }
}
