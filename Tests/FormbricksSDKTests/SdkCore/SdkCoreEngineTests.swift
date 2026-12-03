import XCTest

@testable import FormbricksSDK

/// The JavaScriptCore engine on its own: a bare context with two timers, and a copy that fails to load
/// is reported, never crashed on.
final class SdkCoreEngineTests: XCTestCase {
    private let queue = DispatchQueue(label: "engine-tests")
    private let sent = MessageCollector()
    private var engine: SdkCoreEngine?

    override func tearDown() {
        queue.sync { engine?.stop() }
        engine = nil
        super.tearDown()
    }

    /// Loads `code` and sends it one message, as `start` would be.
    private func load(_ code: String) throws {
        try queue.sync {
            let engine = try SdkCoreEngine(
                source: code, sourceName: "test.js", queue: queue, send: sent.append,
                onUncaughtException: { _ in })
            self.engine = engine
            try engine.receive("{}")
        }
    }

    /// A fake SDK Core that sends what `body` returns when it gets a message.
    private func core(_ body: String) -> String {
        """
        var formbricksSdkCore = { createSdkCore: function (host) { return { receive: function () {
          \(body)
        } }; } };
        """
    }

    func testTheEngineHasOnlyTheBaselinePlusTimers() throws {
        try load(
            core(
                """
                host.send(["console", "window", "self", "document", "fetch", "URL", "crypto", "setInterval",
                  "queueMicrotask", "TextEncoder", "XMLHttpRequest", "setTimeout", "clearTimeout", "Promise",
                  "JSON", "Intl"].filter(function (name) { return name in globalThis; }).join(","));
                """))
        XCTAssertEqual(sent.messages, ["setTimeout,clearTimeout,Promise,JSON,Intl"])
    }

    /// Callbacks run on a later turn, in delay order, and a cleared one never runs.
    func testTimersRunLaterInDelayOrderAndClearTimeoutCancels() throws {
        try load(
            core(
                """
                var fired = [];
                setTimeout(function () { fired.push("30"); }, 30);
                setTimeout(function () { fired.push("0"); }, 0);
                setTimeout(function () { fired.push("10"); }, 10);
                clearTimeout(setTimeout(function () { fired.push("cleared"); }, 20));
                host.send("at once: " + fired.join(","));
                setTimeout(function () { host.send("later: " + fired.join(",")); }, 150);
                """))
        waitUntil("the timers ran") { self.sent.messages.count == 2 }
        XCTAssertEqual(sent.messages, ["at once: ", "later: 0,10,30"])
    }

    /// Promise jobs run after each call into JS, with nothing added by the shell.
    func testPromiseJobsRunWithoutAnyHelp() throws {
        try load(core(#"Promise.resolve().then(function () { host.send("then"); }); host.send("sync");"#))
        XCTAssertEqual(sent.messages, ["sync", "then"])
    }

    /// Only strings are messages.
    func testANonStringSendIsIgnored() throws {
        try load(core(#"host.send({ type: "ready" }); host.send(42); host.send("ok");"#))
        XCTAssertEqual(sent.messages, ["ok"])
    }

    func testAThrowWhileLoadingIsReported() {
        XCTAssertThrowsError(try load("throw new Error('broken copy');")) { error in
            XCTAssertTrue("\(error)".contains("broken copy"))
        }
    }

    func testAThrowInReceiveIsReported() {
        XCTAssertThrowsError(try load(core("throw new Error('bad message');"))) { error in
            XCTAssertTrue("\(error)".contains("bad message"))
        }
    }

    func testAFileWithoutCreateSdkCoreIsRefused() {
        XCTAssertThrowsError(try load("var somethingElse = 1;")) { error in
            XCTAssertTrue("\(error)".contains("createSdkCore"))
        }
    }

    func testStopCancelsTheTimers() throws {
        try load(core(#"setTimeout(function () { host.send("fired"); }, 50);"#))
        queue.sync {
            XCTAssertEqual(engine?.activeTimerCount, 1)
            engine?.stop()
            XCTAssertEqual(engine?.activeTimerCount, 0)
        }
        let later = expectation(description: "past the timer's delay")
        queue.asyncAfter(deadline: .now() + 0.2) { later.fulfill() }
        wait(for: [later], timeout: eventTimeout)
        XCTAssertEqual(sent.messages, [], "a stopped engine runs nothing")
    }
}

/// Collects strings from any thread.
final class MessageCollector {
    private let lock = NSLock()
    private var collected: [String] = []

    func append(_ message: String) {
        lock.lock()
        collected.append(message)
        lock.unlock()
    }

    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return collected
    }
}
