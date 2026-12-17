import Foundation

/// The `start` message the iOS shell sends. Its shape is pinned by the monorepo fixture
/// `packages/sdk-core/src/tests/shell-starts/ios-2.4.0.json`: SDK Core never sends a shell a message
/// it didn't list in `features`, so a change here needs a new fixture there. The optional
/// `preferredLanguages` key is left out of that fixture: it depends on the device.
enum SdkCoreStartMessage {
    static let protocolVersion = 1
    static let platform = "ios"
    /// The shell release this code ships in; SDK Core sees it as `start.sdkVersion`. Must equal the release
    /// tag's MAJOR.MINOR.PATCH: `scripts/release/check-sdk-version.sh` fails the release otherwise.
    static let sdkVersion = "2.4.0"

    /// `oldSdkData` is what the released 2.3 SDK saved, handed over once (`OldSdkMigration`).
    /// `preferredLanguages` is the device's language list, most preferred first; an app's own language
    /// setting already comes first in `Locale.preferredLanguages`.
    static func make(
        saved: String?, oldSdkData: [String: Any]?, logLevel: LogLevel,
        preferredLanguages: [String] = []
    ) -> [String: Any] {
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
        let languages = cleanLanguages(preferredLanguages)
        // Optional for SDK Core: an empty list is left out, and there is no made-up fallback.
        if !languages.isEmpty {
            message["preferredLanguages"] = languages
        }
        return message
    }

    /// The tags as iOS gives them, in order, without empty strings, `und` or repeats. Repeats are
    /// matched without case, as SDK Core does; the first one's text stays.
    static func cleanLanguages(_ languages: [String]) -> [String] {
        var seen = Set<String>()
        return languages.filter { tag in
            let key = tag.lowercased()
            return !tag.isEmpty && key != "und" && seen.insert(key).inserted
        }
    }

    static func coreLogLevel(_ level: LogLevel) -> String {
        switch level {
        case .verbose, .debug: return "debug"
        case .info: return "info"
        case .warning: return "warn"
        case .error, .none: return "error"
        }
    }
}
