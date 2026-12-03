import Foundation
import JavaScriptCore

/// One copy of SDK Core running in a bare JavaScriptCore context.
///
/// The context holds only the JS language plus `setTimeout` and `clearTimeout`, which this class adds
/// (spec section 3, "Runtime baseline"). JavaScriptCore itself adds a `console` on newer systems; it is
/// removed, so SDK Core can never come to rely on something only one platform has.
///
/// Every method must be called on `queue`, and timers fire on it too: a `JSContext` is not meant to be
/// entered from two threads at once, and SDK Core expects `receive` and `send` on one serial thread.
/// Promise jobs need nothing extra: JavaScriptCore runs them at the end of each call into JS.
final class SdkCoreEngine {
    enum LoadError: Error, CustomStringConvertible {
        case noContext
        case threw(String)
        case missingCreateSdkCore

        var description: String {
            switch self {
            case .noContext: return "JavaScriptCore could not create a context"
            case .threw(let message): return message
            case .missingCreateSdkCore: return "the file does not define formbricksSdkCore.createSdkCore"
            }
        }
    }

    /// Globals a bare engine must not have (the conformance check `baseline.globals`). Only `console`
    /// exists in JavaScriptCore today; the rest are removed too, in case a later version adds one.
    private static let globalsOutsideTheBaseline = [
        "console", "setInterval", "clearInterval", "setImmediate", "queueMicrotask", "structuredClone",
        "fetch", "XMLHttpRequest", "URL", "URLSearchParams", "crypto", "TextEncoder", "TextDecoder",
    ]

    private let queue: DispatchQueue
    private let context: JSContext
    private var receiveFunction: JSValue?
    private var timers: [Int: DispatchWorkItem] = [:]
    private var nextTimerId = 0
    private var isStopped = false
    /// The last exception JS threw, read and cleared after each call into JS.
    private var pendingException: String?
    private let onUncaughtException: (String) -> Void

    /// Evaluates `source`, then calls `formbricksSdkCore.createSdkCore(host)`. Throws when either throws
    /// or the global is missing. `send` gets each message SDK Core sends, on `queue`, while JS is still
    /// on the stack: it must not call back into the engine directly.
    init(
        source: String,
        sourceName: String,
        queue: DispatchQueue,
        send: @escaping (String) -> Void,
        onUncaughtException: @escaping (String) -> Void
    ) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let context = JSContext(virtualMachine: JSVirtualMachine()) else { throw LoadError.noContext }
        self.queue = queue
        self.context = context
        self.onUncaughtException = onUncaughtException

        context.exceptionHandler = { [weak self] _, exception in
            self?.pendingException = exception?.toString() ?? "unknown error"
        }
        for name in Self.globalsOutsideTheBaseline {
            context.evaluateScript("delete globalThis.\(name);")
        }
        installTimers()

        context.evaluateScript(source, withSourceURL: URL(string: "formbricks-sdk-core://\(sourceName)"))
        try throwPendingException()

        let kind = context.evaluateScript(
            "typeof (globalThis.formbricksSdkCore && globalThis.formbricksSdkCore.createSdkCore)")
        guard kind?.toString() == "function",
            let createSdkCore = context.objectForKeyedSubscript("formbricksSdkCore")?
                .objectForKeyedSubscript("createSdkCore"),
            let host = JSValue(newObjectIn: context)
        else {
            throw LoadError.missingCreateSdkCore
        }

        let sendBlock: @convention(block) (JSValue?) -> Void = { message in
            // The contract sends JSON strings only; anything else is not a message.
            guard let message, message.isString, let json = message.toString() else { return }
            send(json)
        }
        host.setObject(sendBlock, forKeyedSubscript: "send" as NSString)
        let core = createSdkCore.call(withArguments: [host])
        try throwPendingException()
        guard let receive = core?.objectForKeyedSubscript("receive"), receive.isObject else {
            throw LoadError.threw("createSdkCore returned no receive function")
        }
        receiveFunction = receive
    }

    /// Hands one JSON message to SDK Core. Throws what SDK Core threw, if anything.
    func receive(_ json: String) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !isStopped, let receiveFunction else { return }
        receiveFunction.call(withArguments: [json])
        try throwPendingException()
    }

    /// Cancels every timer and drops SDK Core. Nothing runs in this engine afterwards.
    func stop() {
        dispatchPrecondition(condition: .onQueue(queue))
        isStopped = true
        for timer in timers.values { timer.cancel() }
        timers.removeAll()
        receiveFunction = nil
    }

    var activeTimerCount: Int { timers.count }

    private func throwPendingException() throws {
        guard let exception = pendingException else { return }
        pendingException = nil
        throw LoadError.threw(exception)
    }

    private func installTimers() {
        let setTimeoutBlock: @convention(block) (JSValue?, JSValue?) -> Int = { [weak self] callback, delay in
            guard let self, let callback else { return 0 }
            let milliseconds = delay?.isNumber == true ? delay?.toDouble() ?? 0 : 0
            return self.startTimer(callback, milliseconds: milliseconds.isFinite ? max(0, milliseconds) : 0)
        }
        let clearTimeoutBlock: @convention(block) (JSValue?) -> Void = { [weak self] id in
            guard let self, let id, id.isNumber else { return }
            self.timers.removeValue(forKey: Int(id.toInt32()))?.cancel()
        }
        context.setObject(setTimeoutBlock, forKeyedSubscript: "setTimeout" as NSString)
        context.setObject(clearTimeoutBlock, forKeyedSubscript: "clearTimeout" as NSString)
    }

    /// Always on a later turn, even for a delay of 0: a callback that ran at once would break code that
    /// starts a timer before it finishes its own setup.
    private func startTimer(_ callback: JSValue, milliseconds: Double) -> Int {
        nextTimerId += 1
        let id = nextTimerId
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped, self.timers.removeValue(forKey: id) != nil else { return }
            callback.call(withArguments: [])
            if let exception = self.pendingException {
                self.pendingException = nil
                self.onUncaughtException(exception)
            }
        }
        timers[id] = item
        queue.asyncAfter(deadline: .now() + milliseconds / 1000, execute: item)
        return id
    }
}
