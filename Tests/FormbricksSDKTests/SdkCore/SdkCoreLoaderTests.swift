import XCTest

@testable import FormbricksSDK

/// The Loader against a fake server (spec section 5, Testing Decision 9): the shell's real `URLSession`
/// client, answered in process by `StubURLProtocol`, and the real on-disk store in a temporary folder.
/// Each case runs the shell, so it checks what actually starts and what the `info` line says.
final class SdkCoreLoaderTests: XCTestCase {
    /// A copy of SDK Core the fake server can offer: a small script that sends `ready` for `version`.
    private struct FakeCopy {
        let version: String
        var protocolVersion = 1
        /// What the copy does on `start`. nil sends `ready` with `readyProtocol`.
        var onStart: String?
        var readyProtocol = 1

        var code: String {
            let start =
                onStart ?? """
                    host.send(JSON.stringify({ type: "ready", protocol: \(readyProtocol), coreVersion: "\(version)" }));
                    """
            return """
                var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function (json) {
                  var m = JSON.parse(json);
                  if (m.type === "start") { \(start) }
                  else if (m.type === "command") {
                    host.send(JSON.stringify({ type: "command.result", id: m.id, ok: true }));
                  }
                } }; } };
                """
        }

        var bytes: Data { Data(code.utf8) }
        var sha256: String { SdkCoreHash.sha256(bytes) }
        var fileUrl: String { "mobile.umd.cjs?v=\(sha256.prefix(12))" }
    }

    private static let bundledVersion = "0.0.1-bundled"

    private let logs = LogRecorder()
    private var appUrl = ""
    private var host = ""
    private var root = URL(fileURLWithPath: NSTemporaryDirectory())
    private lazy var store = SdkCoreCopyStore(root: root)
    private var shells: [SdkCoreShell] = []
    private var bundled = SdkCoreSource(
        code: FakeCopy(version: bundledVersion).code, version: bundledVersion, sha256: "", kind: .bundled)

    override func setUp() {
        super.setUp()
        // A host of its own per test, so a late request from an earlier test never counts here.
        host = "\(UUID().uuidString.lowercased()).formbricks.test"
        appUrl = "https://\(host)"
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        serveOffline()
    }

    override func tearDown() {
        for shell in shells { shell.shutDown() }
        shells = []
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: - The fake server

    /// The manifest names `copy`; the file it names answers with `fileBody`, the copy's own bytes by
    /// default. Anything else is a 404.
    private func serve(
        _ copy: FakeCopy, manifestUrl: String? = nil, fileBody: Data? = nil, fileDelay: TimeInterval = 0
    ) {
        let manifest: [String: Any] = [
            "copies": [
                [
                    "protocol": copy.protocolVersion, "version": copy.version, "sha256": copy.sha256,
                    "url": manifestUrl ?? copy.fileUrl,
                ]
            ]
        ]
        let manifestBody = (try? JSONSerialization.data(withJSONObject: manifest)) ?? Data()
        let filePath = "mobile.umd.cjs?v=\(copy.sha256.prefix(12))"
        StubURLProtocol.answer { request, _ in
            let url = request.url?.absoluteString ?? ""
            if url.hasSuffix("/js/sdk/mobile.json") {
                return .init(status: 200, headers: ["Content-Type": "application/json"], body: manifestBody)
            }
            if url.hasSuffix(filePath) {
                return .init(status: 200, headers: [:], body: fileBody ?? copy.bytes, delay: fileDelay)
            }
            return .init(status: 404, headers: [:], body: Data())
        }
    }

    private func serveStatus(_ status: Int) {
        StubURLProtocol.answer { _, _ in .init(status: status, headers: [:], body: Data()) }
    }

    private func serveOffline() {
        StubURLProtocol.answer { _, _ in nil }
    }

    /// What this test's app URL was asked for, as `path?query`.
    private var requested: [String] {
        StubURLProtocol.requests.compactMap(\.url).filter { $0.host == host }.map { url in
            url.path + (url.query.map { "?\($0)" } ?? "")
        }
    }

    // MARK: - The shell

    private func makeShell(
        readyTimeout: TimeInterval = 10, limits: SdkCoreLoader.Limits = .init()
    ) -> SdkCoreShell {
        let transport = URLSessionSdkCoreTransport(configuration: StubURLProtocol.configuration())
        let bundled = self.bundled
        var dependencies = SdkCoreShell.Dependencies(
            loader: SdkCoreLoader(
                store: store, fetcher: transport, bundled: { bundled }, log: logs.record, limits: limits),
            storage: InMemorySdkCoreStorage(),
            transport: transport,
            presenter: FakeSurveyPresenter(),
            log: logs.record,
            onWorkspaceRefreshed: {})
        dependencies.readyTimeout = readyTimeout
        let shell = SdkCoreShell(dependencies: dependencies)
        shells.append(shell)
        return shell
    }

    /// Starts a shell, as an app launch does, and waits for `ready`.
    @discardableResult
    private func launch(
        readyTimeout: TimeInterval = 10, limits: SdkCoreLoader.Limits = .init(), file: StaticString = #filePath,
        line: UInt = #line
    ) -> SdkCoreShell {
        let shell = makeShell(readyTimeout: readyTimeout, limits: limits)
        shell.start(appUrl: appUrl, logLevel: .debug)
        waitUntil("ready", file: file, line: line) { shell.currentState == .ready }
        return shell
    }

    /// Ends the app's session; the next `launch` is a later start on the same device.
    private func quit() {
        for shell in shells { shell.shutDown() }
        shells = []
    }

    private var infoLines: [String] {
        logs.messages(at: .info).filter { $0.hasPrefix("SDK Core") }
    }

    private func waitForLog(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("a log line with \(text)", file: file, line: line) {
            self.logs.all.contains { $0.message.contains(text) }
        }
    }

    /// Downloads `copy` on a first start and quits, leaving it as the stored copy.
    private func storeCopy(_ copy: FakeCopy) {
        serve(copy)
        launch()
        XCTAssertEqual(store.copyInfo(for: appUrl)?.sha256, copy.sha256)
        quit()
    }

    // MARK: - First start

    func testFirstStartRunsTheDownloadedCopyAndStoresIt() {
        let copy = FakeCopy(version: "1.3.0")
        serve(copy)
        let shell = makeShell()
        shell.start(appUrl: appUrl, logLevel: .debug)
        // A call made while the copy downloads waits for it.
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "a"]), .ok)

        XCTAssertEqual(infoLines, ["SDK Core 1.3.0 (downloaded), protocol 1"])
        XCTAssertEqual(requested, ["/js/sdk/mobile.json", "/js/sdk/\(copy.fileUrl)"], "one manifest read per start")
        XCTAssertEqual(
            store.copyInfo(for: appUrl),
            SdkCoreStoredCopy(appUrl: appUrl, protocolVersion: 1, version: "1.3.0", sha256: copy.sha256))
        waitUntil("the crash-guard note is cleared on ready") { self.store.startingNote(for: self.appUrl) == nil }
    }

    /// The manifest's relative `url` resolves against the manifest's own URL, path included.
    func testAnAppUrlWithAPathKeepsItForTheManifestAndTheFile() {
        appUrl = "https://\(host)/formbricks/"
        let copy = FakeCopy(version: "1.3.0")
        serve(copy)
        launch()
        XCTAssertEqual(requested, ["/formbricks/js/sdk/mobile.json", "/formbricks/js/sdk/\(copy.fileUrl)"])
        XCTAssertEqual(infoLines, ["SDK Core 1.3.0 (downloaded), protocol 1"])
    }

    func testAnOfflineFirstStartRunsTheBundledCopy() {
        serveOffline()
        launch()
        XCTAssertEqual(infoLines, ["SDK Core \(Self.bundledVersion) (bundled), protocol 1"])
        XCTAssertNil(store.copyInfo(for: appUrl))
    }

    /// A server from before 6.3 has no manifest.
    func testAServerWithoutAManifestRunsTheBundledCopy() {
        serveStatus(404)
        launch()
        XCTAssertEqual(infoLines, ["SDK Core \(Self.bundledVersion) (bundled), protocol 1"])
        XCTAssertEqual(requested, ["/js/sdk/mobile.json"])
    }

    func testAFirstStartPastItsDeadlineRunsTheBundledCopyAndKeepsTheLateDownload() {
        let copy = FakeCopy(version: "1.3.0")
        serve(copy, fileDelay: 1)
        var limits = SdkCoreLoader.Limits()
        limits.firstStartDeadline = 0.2
        launch(limits: limits)
        XCTAssertEqual(infoLines, ["SDK Core \(Self.bundledVersion) (bundled), protocol 1"])
        XCTAssertTrue(logs.messages(at: .warning).contains { $0.contains("could not be downloaded within") })

        waitUntil("the late download is stored") { self.store.copyInfo(for: self.appUrl) != nil }
        quit()
        serveOffline()
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core 1.3.0 (downloaded), protocol 1")
    }

    func testADownloadThatFailsTheHashCheckNeverRuns() throws {
        let copy = FakeCopy(version: "1.3.0")
        let cutOff = copy.bytes.prefix(40)
        serve(copy, fileBody: cutOff)
        launch()

        XCTAssertEqual(infoLines, ["SDK Core \(Self.bundledVersion) (bundled), protocol 1"])
        let error = try XCTUnwrap(logs.messages(at: .error).first { $0.contains("failed the hash check") })
        XCTAssertTrue(error.contains(copy.sha256), error)
        XCTAssertTrue(error.contains(SdkCoreHash.sha256(cutOff)), error)
        XCTAssertTrue(error.contains("the bundled copy runs instead"), error)
        XCTAssertNil(store.copyInfo(for: appUrl))
    }

    func testAFileOnAnotherOriginIsNeverFetched() {
        for url in ["https://elsewhere.test/mobile.umd.cjs", "//elsewhere.test/mobile.umd.cjs", "http://\(host)/x.cjs"]
        {
            quit()
            serve(FakeCopy(version: "1.3.0"), manifestUrl: url)
            launch()
            XCTAssertEqual(infoLines.last, "SDK Core \(Self.bundledVersion) (bundled), protocol 1", url)
            XCTAssertEqual(requested, ["/js/sdk/mobile.json"], url)
        }
        XCTAssertFalse(StubURLProtocol.requests.contains { $0.url?.host == "elsewhere.test" })
        XCTAssertEqual(logs.messages(at: .warning).filter { $0.contains("only the app URL's origin") }.count, 3)
    }

    // MARK: - Later starts

    func testALaterStartRunsTheStoredCopyWithoutWaitingForTheNetwork() {
        storeCopy(FakeCopy(version: "1.3.0"))
        serveOffline()
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core 1.3.0 (downloaded), protocol 1")
    }

    func testAStoredCopyThatFailsTheHashCheckOnDiskRunsTheBundledCopy() throws {
        let copy = FakeCopy(version: "1.3.0")
        storeCopy(copy)
        let folder = try XCTUnwrap(store.folder(for: appUrl))
        let tampered = Data("var formbricksSdkCore = {};".utf8)
        try tampered.write(to: folder.appendingPathComponent("\(copy.sha256).umd.cjs"))

        serveOffline()
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core \(Self.bundledVersion) (bundled), protocol 1")
        let error = try XCTUnwrap(logs.messages(at: .error).first { $0.contains("failed the hash check") })
        XCTAssertTrue(error.contains(copy.sha256), error)
        XCTAssertTrue(error.contains(SdkCoreHash.sha256(tampered)), error)
        XCTAssertTrue(error.contains("the bundled copy runs instead"), error)
        XCTAssertNil(store.copyInfo(for: appUrl), "deleted, so the next update replaces it")
    }

    func testAStoredCopyOfAnotherProtocolDoesNotRun() throws {
        let copy = FakeCopy(version: "2.0.0", readyProtocol: 2)
        try store.saveCopy(
            SdkCoreStoredCopy(appUrl: appUrl, protocolVersion: 2, version: "2.0.0", sha256: copy.sha256),
            bytes: copy.bytes)
        launch()
        XCTAssertEqual(infoLines, ["SDK Core \(Self.bundledVersion) (bundled), protocol 1"])
        XCTAssertTrue(logs.messages(at: .warning).contains { $0.contains("speaks protocol 2") })
        XCTAssertNil(store.copyInfo(for: appUrl))
    }

    /// One stored copy per app URL: another app URL starts as a first start and leaves this one alone.
    func testEachAppUrlHasItsOwnStoredCopy() {
        let copy = FakeCopy(version: "1.3.0")
        storeCopy(copy)
        let firstAppUrl = appUrl
        appUrl = "https://\(host)/other"
        serveOffline()
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core \(Self.bundledVersion) (bundled), protocol 1")
        XCTAssertEqual(store.copyInfo(for: firstAppUrl)?.sha256, copy.sha256)
        XCTAssertNotEqual(store.folder(for: firstAppUrl), store.folder(for: appUrl))
    }

    // MARK: - Updates

    func testAnUpdateRunsFromTheNextStartAndARollbackIsJustAnotherUpdate() {
        let first = FakeCopy(version: "1.3.0")
        let second = FakeCopy(version: "1.4.0")
        storeCopy(first)

        serve(second)
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core 1.3.0 (downloaded), protocol 1", "the stored copy runs this start")
        waitUntil("1.4.0 replaces the stored copy") { self.store.copyInfo(for: self.appUrl)?.version == "1.4.0" }
        quit()

        // Rollback: the manifest names the older copy again.
        serve(first)
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core 1.4.0 (downloaded), protocol 1")
        waitUntil("1.3.0 is back") { self.store.copyInfo(for: self.appUrl)?.version == "1.3.0" }
        quit()

        serveOffline()
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core 1.3.0 (downloaded), protocol 1")
    }

    func testAnUpdateThatFailsTheHashCheckKeepsTheStoredCopy() throws {
        let stored = FakeCopy(version: "1.3.0")
        let next = FakeCopy(version: "1.4.0")
        storeCopy(stored)

        serve(next, fileBody: Data("mixed CDN copy".utf8))
        launch()
        waitForLog("SDK Core 1.4.0 failed the hash check")
        let error = try XCTUnwrap(logs.messages(at: .error).first { $0.contains("failed the hash check") })
        XCTAssertTrue(error.contains(next.sha256), error)
        XCTAssertTrue(error.contains("the stored SDK Core 1.3.0 stays in use"), error)
        XCTAssertEqual(store.copyInfo(for: appUrl)?.sha256, stored.sha256)
    }

    func testAManifest404DeletesTheStoredCopy() {
        storeCopy(FakeCopy(version: "1.3.0"))
        serveStatus(404)
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core 1.3.0 (downloaded), protocol 1")
        waitUntil("the stored copy is deleted") { self.store.copyInfo(for: self.appUrl) == nil }
    }

    func testA5xxOrANetworkErrorKeepsTheStoredCopy() {
        let copy = FakeCopy(version: "1.3.0")
        storeCopy(copy)

        serveStatus(503)
        launch()
        waitForLog("/js/sdk/mobile.json → 503")
        XCTAssertEqual(store.copyInfo(for: appUrl)?.sha256, copy.sha256)
        quit()

        serveOffline()
        launch()
        waitForLog("/js/sdk/mobile.json → network error")
        XCTAssertEqual(store.copyInfo(for: appUrl)?.sha256, copy.sha256)
    }

    // MARK: - Bad copies

    func testADownloadedCopyThatThrowsDuringStartGivesWayToTheBundledCopy() {
        let broken = FakeCopy(version: "1.3.0", onStart: #"throw new Error("broken copy");"#)
        serve(broken)
        let shell = launch()
        assertGaveWay(broken, shell: shell, reason: "threw during start")

        // The bad hash is never downloaded again while the manifest names it.
        quit()
        serve(broken)
        launch()
        waitForLog("SDK Core 1.3.0 is marked bad; not downloading it again")
        XCTAssertEqual(requested, ["/js/sdk/mobile.json"])
        XCTAssertEqual(infoLines.last, "SDK Core \(Self.bundledVersion) (bundled), protocol 1")
    }

    func testADownloadedCopyThatSendsNoReadyInTimeGivesWay() {
        let silent = FakeCopy(version: "1.3.0", onStart: "")
        serve(silent)
        let shell = launch(readyTimeout: 0.3)
        assertGaveWay(silent, shell: shell, reason: "sent no ready within")
    }

    func testADownloadedCopyThatReportsAnotherProtocolGivesWay() {
        let other = FakeCopy(version: "1.3.0", readyProtocol: 2)
        serve(other)
        let shell = launch()
        assertGaveWay(other, shell: shell, reason: "protocol 2")
    }

    /// The fallback ran in the same session: the bundled copy answers calls, the downloaded copy is
    /// deleted and its hash is marked bad.
    private func assertGaveWay(_ copy: FakeCopy, shell: SdkCoreShell, reason: String, line: UInt = #line) {
        XCTAssertEqual(infoLines, ["SDK Core \(Self.bundledVersion) (bundled), protocol 1"], line: line)
        XCTAssertEqual(callAndWait(shell, "track", args: ["code": "a"]), .ok, line: line)
        let errors = logs.messages(at: .error)
        XCTAssertEqual(errors.filter { $0.contains(reason) }.count, 1, "\(errors)", line: line)
        XCTAssertTrue(errors.contains { $0.contains("the bundled copy starts instead") }, "\(errors)", line: line)
        waitUntil("the hash is marked bad", line: line) {
            self.store.badCopy(for: self.appUrl)?.sha256 == copy.sha256
        }
        XCTAssertNil(store.copyInfo(for: appUrl), line: line)
        XCTAssertNil(store.startingNote(for: appUrl), line: line)
    }

    func testTheBundledCopyFailingAfterAFallbackBreaksTheShell() {
        bundled = SdkCoreSource(
            code: FakeCopy(version: "x", onStart: #"throw new Error("bundled broke");"#).code, version: "0.0.1",
            sha256: "", kind: .bundled)
        serve(FakeCopy(version: "1.3.0", onStart: #"throw new Error("download broke");"#))
        let shell = makeShell()
        shell.start(appUrl: appUrl, logLevel: .debug)

        guard case .failure(let code, _) = callAndWait(shell, "track", args: ["code": "a"]) else {
            return XCTFail("the call must fail")
        }
        XCTAssertEqual(code, "not_setup")
        XCTAssertEqual(shell.currentState, .broken)
        XCTAssertTrue(logs.messages(at: .error).contains { $0.contains("bundled broke") })
    }

    /// A quit right after `ready` must not leave the note behind, or the next start deletes a good copy.
    func testTheCrashGuardNoteIsGoneOnceDidStartReturns() throws {
        let copy = FakeCopy(version: "1.3.0")
        storeCopy(copy)
        let loader = SdkCoreLoader(
            store: store, fetcher: URLSessionSdkCoreTransport(configuration: StubURLProtocol.configuration()),
            bundled: { nil }, log: logs.record)
        let picked = expectation(description: "the stored copy is picked")
        var source: SdkCoreSource?
        loader.pickCopy(appUrl: appUrl) {
            source = $0
            picked.fulfill()
        }
        wait(for: [picked], timeout: 5)
        let stored = try XCTUnwrap(source)
        loader.willStart(stored)
        XCTAssertEqual(store.startingNote(for: appUrl), copy.sha256)
        loader.didStart(stored)
        XCTAssertNil(store.startingNote(for: appUrl))
    }

    /// A stored copy that was starting when the app died counts as bad on the next start.
    func testTheCrashGuard() {
        let hanging = FakeCopy(version: "1.3.0", onStart: "")
        serve(hanging)
        let shell = makeShell()
        shell.start(appUrl: appUrl, logLevel: .debug)
        waitUntil("the note is written before the copy starts") {
            self.store.startingNote(for: self.appUrl) == hanging.sha256
        }
        // The app dies before `ready`: nothing clears the note.
        quit()

        serveOffline()
        launch()
        XCTAssertEqual(infoLines.last, "SDK Core \(Self.bundledVersion) (bundled), protocol 1")
        XCTAssertTrue(logs.messages(at: .warning).contains { $0.contains("sent no ready on the last start") })
        XCTAssertEqual(store.badCopy(for: appUrl)?.sha256, hanging.sha256)
        XCTAssertNil(store.copyInfo(for: appUrl))
        XCTAssertNil(store.startingNote(for: appUrl))
    }

    func testABadHashIsForgottenWhenTheManifestNamesAnother() {
        store.setBadCopy(
            SdkCoreBadCopy(
                sha256: String(repeating: "a", count: 64), sdkVersion: SdkCoreStartMessage.sdkVersion), for: appUrl)
        serve(FakeCopy(version: "1.3.1"))
        launch()
        XCTAssertEqual(infoLines, ["SDK Core 1.3.1 (downloaded), protocol 1"])
        XCTAssertNil(store.badCopy(for: appUrl))
    }

    /// A new SDK release may run that copy fine.
    func testABadHashIsForgottenWhenTheSdkReleaseChanges() {
        let copy = FakeCopy(version: "1.3.0")
        store.setBadCopy(SdkCoreBadCopy(sha256: copy.sha256, sdkVersion: "2.3.0"), for: appUrl)
        serve(copy)
        launch()
        XCTAssertEqual(infoLines, ["SDK Core 1.3.0 (downloaded), protocol 1"])
        XCTAssertNil(store.badCopy(for: appUrl))
    }

    // MARK: - Pieces

    func testTheStoreIsTheSdksOwnAndExcludedFromBackup() throws {
        let defaultRoot = try XCTUnwrap(SdkCoreCopyStore.defaultRoot())
        XCTAssertTrue(defaultRoot.path.hasSuffix("Application Support/com.formbricks.sdk/sdk-core"), defaultRoot.path)

        let copy = FakeCopy(version: "1.3.0")
        try store.saveCopy(
            SdkCoreStoredCopy(appUrl: appUrl, protocolVersion: 1, version: "1.3.0", sha256: copy.sha256),
            bytes: copy.bytes)
        XCTAssertEqual(try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(store.folder(for: appUrl), store.folder(for: appUrl + "/"))
    }

    func testFileUrlsResolveAgainstTheManifestOnTheAppOriginOnly() throws {
        let manifestURL = try XCTUnwrap(SdkCoreManifest.url(appUrl: "https://app.test/base/"))
        XCTAssertEqual(manifestURL.absoluteString, "https://app.test/base/js/sdk/mobile.json")
        let origin = try XCTUnwrap(SdkCoreOrigin("https://app.test"))
        func resolve(_ url: String) -> String? {
            let copy = SdkCoreManifestCopy(protocolVersion: 1, version: "1", sha256: "", url: url)
            return SdkCoreManifest.fileURL(of: copy, manifestURL: manifestURL, appOrigin: origin)?.absoluteString
        }
        XCTAssertEqual(resolve("mobile.umd.cjs?v=abc"), "https://app.test/base/js/sdk/mobile.umd.cjs?v=abc")
        XCTAssertEqual(resolve("/js/sdk/mobile.umd.cjs"), "https://app.test/js/sdk/mobile.umd.cjs")
        XCTAssertEqual(resolve("https://APP.test:443/x.cjs"), "https://APP.test:443/x.cjs")
        XCTAssertNil(resolve("https://cdn.test/mobile.umd.cjs"))
        XCTAssertNil(resolve("//cdn.test/mobile.umd.cjs"))
        XCTAssertNil(resolve("http://app.test/mobile.umd.cjs"))
        XCTAssertNil(resolve("https://app.test:8443/mobile.umd.cjs"))
    }
}
