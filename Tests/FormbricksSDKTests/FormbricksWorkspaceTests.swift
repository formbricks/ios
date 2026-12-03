import XCTest

@testable import FormbricksSDK

final class FormbricksWorkspaceTests: XCTestCase {
    /// The renderer comes from the server in SDK Core's `props.appUrl`.
    func testSurveyScriptUrlString() {
        XCTAssertNil(FormbricksWorkspace.surveyScriptUrlString(appUrl: nil))
        XCTAssertEqual(
            FormbricksWorkspace.surveyScriptUrlString(appUrl: "https://app.formbricks.com"),
            "https://app.formbricks.com/js/surveys.umd.cjs")
        XCTAssertNil(FormbricksWorkspace.surveyScriptUrlString(appUrl: "invalid url"))
        XCTAssertNil(FormbricksWorkspace.surveyScriptUrlString(appUrl: "ftp://app.formbricks.com"))
    }
}
