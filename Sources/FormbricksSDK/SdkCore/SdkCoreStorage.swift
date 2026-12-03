import Foundation

/// The one string SDK Core saves (spec section 4). The shell reads it once, as `start.saved`, and after
/// that only writes what SDK Core sends in `storage.save` and `storage.remove`.
protocol SdkCoreStorage: AnyObject {
    func read() -> String?
    func save(_ value: String)
    func remove()
}

/// `formbricks-ios` in `UserDefaults(suiteName: "com.formbricks.sdk")`: a Formbricks-only file, so nothing
/// lands in the host app's `UserDefaults.standard`.
///
/// The keys the released 2.3 SDK wrote are not read here; moving them over is ENG-7741, which passes them
/// to SDK Core as `start.oldSdkData` (see `SdkCoreShell.Dependencies.oldSdkData`).
final class UserDefaultsSdkCoreStorage: SdkCoreStorage {
    static let suiteName = "com.formbricks.sdk"
    static let key = "formbricks-ios"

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
    }

    func remove() {
        defaults?.removeObject(forKey: key)
    }
}
