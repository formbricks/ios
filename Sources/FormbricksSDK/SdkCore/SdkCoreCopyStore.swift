import Foundation

/// What the Loader knows about the stored copy: where it came from and what the manifest said about it.
struct SdkCoreStoredCopy: Codable, Equatable {
    let appUrl: String
    let protocolVersion: Int
    let version: String
    let sha256: String

    enum CodingKeys: String, CodingKey {
        case appUrl
        case protocolVersion = "protocol"
        case version
        case sha256
    }
}

/// The one hash the Loader never downloads again, and the SDK release that marked it: a new release
/// may run that copy fine, so it forgets the mark.
struct SdkCoreBadCopy: Codable, Equatable {
    let sha256: String
    let sdkVersion: String
}

/// The Loader's files, one folder per app URL (spec section 5):
/// `Application Support/com.formbricks.sdk/sdk-core/<key>/` holds the stored copy (`<sha256>.umd.cjs`
/// and `copy.json`), the bad hash (`bad.json`) and the crash-guard note (`starting`).
///
/// The folder is the SDK's own, never the host app's shared space, and it is excluded from backup: a
/// restored device downloads a fresh copy instead. A file that can't be read counts as missing.
///
/// Not thread-safe: the Loader uses it on its own queue only.
final class SdkCoreCopyStore {
    private static let infoFile = "copy.json"
    private static let badFile = "bad.json"
    private static let noteFile = "starting"
    private static let codeExtension = "umd.cjs"

    private let root: URL?
    private let fileManager = FileManager.default

    init(root: URL? = SdkCoreCopyStore.defaultRoot()) {
        self.root = root
    }

    static func defaultRoot() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.formbricks.sdk", isDirectory: true)
            .appendingPathComponent("sdk-core", isDirectory: true)
    }

    /// The folder for `appUrl`. Named by a hash, so any app URL makes a safe file name.
    func folder(for appUrl: String) -> URL? {
        let key = SdkCoreHash.sha256(Data(SdkCoreAppUrl.normalized(appUrl).utf8)).prefix(32)
        return root?.appendingPathComponent(String(key), isDirectory: true)
    }

    // MARK: - The stored copy

    func copyInfo(for appUrl: String) -> SdkCoreStoredCopy? {
        read(SdkCoreStoredCopy.self, Self.infoFile, appUrl)
    }

    func copyBytes(_ info: SdkCoreStoredCopy, for appUrl: String) -> Data? {
        guard let folder = folder(for: appUrl) else { return nil }
        return try? Data(contentsOf: folder.appendingPathComponent(Self.codeFileName(info.sha256)))
    }

    /// Replaces the stored copy. The file goes first, under its own hash, and `copy.json` then points at
    /// it in one atomic write: an interrupted save leaves the last good copy in place.
    func saveCopy(_ info: SdkCoreStoredCopy, bytes: Data) throws {
        let folder = try makeFolder(for: info.appUrl)
        try bytes.write(to: folder.appendingPathComponent(Self.codeFileName(info.sha256)), options: .atomic)
        try JSONEncoder().encode(info).write(to: folder.appendingPathComponent(Self.infoFile), options: .atomic)
        removeCodeFiles(in: folder, except: Self.codeFileName(info.sha256))
    }

    func deleteCopy(for appUrl: String) {
        guard let folder = folder(for: appUrl) else { return }
        try? fileManager.removeItem(at: folder.appendingPathComponent(Self.infoFile))
        removeCodeFiles(in: folder, except: nil)
    }

    // MARK: - The bad hash

    func badCopy(for appUrl: String) -> SdkCoreBadCopy? {
        read(SdkCoreBadCopy.self, Self.badFile, appUrl)
    }

    func setBadCopy(_ bad: SdkCoreBadCopy, for appUrl: String) {
        guard let folder = try? makeFolder(for: appUrl), let data = try? JSONEncoder().encode(bad) else { return }
        try? data.write(to: folder.appendingPathComponent(Self.badFile), options: .atomic)
    }

    func clearBadCopy(for appUrl: String) {
        remove(Self.badFile, appUrl)
    }

    // MARK: - The crash-guard note

    /// The hash of the stored copy that was starting and has not sent `ready` since.
    func startingNote(for appUrl: String) -> String? {
        guard let folder = folder(for: appUrl),
            let data = try? Data(contentsOf: folder.appendingPathComponent(Self.noteFile))
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func setStartingNote(_ sha256: String, for appUrl: String) {
        guard let folder = try? makeFolder(for: appUrl) else { return }
        try? Data(sha256.utf8).write(to: folder.appendingPathComponent(Self.noteFile), options: .atomic)
    }

    func clearStartingNote(for appUrl: String) {
        remove(Self.noteFile, appUrl)
    }

    // MARK: - Files

    private static func codeFileName(_ sha256: String) -> String {
        "\(sha256).\(codeExtension)"
    }

    private func makeFolder(for appUrl: String) throws -> URL {
        guard var root, let folder = folder(for: appUrl) else { throw CocoaError(.fileNoSuchFile) }
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        return folder
    }

    private func read<Value: Decodable>(_ type: Value.Type, _ name: String, _ appUrl: String) -> Value? {
        guard let folder = folder(for: appUrl),
            let data = try? Data(contentsOf: folder.appendingPathComponent(name))
        else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func remove(_ name: String, _ appUrl: String) {
        guard let folder = folder(for: appUrl) else { return }
        try? fileManager.removeItem(at: folder.appendingPathComponent(name))
    }

    private func removeCodeFiles(in folder: URL, except kept: String?) {
        let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in names where name.hasSuffix(".\(Self.codeExtension)") && name != kept {
            try? fileManager.removeItem(at: folder.appendingPathComponent(name))
        }
    }
}
