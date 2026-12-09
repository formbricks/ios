import Foundation

/// One SDK Core copy the manifest names. `url` is relative to the manifest (`mobile-<sha12>.umd.cjs`).
struct SdkCoreManifestCopy: Decodable, Equatable {
    let protocolVersion: Int
    let version: String
    let sha256: String
    let url: String

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case version
        case sha256
        case url
    }
}

/// `/js/sdk/mobile.json`: the SDK Core copies the server offers, newest per protocol (spec section 5).
/// A server from before 6.3 answers 404.
struct SdkCoreManifest: Decodable, Equatable {
    let copies: [SdkCoreManifestCopy]

    /// `<appUrl>/js/sdk/mobile.json`. A path in the app URL (a server under `BASE_PATH`) is kept.
    static func url(appUrl: String) -> URL? {
        URL(string: SdkCoreAppUrl.normalized(appUrl) + "/js/sdk/mobile.json")  // NOSONAR: fixed by the server
    }

    func copy(forProtocol protocolVersion: Int) -> SdkCoreManifestCopy? {
        copies.first { $0.protocolVersion == protocolVersion }
    }

    /// The copy's file: its `url` resolved against the manifest's own URL. Nil unless it is on the app
    /// URL's origin, so a manifest can never send the Loader to another server.
    static func fileURL(of copy: SdkCoreManifestCopy, manifestURL: URL, appOrigin: SdkCoreOrigin) -> URL? {
        guard let resolved = URL(string: copy.url, relativeTo: manifestURL)?.absoluteURL,
            SdkCoreOrigin(resolved) == appOrigin
        else { return nil }
        return resolved
    }
}

enum SdkCoreAppUrl {
    /// The app URL without trailing slashes, so `https://x.test` and `https://x.test/` share one stored copy.
    static func normalized(_ appUrl: String) -> String {
        var url = appUrl
        while url.hasSuffix("/") { url.removeLast() }
        return url
    }
}
