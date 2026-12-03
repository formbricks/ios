import Foundation

/// The storage migration (spec section 4, ENG-7625). Up to 2.3 the SDK saved its state under its own keys
/// in the host app's `UserDefaults.standard`. At the first start after the update, while SDK Core has
/// saved nothing yet, the shell reads those keys and hands them over once as `start.oldSdkData`; SDK Core
/// decides what they become.
///
/// - Trigger: `formbricks-ios` is empty and there is no migration marker. An app killed before SDK Core's
///   first save migrates again on the next start, which is harmless: the user keys are still there.
/// - Only the user's history comes over, with ISO dates. A value that doesn't decode is left out with a
///   `warn` naming its key; the rest still comes over.
/// - The old workspace keys are deleted (setup fetches the workspace again). The old user keys stay, so an
///   app that rolls back to 2.3 still sees the history as it was on migration day, until a `logout` or
///   `cleanup` passes through and clears them.
///
/// Only ever reads or removes keys in `UserDefaults.standard`; it never writes one.
final class OldSdkMigration {
    /// The keys every SDK up to 2.3 saved the user under. Dates are seconds since 1970, except
    /// `displaysKey`, a JSON list whose `createdAt` values are date strings.
    enum UserKey {
        static let userId = "userIdKey"
        static let contactId = "contactIdKey"
        static let segments = "segmentsKey"
        static let displays = "displaysKey"
        static let responses = "responsesKey"
        static let lastDisplayedAt = "lastDisplayedAtKey"
        static let expiresAt = "expiresAtKey"

        static let all = [userId, contactId, segments, displays, responses, lastDisplayedAt, expiresAt]
    }

    /// The workspace state 2.0–2.3 saved, and the environment state from before the workspace rename.
    static let workspaceKeys = ["workspaceResponseObjectKey", "environmentResponseObjectKey"]

    private let storage: SdkCoreStorage
    private let oldDefaults: UserDefaults
    private let log: (LogLevel, String) -> Void

    init(storage: SdkCoreStorage, oldDefaults: UserDefaults = .standard, log: @escaping (LogLevel, String) -> Void) {
        self.storage = storage
        self.oldDefaults = oldDefaults
        self.log = log
    }

    /// `start.oldSdkData`, when the trigger holds and the old keys hold any history; nil otherwise.
    func handOver() -> [String: Any]? {
        guard storage.read() == nil, !storage.hasMigrationMarker else { return nil }
        let data = readOldSdkData()
        for key in Self.workspaceKeys where oldDefaults.object(forKey: key) != nil {
            oldDefaults.removeObject(forKey: key)
        }
        return data
    }

    /// For a `logout` or `cleanup`, so a rollback to 2.3 can't bring back a user who logged out.
    func clearOldUserKeys() {
        for key in UserKey.all where oldDefaults.object(forKey: key) != nil {
            oldDefaults.removeObject(forKey: key)
        }
    }

    // MARK: - Reading the old keys

    private struct Unreadable: Error {}

    private func readOldSdkData() -> [String: Any]? {
        var data: [String: Any] = [:]
        data["userId"] = read(UserKey.userId, decodeString)
        data["contactId"] = read(UserKey.contactId, decodeString)
        data["segments"] = read(UserKey.segments, decodeStrings)
        data["displays"] = read(UserKey.displays, decodeDisplays)
        data["responses"] = read(UserKey.responses, decodeStrings)
        data["lastDisplayAt"] = read(UserKey.lastDisplayedAt, decodeSeconds)
        return data.isEmpty ? nil : data
    }

    /// The value at `key`, or nil when there is none. `decode` returns nil for a value that means "none"
    /// and throws for one it can't read, which is logged by key only: the values can be user ids.
    private func read<Value>(_ key: String, _ decode: (Any) throws -> Value?) -> Value? {
        guard let raw = oldDefaults.object(forKey: key) else { return nil }
        do {
            return try decode(raw)
        } catch {
            log(.warning, "Old SDK data: skipped \(key), its value could not be read")
            return nil
        }
    }

    private func decodeString(_ raw: Any) throws -> String? {
        guard let value = raw as? String else { throw Unreadable() }
        return value.isEmpty ? nil : value
    }

    private func decodeStrings(_ raw: Any) throws -> [String]? {
        guard let value = raw as? [String] else { throw Unreadable() }
        return value
    }

    /// 2.3 read 0 as "never shown", like a missing value.
    private func decodeSeconds(_ raw: Any) throws -> String? {
        guard !(raw is String), let seconds = (raw as? NSNumber)?.doubleValue, seconds.isFinite, seconds >= 0
        else { throw Unreadable() }
        return seconds == 0 ? nil : Self.isoString(seconds: seconds)
    }

    private struct Display: Decodable {
        let surveyId: String
        let createdAt: String
    }

    /// The list as 2.3 decoded it: all or nothing. A display whose time can't be read is dropped alone.
    private func decodeDisplays(_ raw: Any) throws -> [[String: String]]? {
        guard let json = raw as? String else { throw Unreadable() }
        // 2.3 saved a `/user` answer without displays as `null`.
        if json == "null" { return nil }
        guard let displays = try? JSONDecoder().decode([Display].self, from: Data(json.utf8)) else {
            throw Unreadable()
        }
        var kept: [[String: String]] = []
        for display in displays {
            guard let createdAt = Self.isoString(displayTime: display.createdAt) else { continue }
            kept.append(["surveyId": display.surveyId, "createdAt": createdAt])
        }
        if kept.count < displays.count {
            let skipped = displays.count - kept.count
            log(.warning, "Old SDK data: skipped \(skipped) display(s) whose time could not be read")
        }
        return kept
    }

    // MARK: - Dates

    /// SDK Core's own date format, `Date.toISOString()`: UTC with milliseconds.
    private static func isoString(seconds: TimeInterval) -> String {
        let milliseconds = (seconds * 1000).rounded()
        let whole = (milliseconds / 1000).rounded(.down)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let base = formatter.string(from: Date(timeIntervalSince1970: whole))
        let fraction = Int(milliseconds - whole * 1000)
        return base.replacingOccurrences(of: "Z", with: String(format: ".%03dZ", fraction))
    }

    /// Display times are ISO strings: from `/user`, or written by 2.3 itself with a formatter that had no
    /// fixed locale, so on some devices only that same formatter reads them back.
    private static func isoString(displayTime: String) -> String? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plainIso = ISO8601DateFormatter()
        let written = DateFormatter()
        written.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"
        written.calendar = Calendar(identifier: .iso8601)
        written.timeZone = TimeZone(secondsFromGMT: 0)
        guard
            let date = iso.date(from: displayTime) ?? plainIso.date(from: displayTime)
                ?? written.date(from: displayTime)
        else { return nil }
        return isoString(seconds: date.timeIntervalSince1970)
    }
}
