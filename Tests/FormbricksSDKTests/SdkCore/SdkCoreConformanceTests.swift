import XCTest

@testable import FormbricksSDK

/// The conformance script (the monorepo's `src/conformance/README.md`): a fake SDK Core that runs scripted
/// checks against this shell in the real engine, JavaScriptCore. Every run below follows the README's
/// "Runs" table, in its order, and every check in its table must arrive with `ok: true`.
///
/// The harness drives `SdkCoreShell`, the bridge every public method goes through: the README's "restart"
/// is a new shell on the same storage, which the public static API cannot express. The test server is a
/// stub transport under the shell's own `URLSession` client, which the README allows; it answers every
/// origin, so a shell without the origin check would get a real 201 for `otherOrigin`.
final class SdkCoreConformanceTests: XCTestCase {
    private static let appUrl = "https://conformance.test"
    private static let otherOrigin = "https://other.conformance.test"
    private static let resultPrefix = "[formbricks-conformance] "
    private static let checks = [
        "baseline.timers", "baseline.globals", "start.preferredLanguages", "http.roundTrip", "http.status",
        "http.otherOrigin", "messages.unknown", "survey.oneEnd", "survey.busy", "storage.order", "storage.saved",
        "storage.removed", "queue.order", "protocol.mismatch", "queue.notSetup",
    ]
    /// The fake's own runs report in about 6 s against a correct shell; this is generous for CI.
    private static let runTimeout: TimeInterval = 90

    private let storage = InMemorySdkCoreStorage()
    private let presenter = FakeSurveyPresenter()
    private var shells: [(shell: SdkCoreShell, logs: LogRecorder)] = []

    override func setUp() {
        super.setUp()
        StubURLProtocol.answer(with: Self.testServer)
    }

    override func tearDown() {
        for started in shells { started.shell.shutDown() }
        shells = []
        super.tearDown()
    }

    func testEveryConformanceCheckPassesInJavaScriptCore() throws {
        let source = try ConformanceSdkCore.source()
        var harnessChecks: [String: (ok: Bool, message: String)] = [:]

        // 1. main: clear storage, start.
        storage.clear()
        let main = start(source)
        main.shell.call("setup", args: ["appUrl": Self.appUrl, "workspaceId": "conformance-workspace"])
        main.shell.call("track", args: ["code": "conformance:main"])
        waitForRun("main", in: main.logs)

        // 2. restart.
        let restart = start(source)
        restart.shell.call("track", args: ["code": "conformance:restart"])
        waitForRun("restart", in: restart.logs)

        // 3. restart. 4. Clear storage and arm the queue run in run 3's shell.
        let removed = start(source)
        removed.shell.call("track", args: ["code": "conformance:removed"])
        waitForRun("removed", in: removed.logs)
        storage.clear()
        callAndWait(removed.shell, "track", args: ["code": "conformance:arm:queue"], timeout: Self.runTimeout)

        // 5. restart, then a setup and 105 calls right away, before `ready`. The setup is kept.
        let queue = start(source)
        queue.shell.call("setup", args: ["appUrl": Self.appUrl, "workspaceId": "conformance-workspace"])
        for call in 1...105 {
            queue.shell.call("track", args: ["code": "conformance:queue:\(call)"])
        }
        waitForRun("queue", in: queue.logs)
        XCTAssertEqual(
            queue.logs.messages(at: .warning).filter { $0.hasPrefix("Dropped \"track\"") }.count, 6,
            "The shell warns once per dropped call")

        // 6. Clear storage, start, arm. 7. Restart: the copy answers protocol 2 and must be refused.
        storage.clear()
        callAndWait(
            start(source).shell, "track", args: ["code": "conformance:arm:protocol-mismatch"],
            timeout: Self.runTimeout)
        let mismatch = start(source)
        let mismatchResult = callAndWait(
            mismatch.shell, "track", args: ["code": "conformance:after-mismatch"], timeout: Self.runTimeout)
        let reachedCopy = !records(in: mismatch.logs).filter { $0["kind"] as? String == "check" }.isEmpty
        harnessChecks["protocol.mismatch"] =
            isNotSetup(mismatchResult) && !reachedCopy
            ? (true, "The shell refused a copy that answered another protocol")
            : (false, "The call reached the copy or didn't end as not_setup: \(String(describing: mismatchResult))")

        // 8. Clear storage, start, arm. 9. Restart: the copy never sends ready.
        storage.clear()
        callAndWait(
            start(source).shell, "track", args: ["code": "conformance:arm:never-ready"], timeout: Self.runTimeout)
        let neverReady = start(source)
        let calls = (0..<3).map { _ in expectation(description: "a call ends") }
        let resultsLock = NSLock()
        var results: [SdkCoreCommandResult] = []
        for ended in calls {
            neverReady.shell.call("track", args: ["code": "conformance:never-ready"]) { result in
                resultsLock.lock()
                results.append(result)
                resultsLock.unlock()
                ended.fulfill()
            }
        }
        wait(for: calls, timeout: 11)
        harnessChecks["queue.notSetup"] =
            results.count == 3 && results.allSatisfy(isNotSetup)
            ? (true, "Calls made while SDK Core never loads end as not_setup")
            : (false, "Not every call ended as not_setup within 11 s: \(results)")
        storage.clear()

        // One verdict per check: a failing report beats a passing one, and a missing check fails.
        var verdicts: [String: (ok: Bool, message: String)] = [:]
        for record in shells.flatMap({ records(in: $0.logs) }) where record["kind"] as? String == "check" {
            guard let name = record["check"] as? String else { continue }
            let verdict = (ok: record["ok"] as? Bool == true, message: record["message"] as? String ?? "")
            if verdicts[name]?.ok != false { verdicts[name] = verdict }
        }
        for (name, verdict) in harnessChecks where verdicts[name]?.ok != false {
            verdicts[name] = verdict
        }
        for name in Self.checks {
            let verdict = verdicts[name] ?? (false, "No result arrived")
            XCTAssertTrue(verdict.ok, "\(name): \(verdict.message)")
        }
    }

    // MARK: - Harness

    /// A restart: the previous shell stops, as the app it ran in did, and a new one starts on the same
    /// storage with the most verbose logging, because the results come as log lines.
    private func start(_ source: SdkCoreSource) -> (shell: SdkCoreShell, logs: LogRecorder) {
        shells.last?.shell.shutDown()
        let logs = LogRecorder()
        let shell = SdkCoreShell.forTesting(source: source, storage: storage, presenter: presenter, logs: logs)
        shell.start(appUrl: Self.appUrl, logLevel: .verbose)
        shells.append((shell, logs))
        return (shell, logs)
    }

    private func records(in logs: LogRecorder) -> [[String: Any]] {
        logs.all.compactMap { line in
            guard line.message.hasPrefix(Self.resultPrefix) else { return nil }
            let json = line.message.dropFirst(Self.resultPrefix.count)
            return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
    }

    private func waitForRun(_ run: String, in logs: LogRecorder, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("the \(run) run reported", timeout: Self.runTimeout, file: file, line: line) { [unowned self] in
            self.records(in: logs).contains { $0["kind"] as? String == "run" && $0["run"] as? String == run }
        }
    }

    private func isNotSetup(_ result: SdkCoreCommandResult?) -> Bool {
        if case .failure(let code, _) = result, code == SdkCoreCommandResult.notSetupCode { return true }
        return false
    }

    /// The README's test server: `GET /conformance/config`, `POST /conformance/echo`, 404 for the rest.
    private static func testServer(_ request: URLRequest, _ body: Data) -> StubURLProtocol.Reply? {
        switch (request.httpMethod, request.url?.path) {
        case ("GET", "/conformance/config"):
            let config = try? JSONSerialization.data(withJSONObject: ["otherOrigin": otherOrigin])
            return .init(status: 200, headers: ["Content-Type": "application/json"], body: config ?? Data())
        case ("POST", "/conformance/echo"):
            return .init(
                status: 201,
                headers: [
                    "Content-Type": "application/json",
                    "X-Conformance": request.value(forHTTPHeaderField: "x-conformance") ?? "",
                ],
                body: body)
        default:
            return .init(status: 404, headers: ["Content-Type": "text/plain"], body: Data("Not found".utf8))
        }
    }
}
