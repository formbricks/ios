import Foundation

/// How SDK Core answered a command: `command.result` with `ok`, or with an error code and message.
enum SdkCoreCommandResult: Equatable {
    case ok
    case failure(code: String, message: String)

    static let notSetupCode = "not_setup"
    /// Not an SDK Core code: the shell dropped the call because 100 newer ones were waiting.
    static let droppedCode = "dropped"
}

struct SdkCoreCall {
    let id: String
    let name: String
    let args: [String: Any]
    let completion: ((SdkCoreCommandResult) -> Void)?

    func finish(_ result: SdkCoreCommandResult) {
        completion?(result)
    }
}

/// The calls that wait for SDK Core, and those sent but not yet answered. Calls made before `ready`
/// wait here, at most `limit` of them: the oldest is dropped with a warning (spec section 3), but
/// never a `setup`, since SDK Core refuses every other call until it has run.
///
/// Not thread-safe: the shell uses it on its queue only.
final class SdkCoreCalls {
    static let limit = 100

    private let log: (LogLevel, String) -> Void
    private var waiting: [SdkCoreCall] = []
    private var inFlight: [String: SdkCoreCall] = [:]

    init(log: @escaping (LogLevel, String) -> Void) {
        self.log = log
    }

    func wait(_ call: SdkCoreCall) {
        waiting.append(call)
        guard waiting.count > Self.limit else { return }
        let dropped = waiting.remove(at: waiting.firstIndex { $0.name != "setup" } ?? 0)
        log(.warning, "Dropped \"\(dropped.name)\": \(Self.limit) calls already wait for SDK Core")
        dropped.finish(.failure(code: SdkCoreCommandResult.droppedCode, message: "Too many calls waited for SDK Core"))
    }

    /// The waiting calls, oldest first, which no longer wait here.
    func takeWaiting() -> [SdkCoreCall] {
        defer { waiting = [] }
        return waiting
    }

    /// Moves the waiting calls of `other` in behind these.
    func takeOver(_ other: SdkCoreCalls) {
        for call in other.takeWaiting() { wait(call) }
    }

    /// Whether a `name` call waits here or was sent and not yet answered.
    func hasUnanswered(_ name: String) -> Bool {
        waiting.contains { $0.name == name } || inFlight.values.contains { $0.name == name }
    }

    func sent(_ call: SdkCoreCall) {
        inFlight[call.id] = call
    }

    /// The call `id` names, which is no longer in flight; nil for an id this shell never sent.
    func answered(_ id: String) -> SdkCoreCall? {
        inFlight.removeValue(forKey: id)
    }

    func failAll(code: String, message: String) {
        let calls = takeWaiting() + Array(inFlight.values)
        inFlight = [:]
        for call in calls { call.finish(.failure(code: code, message: message)) }
    }
}
