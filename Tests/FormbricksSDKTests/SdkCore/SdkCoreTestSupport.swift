import Foundation
import XCTest

@testable import FormbricksSDK

/// The shell's one storage key, in memory: a restart keeps it, `clear()` is a fresh install.
final class InMemorySdkCoreStorage: SdkCoreStorage {
    private let lock = NSLock()
    private var value: String?
    private var writes: [String] = []
    private var migrated = false

    init(_ value: String? = nil) {
        self.value = value
    }

    func read() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func save(_ value: String) {
        lock.lock()
        self.value = value
        migrated = true
        writes.append("save")
        lock.unlock()
    }

    func remove() {
        lock.lock()
        value = nil
        writes.append("remove")
        lock.unlock()
    }

    var hasMigrationMarker: Bool {
        lock.lock()
        defer { lock.unlock() }
        return migrated
    }

    func clear() {
        lock.lock()
        value = nil
        migrated = false
        lock.unlock()
    }

    var operations: [String] {
        lock.lock()
        defer { lock.unlock() }
        return writes
    }
}

/// Every line the shell logged, its own and SDK Core's.
final class LogRecorder {
    private let lock = NSLock()
    private var lines: [(level: LogLevel, message: String)] = []
    private var toCore: [String] = []

    /// A message the shell sent SDK Core.
    func recordToCore(_ json: String) {
        lock.lock()
        toCore.append(json)
        lock.unlock()
    }

    func record(_ level: LogLevel, _ message: String) {
        lock.lock()
        lines.append((level, message))
        lock.unlock()
    }

    var all: [(level: LogLevel, message: String)] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func messages(at level: LogLevel) -> [String] {
        all.filter { $0.level == level }.map(\.message)
    }

    /// Every message the shell sent SDK Core, in order.
    var received: [[String: Any]] {
        lock.lock()
        let messages = toCore
        lock.unlock()
        return messages.compactMap { json in
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
    }

    var receivedCommands: [(name: String, args: [String: Any])] {
        received.compactMap { message in
            guard message["type"] as? String == "command", let name = message["name"] as? String else {
                return nil
            }
            return (name, message["args"] as? [String: Any] ?? [:])
        }
    }
}

/// A presenter that shows nothing. It records what it was asked, and `events` lets a test play the
/// survey page's part.
final class FakeSurveyPresenter: SdkCoreSurveyPresenting {
    private let lock = NSLock()
    private var presented: [[String: Any]] = []
    private var handlers: [(SurveyShowEvent) -> Void] = []
    private var dismissals = 0
    private var appearances: [String] = []
    /// Set to end every show at once, as a renderer that fails to load does.
    var failsEveryShow = false

    func present(props: [String: Any], onEvent: @escaping (SurveyShowEvent) -> Void) {
        lock.lock()
        presented.append(props)
        handlers.append(onEvent)
        lock.unlock()
        if failsEveryShow {
            onEvent(.failed(reason: "load error"))
        }
    }

    func dismiss() {
        lock.lock()
        dismissals += 1
        lock.unlock()
    }

    func updateAppearance(_ appearance: String) {
        lock.lock()
        appearances.append(appearance)
        lock.unlock()
    }

    var presentedProps: [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return presented
    }

    var dismissCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return dismissals
    }

    var updatedAppearances: [String] {
        lock.lock()
        defer { lock.unlock() }
        return appearances
    }

    /// Plays an event of the latest show.
    func send(_ event: SurveyShowEvent) {
        lock.lock()
        let handler = handlers.last
        lock.unlock()
        handler?(event)
    }
}

/// Answers the shell's real `URLSession` calls in process, so the shell's own HTTP client runs with no
/// server. `handler` returns nil for a network error.
final class StubURLProtocol: URLProtocol {
    struct Reply {
        let status: Int
        let headers: [String: String]
        let body: Data
        /// How long the fake server takes to answer.
        var delay: TimeInterval = 0
    }

    private static let lock = NSLock()
    private static var currentHandler: ((URLRequest, Data) -> Reply?)?
    private static var seen: [URLRequest] = []

    static func answer(with handler: @escaping (URLRequest, Data) -> Reply?) {
        lock.lock()
        currentHandler = handler
        seen = []
        lock.unlock()
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = request.httpBody ?? request.httpBodyStream.map(Self.readAll) ?? Data()
        Self.lock.lock()
        let handler = Self.currentHandler
        Self.seen.append(request)
        Self.lock.unlock()
        guard let url = request.url, let reply = handler?(request, body),
            let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        guard reply.delay > 0 else {
            deliver(response, reply.body)
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + reply.delay) { self.deliver(response, reply.body) }
    }

    /// Set by `stopLoading`: a delayed reply must not reach a request that was cancelled.
    private var isStopped = false

    private func deliver(_ response: HTTPURLResponse, _ body: Data) {
        Self.lock.lock()
        let stopped = isStopped
        Self.lock.unlock()
        guard !stopped else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        Self.lock.lock()
        isStopped = true
        Self.lock.unlock()
    }

    private static func readAll(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// A small fake SDK Core for shell tests. It answers `start` with `ready` and every command with `ok`;
/// `track("fail:<code>")` answers with that error code instead. `LogRecorder.received` has what it got.
enum RecordingSdkCore {
    static let script = """
        var formbricksSdkCore = {
          createSdkCore: function (host) {
            function send(message) { host.send(JSON.stringify(message)); }
            return {
              receive: function (json) {
                var message = JSON.parse(json);
                if (message.type === "start") {
                  send({ type: "ready", protocol: 1, coreVersion: "0.0.0-test" });
                } else if (message.type === "command") {
                  var code = message.args && message.args.code;
                  if (typeof code === "string" && code.indexOf("fail:") === 0) {
                    send({ type: "command.result", id: message.id,
                           error: { code: code.slice(5), message: "failed on purpose" } });
                  } else {
                    send({ type: "command.result", id: message.id, ok: true });
                  }
                }
              }
            };
          }
        };
        """

    static func source(_ code: String = script, version: String = "0.0.0-test") -> SdkCoreSource {
        SdkCoreSource(code: code, version: version, sha256: "", kind: .test)
    }
}

/// A fake SDK Core a test steers: the command `send` makes it send `args.messages` to the shell, in
/// one turn, then answer `ok`. Every other command is answered `ok`.
enum PuppetSdkCore {
    static let script = """
        var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function (json) {
          var m = JSON.parse(json);
          if (m.type === "start") {
            host.send(JSON.stringify({ type: "ready", protocol: 1, coreVersion: "0.0.0-puppet" }));
          } else if (m.type === "command") {
            if (m.name === "send") {
              m.args.messages.forEach(function (message) { host.send(JSON.stringify(message)); });
            }
            if (m.name === "throw") { throw new Error("thrown on purpose"); }
            host.send(JSON.stringify({ type: "command.result", id: m.id, ok: true }));
          }
        } }; } };
        """
}

/// A Loader that always picks the same copy and has no bundled one to fall back to, so a failing copy
/// breaks the shell. For tests of the shell itself; `SdkCoreLoaderTests` runs the real Loader.
final class FixedSdkCoreLoader: SdkCoreLoading {
    private let source: SdkCoreSource?

    init(_ source: SdkCoreSource?) {
        self.source = source
    }

    func pickCopy(appUrl: String, completion: @escaping (SdkCoreSource?) -> Void) {
        completion(source)
    }

    func bundledCopy() -> SdkCoreSource? { nil }
    func willStart(_ source: SdkCoreSource) {}
    func didStart(_ source: SdkCoreSource) {}
    func didFail(_ source: SdkCoreSource) {}
}

/// The conformance script, a test resource copied from the monorepo build.
enum ConformanceSdkCore {
    static func source() throws -> SdkCoreSource {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "conformance.umd", withExtension: "cjs"))
        return SdkCoreSource(
            code: try String(contentsOf: url, encoding: .utf8), version: "conformance", sha256: "", kind: .test)
    }
}

extension SdkCoreShell {
    /// A shell on fakes, for tests.
    static func forTesting(
        source: SdkCoreSource?,
        storage: SdkCoreStorage = InMemorySdkCoreStorage(),
        presenter: SdkCoreSurveyPresenting = FakeSurveyPresenter(),
        logs: LogRecorder,
        configuration: URLSessionConfiguration = StubURLProtocol.configuration(),
        readyTimeout: TimeInterval = 10,
        surveyRenderTimeout: TimeInterval = 15,
        migration: OldSdkMigration? = nil,
        preferredLanguages: [String] = [],
        onWorkspaceRefreshed: @escaping () -> Void = {}
    ) -> SdkCoreShell {
        var dependencies = SdkCoreShell.Dependencies(
            loader: FixedSdkCoreLoader(source),
            storage: storage,
            transport: URLSessionSdkCoreTransport(configuration: configuration),
            presenter: presenter,
            log: logs.record,
            onWorkspaceRefreshed: onWorkspaceRefreshed)
        dependencies.readyTimeout = readyTimeout
        dependencies.surveyRenderTimeout = surveyRenderTimeout
        dependencies.observeToCore = logs.recordToCore
        // Empty by default, so the start message does not depend on the simulator's languages.
        dependencies.preferredLanguages = { preferredLanguages }
        if let migration {
            dependencies.oldSdkData = migration.handOver
            dependencies.clearOldSdkUser = migration.clearOldUserKeys
        }
        return SdkCoreShell(dependencies: dependencies)
    }
}

extension XCTestCase {
    /// Calls a command and waits for its answer.
    @discardableResult
    func callAndWait(
        _ shell: SdkCoreShell, _ name: String, args: [String: Any] = [:], timeout: TimeInterval = eventTimeout,
        file: StaticString = #filePath, line: UInt = #line
    ) -> SdkCoreCommandResult? {
        let answered = expectation(description: "\(name) answered")
        var result: SdkCoreCommandResult?
        shell.call(name, args: args) { answer in
            result = answer
            answered.fulfill()
        }
        wait(for: [answered], timeout: timeout)
        return result
    }

    /// Waits until `condition` holds, checking every 50 ms.
    func waitUntil(
        _ description: String, timeout: TimeInterval = eventTimeout, file: StaticString = #filePath,
        line: UInt = #line, _ condition: @escaping () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for: \(description)", file: file, line: line)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }
}
