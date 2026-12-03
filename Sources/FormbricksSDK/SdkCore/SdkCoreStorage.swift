import Foundation

/// The one string SDK Core saves (spec section 4). The shell reads it once, as `start.saved`, and after
/// that only writes what SDK Core sends in `storage.save` and `storage.remove`.
protocol SdkCoreStorage: AnyObject {
    func read() -> String?
    /// Also writes the migration marker, the first time.
    func save(_ value: String)
    /// Removes the saved string only; the migration marker stays.
    func remove()
    /// Whether SDK Core has saved here before: then Old SDK data was handed over already, or there was none.
    var hasMigrationMarker: Bool { get }
}

/// `formbricks-ios` in `UserDefaults(suiteName: "com.formbricks.sdk")`: a Formbricks-only file, so nothing
/// lands in the host app's `UserDefaults.standard`.
///
/// `formbricks-ios-migrated` next to it is the migration marker (spec section 4): written with the first
/// save and never removed, so a reset that removes `formbricks-ios` can't bring the Old SDK data back.
final class UserDefaultsSdkCoreStorage: SdkCoreStorage {
    static let suiteName = "com.formbricks.sdk"
    static let key = "formbricks-ios"
    static let markerKey = "formbricks-ios-migrated"

    private let defaults: UserDefaults?
    private let key: String
    private let log: (LogLevel, String) -> Void

    init(
        suiteName: String = UserDefaultsSdkCoreStorage.suiteName,
        key: String = UserDefaultsSdkCoreStorage.key,
        log: @escaping (LogLevel, String) -> Void
    ) {
        self.defaults = UserDefaults(suiteName: suiteName)
        self.key = key
        self.log = log
    }

    func read() -> String? {
        defaults?.string(forKey: key)
    }

    func save(_ value: String) {
        guard let defaults else {
            log(.error, "Could not save the SDK state: UserDefaults suite \(Self.suiteName) is not available")
            return
        }
        defaults.set(value, forKey: key)
        // After the value: an app killed between the two writes keeps its saved data and gets the
        // marker on the next save, instead of a marker with nothing saved.
        if !defaults.bool(forKey: Self.markerKey) {
            defaults.set(true, forKey: Self.markerKey)
        }
    }

    var hasMigrationMarker: Bool {
        defaults?.bool(forKey: Self.markerKey) ?? false
    }

    func remove() {
        defaults?.removeObject(forKey: key)
    }
}
