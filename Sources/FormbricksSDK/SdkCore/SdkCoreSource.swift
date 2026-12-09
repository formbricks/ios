import CryptoKit
import Foundation

/// A copy of SDK Core the shell can run: its code, the version it was published as, and where it came
/// from, for the `SDK Core 0.0.1 (bundled), protocol 1` line.
struct SdkCoreSource {
    enum Kind: String {
        case bundled
        /// Downloaded from the app URL's server by the Loader, and checked against the manifest's hash.
        case downloaded
        /// For tests: the conformance script and other fakes.
        case test
    }

    let code: String
    let version: String
    let sha256: String
    let kind: Kind

    /// The file name inside the engine, so a stack trace names the copy.
    var name: String { "mobile.umd.cjs" }
}

/// The copy shipped inside the SDK, `Bundled/mobile.umd.cjs`, with the `{version, sha256}` it was
/// published with in `Bundled/mobile-build.json`.
///
/// Support window: it exists for servers before 6.3, which serve no SDK Core to download. It also covers
/// a first start without network and a downloaded copy that fails. Refresh it at SDK releases, not after
/// every SDK Core change. Planned removal: Formbricks 7.0, when servers before 6.3 are no longer supported.
enum BundledSdkCore {
    static let fileName = "mobile"
    static let fileExtension = "umd.cjs"
    static let buildInfoName = "mobile-build"

    private struct BuildInfo: Decodable {
        let version: String
        let sha256: String
    }

    static func load(from bundle: Bundle = .module) -> SdkCoreSource? {
        guard let codeUrl = bundle.url(forResource: fileName, withExtension: fileExtension),
            let infoUrl = bundle.url(forResource: buildInfoName, withExtension: "json"),
            let code = try? String(contentsOf: codeUrl, encoding: .utf8),
            let infoData = try? Data(contentsOf: infoUrl),
            let info = try? JSONDecoder().decode(BuildInfo.self, from: infoData)
        else { return nil }
        return SdkCoreSource(code: code, version: info.version, sha256: info.sha256, kind: .bundled)
    }
}

enum SdkCoreHash {
    /// The lower-case hex SHA-256 of `data`, as the manifest and `mobile-build.json` write it.
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
