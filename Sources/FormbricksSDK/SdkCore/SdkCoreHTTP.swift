import Foundation

/// What an HTTP call SDK Core asked for came back with: a response of any status, or a network error.
enum SdkCoreHTTPOutcome: Equatable {
    case response(status: Int, headers: [String: String], body: String)
    case networkError
}

/// Makes the HTTP calls SDK Core asks for with `http.request`. SDK Core never touches the network itself.
protocol SdkCoreHTTPTransport: AnyObject {
    func perform(_ request: URLRequest, completion: @escaping (SdkCoreHTTPOutcome) -> Void)
}

/// What a GET for the Loader came back with: a response of any status with its raw bytes, or a network
/// error. Raw bytes, because the hash is checked on exactly what the server sent.
enum SdkCoreFetchOutcome: Equatable {
    case response(status: Int, body: Data)
    case networkError
}

/// The Loader's GETs for the manifest and the SDK Core file.
protocol SdkCoreFileFetching: AnyObject {
    func fetch(_ url: URL, timeout: TimeInterval, completion: @escaping (SdkCoreFetchOutcome) -> Void)
}

/// An origin (`scheme://host:port`), compared the way the origin check needs: case-insensitive, with the
/// default port filled in.
struct SdkCoreOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int

    init?(_ url: URL?) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
            let host = url.host?.lowercased(), !host.isEmpty
        else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? (scheme == "https" ? 443 : 80)
    }

    init?(_ string: String) {
        self.init(URL(string: string))
    }
}

/// `URLSession` with an ephemeral configuration, so SDK Core's calls never read or write the app's
/// cookies or URL cache. Redirects to another origin are refused: the origin check would mean nothing
/// if the server could send the request elsewhere.
final class URLSessionSdkCoreTransport: NSObject, SdkCoreHTTPTransport, URLSessionTaskDelegate {
    private var session: URLSession!

    init(configuration: URLSessionConfiguration = .ephemeral) {
        super.init()
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    func perform(_ request: URLRequest, completion: @escaping (SdkCoreHTTPOutcome) -> Void) {
        session.dataTask(with: request) { data, response, error in
            guard error == nil, let response = response as? HTTPURLResponse else {
                completion(.networkError)
                return
            }
            var headers: [String: String] = [:]
            for (name, value) in response.allHeaderFields {
                guard let name = name as? String else { continue }
                headers[name.lowercased()] = value as? String ?? String(describing: value)
            }
            completion(
                .response(
                    status: response.statusCode, headers: headers,
                    body: data.flatMap { String(data: $0, encoding: .utf8) } ?? ""))
        }.resume()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let sameOrigin = SdkCoreOrigin(task.originalRequest?.url) == SdkCoreOrigin(request.url)
        // nil hands SDK Core the redirect response itself instead of following it.
        completionHandler(sameOrigin ? request : nil)
    }
}

/// The same session, so the Loader's GETs get the same rules: no cookies, no URL cache, no redirect to
/// another origin.
extension URLSessionSdkCoreTransport: SdkCoreFileFetching {
    func fetch(_ url: URL, timeout: TimeInterval, completion: @escaping (SdkCoreFetchOutcome) -> Void) {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        session.dataTask(with: request) { data, response, error in
            guard error == nil, let response = response as? HTTPURLResponse else {
                completion(.networkError)
                return
            }
            completion(.response(status: response.statusCode, body: data ?? Data()))
        }.resume()
    }
}

/// Turns SDK Core's `http.request` into a call on the transport and its outcome into `http.response`.
/// Only the app URL's origin is answered; anything else gets `error: "network"` and a warning. Bodies
/// are never logged.
final class SdkCoreHTTPBridge {
    private let transport: SdkCoreHTTPTransport
    private let log: (LogLevel, String) -> Void

    init(transport: SdkCoreHTTPTransport, log: @escaping (LogLevel, String) -> Void) {
        self.transport = transport
        self.log = log
    }

    /// `reply` gets the `http.response` message, from any thread.
    func answer(
        _ message: [String: Any], appOrigin: SdkCoreOrigin?, reply: @escaping ([String: Any]) -> Void
    ) {
        guard let id = message["id"] as? String else { return }
        let url = (message["url"] as? String).flatMap(URL.init(string:))
        guard let url, let origin = SdkCoreOrigin(url), origin == appOrigin else {
            let target = SdkCoreOrigin(url).map { "\($0.scheme)://\($0.host):\($0.port)" } ?? "an invalid URL"
            log(.warning, "Refused a request to \(target): only the app URL's origin is answered")
            reply(["type": "http.response", "id": id, "error": "network"])
            return
        }

        transport.perform(Self.request(url: url, message: message)) { outcome in
            switch outcome {
            case .networkError:
                reply(["type": "http.response", "id": id, "error": "network"])
            case .response(let status, let headers, let body):
                reply(["type": "http.response", "id": id, "status": status, "headers": headers, "body": body])
            }
        }
    }

    private static func request(url: URL, message: [String: Any]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = message["method"] as? String ?? "GET"
        let headers = (message["headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let body = message["body"] as? String {
            request.httpBody = Data(body.utf8)
        }
        // `timeoutMs` is a hint: SDK Core owns the timeout and ignores late answers, so this one only has
        // to be later than SDK Core's.
        if let timeoutMs = message["timeoutMs"] as? Double, timeoutMs > 0 {
            request.timeoutInterval = timeoutMs / 1000 + 5
        }
        return request
    }
}
