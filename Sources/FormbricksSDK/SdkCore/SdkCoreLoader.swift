import Foundation

/// Picks which SDK Core copy the shell runs, and hears how it went. The shell calls these on its queue.
protocol SdkCoreLoading: AnyObject {
    /// The copy to start for `appUrl`. `completion` runs once, on any thread.
    func pickCopy(appUrl: String, completion: @escaping (SdkCoreSource?) -> Void)
    /// The copy shipped in the SDK, for when a picked copy fails.
    func bundledCopy() -> SdkCoreSource?
    /// Right before a copy starts.
    func willStart(_ source: SdkCoreSource)
    /// The copy sent `ready` and speaks this shell's protocol.
    func didStart(_ source: SdkCoreSource)
    /// The copy threw during `start`, sent no `ready` in time or speaks another protocol.
    func didFail(_ source: SdkCoreSource)
}

/// The Loader (spec section 5): a small part of the shell, never of SDK Core, because SDK Core can't
/// vouch for itself and a bug in its own update code would block its own fix.
///
/// - First start (no stored copy): read `<appUrl>/js/sdk/mobile.json`, download the copy for this
///   shell's protocol, check its SHA-256, store it and run it, all within `firstStartDeadline`. Any
///   failure runs the bundled copy.
/// - Later starts: run the stored copy only if it came from the same app URL, has this shell's
///   protocol, passes the hash check again and isn't marked bad. Otherwise the bundled copy runs.
/// - After `ready`, unless this start read it already: read the manifest in the background. A
///   different hash is downloaded, checked and replaces the stored copy for the next start; there is
///   no "is it newer?" check, so a rollback is the manifest naming an older copy. A 404 deletes the
///   stored copy; a network error or any other status deletes nothing.
/// - A copy that fails while starting (see `didFail`) is deleted and its hash marked bad. The crash
///   guard writes "starting <hash>" before a stored copy starts and clears it on `ready`; a note found
///   on the next start marks that copy bad too.
/// - The bad hash is never downloaded again. It is forgotten when the manifest names another hash or
///   the SDK release changes.
/// - A hash mismatch never crashes: the file doesn't run, and an `error` names both hashes and what
///   runs instead.
///
/// Trust boundary: the file and its hash both come from the app URL's server over TLS, so the check
/// catches cut-off downloads, stale or mixed CDN copies and corrupted files, not a compromised server.
/// Only the app URL's origin is ever fetched.
final class SdkCoreLoader: SdkCoreLoading {
    struct Limits {
        /// The first start's budget for the manifest and the download together.
        var firstStartDeadline: TimeInterval = 10
        var requestTimeout: TimeInterval = 10
        var maxManifestBytes = 64 * 1024
        var maxFileBytes = 2 * 1024 * 1024
    }

    private let queue = DispatchQueue(label: "com.formbricks.sdkcore.loader")
    private let store: SdkCoreCopyStore
    private let fetcher: SdkCoreFileFetching
    private let bundled: () -> SdkCoreSource?
    private let log: (LogLevel, String) -> Void
    private let limits: Limits
    private let sdkVersion: String
    private let protocolVersion = SdkCoreStartMessage.protocolVersion

    /// The app URL of the latest start. Only touched on `queue`.
    private var appUrl: String?
    /// Whether this start read the manifest already, so `ready` doesn't read it a second time.
    private var readManifestThisStart = false

    init(
        store: SdkCoreCopyStore,
        fetcher: SdkCoreFileFetching,
        bundled: @escaping () -> SdkCoreSource?,
        log: @escaping (LogLevel, String) -> Void,
        limits: Limits = Limits(),
        sdkVersion: String = SdkCoreStartMessage.sdkVersion
    ) {
        self.store = store
        self.fetcher = fetcher
        self.bundled = bundled
        self.log = log
        self.limits = limits
        self.sdkVersion = sdkVersion
    }

    // MARK: - SdkCoreLoading

    func pickCopy(appUrl: String, completion: @escaping (SdkCoreSource?) -> Void) {
        let appUrl = SdkCoreAppUrl.normalized(appUrl)
        queue.async {
            self.appUrl = appUrl
            self.readManifestThisStart = false
            let isLaterStart = self.store.copyInfo(for: appUrl) != nil
            self.forgetBadCopyFromAnotherRelease(appUrl)
            self.applyCrashGuard(appUrl)
            if isLaterStart {
                completion(self.storedSource(appUrl) ?? self.bundled())
            } else {
                self.firstStart(appUrl, completion: completion)
            }
        }
    }

    func bundledCopy() -> SdkCoreSource? {
        bundled()
    }

    /// Synchronous: the note must be on disk before the copy runs, or a crash would go unnoticed.
    func willStart(_ source: SdkCoreSource) {
        guard source.kind == .downloaded else { return }
        queue.sync {
            guard let appUrl else { return }
            store.setStartingNote(source.sha256, for: appUrl)
        }
    }

    func didStart(_ source: SdkCoreSource) {
        queue.async {
            guard let appUrl = self.appUrl else { return }
            if source.kind == .downloaded {
                self.store.clearStartingNote(for: appUrl)
            }
            guard !self.readManifestThisStart else { return }
            self.readManifestThisStart = true
            self.update(appUrl, isFirstStart: false) { _ in }
        }
    }

    func didFail(_ source: SdkCoreSource) {
        guard source.kind == .downloaded else { return }
        queue.async {
            guard let appUrl = self.appUrl else { return }
            self.markBad(source.sha256, appUrl)
        }
    }

    // MARK: - Starting

    private func firstStart(_ appUrl: String, completion: @escaping (SdkCoreSource?) -> Void) {
        let pick = PendingPick(completion)
        queue.asyncAfter(deadline: .now() + limits.firstStartDeadline) { [weak self] in
            guard let self, pick.isPending else { return }
            self.log(
                .warning,
                "SDK Core could not be downloaded within \(Self.seconds(self.limits.firstStartDeadline)); "
                    + "the bundled copy runs instead")
            pick.finish(self.bundled())
        }
        readManifestThisStart = true
        // A download that lands after the deadline is still stored, for the next start.
        update(appUrl, isFirstStart: true) { downloaded in
            guard pick.isPending else { return }
            pick.finish(downloaded ?? self.bundled())
        }
    }

    /// The stored copy, if it may run. One that may not is deleted, so the next update replaces it.
    private func storedSource(_ appUrl: String) -> SdkCoreSource? {
        guard let info = store.copyInfo(for: appUrl) else { return nil }
        if let problem = problem(with: info, appUrl) {
            log(.warning, "The stored SDK Core \(info.version) doesn't run: \(problem). The bundled copy runs instead.")
            store.deleteCopy(for: appUrl)
            return nil
        }
        guard let bytes = store.copyBytes(info, for: appUrl), let code = String(data: bytes, encoding: .utf8) else {
            log(.warning, "The stored SDK Core \(info.version) could not be read. The bundled copy runs instead.")
            store.deleteCopy(for: appUrl)
            return nil
        }
        let actual = SdkCoreHash.sha256(bytes)
        guard actual == info.sha256 else {
            log(
                .error,
                "The stored SDK Core \(info.version) failed the hash check: expected \(info.sha256), "
                    + "found \(actual). It doesn't run; the bundled copy runs instead.")
            store.deleteCopy(for: appUrl)
            return nil
        }
        return SdkCoreSource(code: code, version: info.version, sha256: info.sha256, kind: .downloaded)
    }

    private func problem(with info: SdkCoreStoredCopy, _ appUrl: String) -> String? {
        if info.appUrl != appUrl {
            return "it came from another app URL"
        }
        if info.protocolVersion != protocolVersion {
            return "it speaks protocol \(info.protocolVersion), this shell speaks \(protocolVersion)"
        }
        if store.badCopy(for: appUrl)?.sha256 == info.sha256 {
            return "it is marked bad"
        }
        return nil
    }

    private func applyCrashGuard(_ appUrl: String) {
        guard let hash = store.startingNote(for: appUrl) else { return }
        log(
            .warning,
            "SDK Core \(hash.prefix(12)) sent no ready on the last start; it counts as bad and doesn't run again")
        markBad(hash, appUrl)
    }

    private func markBad(_ hash: String, _ appUrl: String) {
        if store.copyInfo(for: appUrl)?.sha256 == hash {
            store.deleteCopy(for: appUrl)
        }
        store.setBadCopy(SdkCoreBadCopy(sha256: hash, sdkVersion: sdkVersion), for: appUrl)
        store.clearStartingNote(for: appUrl)
    }

    private func forgetBadCopyFromAnotherRelease(_ appUrl: String) {
        guard let bad = store.badCopy(for: appUrl), bad.sdkVersion != sdkVersion else { return }
        store.clearBadCopy(for: appUrl)
    }

    /// What runs instead of a download that failed its check, for the error line.
    private func fallback(_ update: Update) -> String {
        if update.isFirstStart {
            return "the bundled copy runs instead"
        }
        guard let info = store.copyInfo(for: update.appUrl) else { return "the bundled copy stays in use" }
        return "the stored SDK Core \(info.version) stays in use"
    }

    private static func seconds(_ interval: TimeInterval) -> String {
        "\(Int(interval.rounded(.up))) s"
    }
}

// MARK: - Reading the manifest and downloading

extension SdkCoreLoader {
    private struct Update {
        let appUrl: String
        let manifestURL: URL
        let appOrigin: SdkCoreOrigin
        /// On a first start a failed download means the bundled copy runs; later, what is stored stays.
        let isFirstStart: Bool
        /// The downloaded copy, now stored, or nil when nothing new was stored.
        let completion: (SdkCoreSource?) -> Void
    }

    /// Reads the manifest and stores the copy it names for this shell's protocol, if it is new.
    private func update(
        _ appUrl: String, isFirstStart: Bool, completion: @escaping (SdkCoreSource?) -> Void
    ) {
        guard let manifestURL = SdkCoreManifest.url(appUrl: appUrl), let appOrigin = SdkCoreOrigin(appUrl) else {
            completion(nil)
            return
        }
        let update = Update(
            appUrl: appUrl, manifestURL: manifestURL, appOrigin: appOrigin, isFirstStart: isFirstStart,
            completion: completion)
        fetcher.fetch(manifestURL, timeout: limits.requestTimeout) { outcome in
            self.queue.async { self.readManifest(outcome, update) }
        }
    }

    private func readManifest(_ outcome: SdkCoreFetchOutcome, _ update: Update) {
        guard case .response(let status, let body) = outcome else {
            log(.debug, "GET \(update.manifestURL.absoluteString) → network error")
            return update.completion(nil)
        }
        log(.debug, "GET \(update.manifestURL.absoluteString) → \(status)")
        if status == 404 {
            // No manifest: a server from before 6.3, or one that withdrew SDK Core downloads.
            if store.copyInfo(for: update.appUrl) != nil {
                log(.info, "The server has no SDK Core manifest; removed the stored copy")
                store.deleteCopy(for: update.appUrl)
            }
            return update.completion(nil)
        }
        guard (200..<300).contains(status) else { return update.completion(nil) }
        guard body.count <= limits.maxManifestBytes,
            let manifest = try? JSONDecoder().decode(SdkCoreManifest.self, from: body)
        else {
            log(.warning, "The SDK Core manifest could not be read")
            return update.completion(nil)
        }
        guard let copy = manifest.copy(forProtocol: protocolVersion) else {
            log(.debug, "The SDK Core manifest names no copy for protocol \(protocolVersion)")
            return update.completion(nil)
        }
        download(copy, update)
    }

    private func download(_ copy: SdkCoreManifestCopy, _ update: Update) {
        let expected = copy.sha256.lowercased()
        if let bad = store.badCopy(for: update.appUrl) {
            guard bad.sha256 != expected else {
                log(.debug, "SDK Core \(copy.version) is marked bad; not downloading it again")
                return update.completion(nil)
            }
            store.clearBadCopy(for: update.appUrl)
        }
        if store.copyInfo(for: update.appUrl)?.sha256 == expected {
            return update.completion(nil)
        }
        guard
            let fileURL = SdkCoreManifest.fileURL(
                of: copy, manifestURL: update.manifestURL, appOrigin: update.appOrigin)
        else {
            log(.warning, "Refused SDK Core \(copy.version) at \(copy.url): only the app URL's origin is used")
            return update.completion(nil)
        }
        fetcher.fetch(fileURL, timeout: limits.requestTimeout) { outcome in
            self.queue.async { self.checkAndStore(outcome, of: copy, from: fileURL, update) }
        }
    }

    private func checkAndStore(
        _ outcome: SdkCoreFetchOutcome, of copy: SdkCoreManifestCopy, from fileURL: URL, _ update: Update
    ) {
        let expected = copy.sha256.lowercased()
        guard case .response(let status, let bytes) = outcome else {
            log(.debug, "GET \(fileURL.absoluteString) → network error")
            return update.completion(nil)
        }
        log(.debug, "GET \(fileURL.absoluteString) → \(status)")
        guard (200..<300).contains(status) else { return update.completion(nil) }
        guard bytes.count <= limits.maxFileBytes else {
            log(.warning, "SDK Core \(copy.version) is larger than \(limits.maxFileBytes) bytes; it isn't used")
            return update.completion(nil)
        }
        let actual = SdkCoreHash.sha256(bytes)
        guard actual == expected else {
            log(
                .error,
                "SDK Core \(copy.version) failed the hash check: the manifest says \(expected), the download "
                    + "is \(actual). It doesn't run; \(fallback(update)).")
            return update.completion(nil)
        }
        guard let code = String(data: bytes, encoding: .utf8) else {
            log(.warning, "SDK Core \(copy.version) is not UTF-8 text; it isn't used")
            return update.completion(nil)
        }
        let info = SdkCoreStoredCopy(
            appUrl: update.appUrl, protocolVersion: copy.protocolVersion, version: copy.version, sha256: expected)
        do {
            try store.saveCopy(info, bytes: bytes)
        } catch {
            log(.warning, "SDK Core \(copy.version) could not be stored: \(error)")
            return update.completion(nil)
        }
        log(.debug, "Stored SDK Core \(copy.version)")
        update.completion(SdkCoreSource(code: code, version: copy.version, sha256: expected, kind: .downloaded))
    }
}

/// The first start's answer: the download or the deadline, whichever comes first. Used on the
/// Loader's queue only.
private final class PendingPick {
    private var completion: ((SdkCoreSource?) -> Void)?

    init(_ completion: @escaping (SdkCoreSource?) -> Void) {
        self.completion = completion
    }

    var isPending: Bool { completion != nil }

    func finish(_ source: SdkCoreSource?) {
        let completion = self.completion
        self.completion = nil
        completion?(source)
    }
}
