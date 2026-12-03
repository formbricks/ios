import Foundation

/// The iOS shell around SDK Core (spec sections 3, 5 and 7). It runs SDK Core in JavaScriptCore and does
/// only what SDK Core asks: save a string, make an HTTP call to the app URL's origin, show a survey and
/// write a log line. Every rule about surveys, users and the workspace lives in SDK Core.
///
/// All state lives on `queue`, one serial queue: `receive` is called from it and `send` arrives on it.
/// A message from SDK Core is handled on a later turn of that queue, never while JS is on the stack.
///
/// Lifecycle:
/// - `start` asks the Loader which copy to run (a downloaded one or the bundled one), starts it and
///   sends `start`. Calls made before `ready` wait here, up to 100; the oldest is dropped with a warning.
/// - A downloaded copy that throws during `start`, sends no `ready` within 10 s, or speaks another
///   protocol gives way: the shell logs one error and starts the bundled copy in the same session, and
///   the Loader deletes the downloaded one and marks its hash bad. Waiting calls go to the bundled copy.
/// - The bundled copy failing the same way is broken: the shell logs one error, every waiting call ends
///   as `not_setup`, no survey shows, and the next `start` (the next `setup`) tries again.
/// - `cleanup` sends the `cleanup` command, then `stop`, and drops the engine. Calls and a `start` made
///   meanwhile wait for it to finish, so they reach the next engine, not the one being stopped.
final class SdkCoreShell {
    static let workspaceRefreshedEvent = "workspace_refreshed"

    struct Dependencies {
        /// Picks the copy to run and hears how it went (`SdkCoreLoader`).
        var loader: SdkCoreLoading
        var storage: SdkCoreStorage
        var transport: SdkCoreHTTPTransport
        var presenter: SdkCoreSurveyPresenting
        var log: (LogLevel, String) -> Void
        /// `workspace_refreshed`, ok or not.
        var onWorkspaceRefreshed: () -> Void
        /// What the released 2.3 SDK saved, for `start.oldSdkData`: `OldSdkMigration.handOver`.
        var oldSdkData: () -> [String: Any]? = { nil }
        /// Runs when a `logout` or `cleanup` passes through: `OldSdkMigration.clearOldUserKeys`.
        var clearOldSdkUser: () -> Void = {}
        var readyTimeout: TimeInterval = 10
        /// Sees every message sent to SDK Core, for tests. Messages can carry user ids and attributes,
        /// so nothing in the SDK logs them.
        var observeToCore: (String) -> Void = { _ in }
    }

    enum State: Equatable {
        case idle
        case loading
        case ready
        case broken
    }

    let queue = DispatchQueue(label: "com.formbricks.sdkcore")
    private let dependencies: Dependencies

    private var state: State = .idle
    private var engine: SdkCoreEngine?
    private var source: SdkCoreSource?
    /// Bumped whenever an engine starts or goes away, so a late message or HTTP answer from an earlier
    /// engine is dropped.
    private var generation = 0
    private var appUrl: String?
    private var appOrigin: SdkCoreOrigin?
    private var logLevel: LogLevel = .error
    private var nextCallId = 0
    private var readyTimeoutItem: DispatchWorkItem?
    private lazy var calls = SdkCoreCalls(log: dependencies.log)
    private lazy var surveys = SdkCoreSurveyShows(
        presenter: dependencies.presenter, queue: queue, send: { [unowned self] in self.sendToCore($0) })
    private lazy var http = SdkCoreHTTPBridge(transport: dependencies.transport, log: dependencies.log)
    /// One handler per message type SDK Core sends (protocol 1). Unknown types are ignored.
    private lazy var messageHandlers: [String: ([String: Any]) -> Void] = [
        "ready": { [unowned self] in self.handleReady($0) },
        "storage.save": { [unowned self] in
            if let value = $0["value"] as? String { self.dependencies.storage.save(value) }
        },
        "storage.remove": { [unowned self] _ in self.dependencies.storage.remove() },
        "http.request": { [unowned self] in self.answerHttp($0) },
        "command.result": { [unowned self] in self.settle($0) },
        "survey.show": { [unowned self] in self.surveys.show($0) },
        "survey.close": { [unowned self] in self.surveys.close($0) },
        "survey.update": { [unowned self] in self.surveys.update($0) },
        "log": { [unowned self] in self.log($0) },
        "event": { [unowned self] in
            if $0["name"] as? String == Self.workspaceRefreshedEvent { self.dependencies.onWorkspaceRefreshed() }
        },
    ]

    private var isCleaningUp = false
    private var cleanupCompletions: [() -> Void] = []
    private lazy var callsAfterCleanup = SdkCoreCalls(log: dependencies.log)
    private var startAfterCleanup: (appUrl: String, logLevel: LogLevel)?

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    /// The state once everything queued so far has run. Blocks until then, so never call it on `queue`.
    var currentState: State { queue.sync { state } }

    // MARK: - Public operations (any thread)

    /// Starts SDK Core for `appUrl`, unless it runs already. Only `appUrl`'s origin gets HTTP answers.
    func start(appUrl: String, logLevel: LogLevel) {
        queue.async { self.startOnQueue(appUrl: appUrl, logLevel: logLevel) }
    }

    /// Sends a command. `completion` runs on `queue` with SDK Core's answer, once the command has really
    /// finished; calls made before `ready` wait for it.
    func call(_ name: String, args: [String: Any] = [:], completion: ((SdkCoreCommandResult) -> Void)? = nil) {
        queue.async {
            if name == "logout" { self.dependencies.clearOldSdkUser() }
            let call = self.makeCall(name, args: args, completion: completion)
            if self.isCleaningUp {
                self.callsAfterCleanup.wait(call)
            } else {
                self.enqueueOrSend(call)
            }
        }
    }

    /// `cleanup`: SDK Core logs out, clears Embedded Data and closes the survey; then the shell sends
    /// `stop` and drops the engine. `completion` runs on `queue` once that is done.
    func cleanup(waitForOperations: Bool, completion: @escaping () -> Void) {
        queue.async {
            switch self.state {
            case .idle:
                // Nothing runs; calls waiting for a setup that never came go with it.
                self.calls.failAll(code: SdkCoreCommandResult.notSetupCode, message: "Cleaned up")
                completion()
            case .broken:
                self.state = .idle
                completion()
            case .loading, .ready:
                // Logs the user out, as `cleanup` after a setup did in 2.3. Before any setup it never
                // touched the user, and the Old SDK data hasn't been handed over yet.
                self.dependencies.clearOldSdkUser()
                self.cleanupCompletions.append(completion)
                guard !self.isCleaningUp else { return }
                self.isCleaningUp = true
                let call = self.makeCall("cleanup", args: ["waitForOperations": waitForOperations]) { _ in
                    self.finishCleanup()
                }
                self.enqueueOrSend(call)
            }
        }
    }

    /// Stops SDK Core at once, as an app that quits does. Saved data stays. For tests, which restart the
    /// shell on the same storage.
    func shutDown() {
        queue.sync {
            tearDownEngine(sendStop: true)
            state = .idle
            isCleaningUp = false
            startAfterCleanup = nil
            calls.takeOver(callsAfterCleanup)
            calls.failAll(code: SdkCoreCommandResult.notSetupCode, message: "Shut down")
            let completions = cleanupCompletions
            cleanupCompletions = []
            for completion in completions { completion() }
        }
    }

    // MARK: - Starting and stopping

    private func startOnQueue(appUrl: String, logLevel: LogLevel) {
        if isCleaningUp {
            startAfterCleanup = (appUrl, logLevel)
            return
        }
        self.appUrl = appUrl
        appOrigin = SdkCoreOrigin(appUrl)
        self.logLevel = logLevel
        switch state {
        case .loading, .ready:
            return
        case .idle, .broken:
            load()
        }
    }

    /// Asks the Loader for a copy; calls wait meanwhile. A pick that comes back after a `cleanup` or a
    /// shutdown is dropped.
    private func load() {
        generation += 1
        let loadGeneration = generation
        state = .loading
        dependencies.loader.pickCopy(appUrl: appUrl ?? "") { [weak self] source in
            guard let self else { return }
            self.queue.async {
                guard self.generation == loadGeneration, self.state == .loading else { return }
                self.run(source)
            }
        }
    }

    private func run(_ picked: SdkCoreSource?) {
        guard let source = picked else {
            breakDown("SDK Core could not start: the bundled copy is missing")
            return
        }
        let runGeneration = generation
        self.source = source
        dependencies.loader.willStart(source)
        do {
            engine = try SdkCoreEngine(
                source: source.code, sourceName: source.name, queue: queue,
                send: { [weak self] json in
                    guard let self else { return }
                    self.queue.async { self.handle(json, generation: runGeneration) }
                },
                onUncaughtException: { [weak self] message in
                    self?.dependencies.log(.error, "SDK Core threw: \(message)")
                })
        } catch {
            copyFailed("SDK Core \(source.version) (\(source.kind.rawValue)) could not start: \(error)")
            return
        }

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.generation == runGeneration, self.state == .loading else { return }
            self.sendToCore(["type": "stop"])
            self.copyFailed(
                "SDK Core \(source.version) (\(source.kind.rawValue)) sent no ready within "
                    + "\(Int(self.dependencies.readyTimeout)) s")
        }
        readyTimeoutItem = timeout
        queue.asyncAfter(deadline: .now() + dependencies.readyTimeout, execute: timeout)

        sendToCore(
            SdkCoreStartMessage.make(
                saved: dependencies.storage.read(), oldSdkData: dependencies.oldSdkData(), logLevel: logLevel))
    }

    /// The running copy failed before `ready`. A downloaded copy gives way to the bundled one, started on
    /// the next turn of the queue so nothing of the failed engine is still on the stack; the bundled copy
    /// failing breaks the shell.
    private func copyFailed(_ reason: String) {
        guard let failed = source, failed.kind == .downloaded else {
            breakDown(reason)
            return
        }
        dependencies.log(.error, "\(reason). It is removed; the bundled copy starts instead.")
        tearDownEngine(sendStop: false)
        source = nil
        dependencies.loader.didFail(failed)
        let fallbackGeneration = generation
        queue.async {
            guard self.generation == fallbackGeneration, self.state == .loading else { return }
            self.run(self.dependencies.loader.bundledCopy())
        }
    }

    /// The copy is unusable: one error, every waiting call ends as `not_setup`, and the next `start`
    /// tries again. The app carries on without surveys.
    private func breakDown(_ reason: String) {
        dependencies.log(.error, "\(reason). Surveys stay off until the next setup.")
        tearDownEngine(sendStop: false)
        state = .broken
        calls.failAll(code: SdkCoreCommandResult.notSetupCode, message: reason)
    }

    private func tearDownEngine(sendStop: Bool) {
        if sendStop, engine != nil {
            sendToCore(["type": "stop"])
        }
        readyTimeoutItem?.cancel()
        readyTimeoutItem = nil
        engine?.stop()
        engine = nil
        generation += 1
        surveys.reset()
    }

    private func finishCleanup() {
        tearDownEngine(sendStop: true)
        state = .idle
        isCleaningUp = false
        // Anything still open belonged to the engine that just stopped.
        calls.failAll(code: SdkCoreCommandResult.notSetupCode, message: "Cleaned up")
        calls.takeOver(callsAfterCleanup)
        let completions = cleanupCompletions
        cleanupCompletions = []
        for completion in completions { completion() }
        if let pending = startAfterCleanup {
            startAfterCleanup = nil
            startOnQueue(appUrl: pending.appUrl, logLevel: pending.logLevel)
        }
    }
}

// MARK: - Commands

extension SdkCoreShell {
    private func makeCall(
        _ name: String, args: [String: Any], completion: ((SdkCoreCommandResult) -> Void)?
    ) -> SdkCoreCall {
        nextCallId += 1
        return SdkCoreCall(id: "call-\(nextCallId)", name: name, args: args, completion: completion)
    }

    private func enqueueOrSend(_ call: SdkCoreCall) {
        switch state {
        case .broken:
            call.finish(.failure(code: SdkCoreCommandResult.notSetupCode, message: "SDK Core didn't load"))
        case .ready:
            send(call)
        case .idle, .loading:
            calls.wait(call)
        }
    }

    private func send(_ call: SdkCoreCall) {
        calls.sent(call)
        guard sendToCore(["type": "command", "id": call.id, "name": call.name, "args": call.args]) else {
            // Never reached SDK Core, so no answer comes: end it here.
            _ = calls.answered(call.id)
            call.finish(.failure(code: "invalid_input", message: "The arguments could not be sent as JSON"))
            return
        }
    }

    private func settle(_ message: [String: Any]) {
        guard let id = message["id"] as? String, let call = calls.answered(id) else { return }
        if message["ok"] as? Bool == true {
            call.finish(.ok)
            return
        }
        let error = message["error"] as? [String: Any]
        call.finish(
            .failure(
                code: error?["code"] as? String ?? "unknown",
                message: error?["message"] as? String ?? "SDK Core sent no message"))
    }
}

// MARK: - Messages

extension SdkCoreShell {
    /// False when the message could not be encoded. A throw inside SDK Core still counts as delivered.
    @discardableResult
    private func sendToCore(_ message: [String: Any]) -> Bool {
        guard let engine else { return true }
        guard JSONSerialization.isValidJSONObject(message),
            let data = try? JSONSerialization.data(withJSONObject: message),
            let json = String(data: data, encoding: .utf8)
        else {
            dependencies.log(.error, "Could not encode a \(message["type"] ?? "") message for SDK Core")
            return false
        }
        dependencies.observeToCore(json)
        do {
            try engine.receive(json)
        } catch {
            if state == .loading, message["type"] as? String == "start" {
                copyFailed(
                    "SDK Core \(source?.version ?? "") (\(source?.kind.rawValue ?? "unknown")) threw during start: \(error)"
                )
            } else {
                dependencies.log(.error, "SDK Core threw: \(error)")
            }
        }
        return true
    }

    private func handle(_ json: String, generation messageGeneration: Int) {
        guard messageGeneration == generation, state == .loading || state == .ready,
            let data = json.data(using: .utf8),
            let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let type = message["type"] as? String
        else { return }
        messageHandlers[type]?(message)
    }

    private func handleReady(_ message: [String: Any]) {
        guard state == .loading else { return }
        readyTimeoutItem?.cancel()
        readyTimeoutItem = nil
        let coreVersion = message["coreVersion"] as? String ?? "unknown"
        let kind = source?.kind.rawValue ?? "unknown"
        let protocolVersion = message["protocol"] as? Int
        let expected = SdkCoreStartMessage.protocolVersion
        guard protocolVersion == expected else {
            sendToCore(["type": "stop"])
            copyFailed(
                "Refused SDK Core \(coreVersion) (\(kind)): protocol "
                    + "\(protocolVersion.map(String.init) ?? "missing"), this shell speaks \(expected)")
            return
        }
        state = .ready
        dependencies.log(.info, "SDK Core \(coreVersion) (\(kind)), protocol \(expected)")
        if let source {
            dependencies.loader.didStart(source)
        }
        for call in calls.takeWaiting() { send(call) }
    }

    private func log(_ message: [String: Any]) {
        guard let text = message["message"] as? String else { return }
        let level: LogLevel
        switch message["level"] as? String {
        case "error": level = .error
        case "warn": level = .warning
        case "info": level = .info
        default: level = .debug
        }
        dependencies.log(level, text)
    }

    /// An answer for an engine that has gone since is dropped; SDK Core ignores late answers anyway.
    private func answerHttp(_ message: [String: Any]) {
        let requestGeneration = generation
        http.answer(message, appOrigin: appOrigin) { [weak self] response in
            guard let self else { return }
            self.queue.async {
                guard self.generation == requestGeneration else { return }
                self.sendToCore(response)
            }
        }
    }
}
