import Foundation

/// The `start` message the iOS shell sends. Its shape is pinned by the monorepo fixture
/// `packages/sdk-core/src/tests/shell-starts/ios-2.4.0.json`: SDK Core never sends a shell a message
/// it didn't list in `features`, so a change here needs a new fixture there.
enum SdkCoreStartMessage {
    static let protocolVersion = 1
    static let platform = "ios"
    /// The shell release this code ships in; SDK Core sees it as `start.sdkVersion`.
    static let sdkVersion = "2.4.0"

    /// `oldSdkData` is what the released 2.3 SDK saved, handed over once (`OldSdkMigration`).
    static func make(saved: String?, oldSdkData: [String: Any]?, logLevel: LogLevel) -> [String: Any] {
        var message: [String: Any] = [
            "type": "start",
            "protocol": protocolVersion,
            // The optional messages this shell understands: none yet.
            "features": [String](),
            "platform": platform,
            "sdkVersion": sdkVersion,
            "saved": saved ?? NSNull(),
            "logLevel": coreLogLevel(logLevel),
            // Only the web and Flutter's debug level turn on SDK Core's debug mode.
            "debug": false,
        ]
        if let oldSdkData {
            message["oldSdkData"] = oldSdkData
        }
        return message
    }

    /// The iOS log setting as SDK Core's `logLevel`: verbose/debug → debug, info → info,
    /// warning → warn, error/none → error.
    static func coreLogLevel(_ level: LogLevel) -> String {
        switch level {
        case .verbose, .debug: return "debug"
        case .info: return "info"
        case .warning: return "warn"
        case .error, .none: return "error"
        }
    }
}
