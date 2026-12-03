public import Foundation
#if canImport(FoundationNetworking)
public import FoundationNetworking
#endif

/// One HTTP request of the ACME client.
public struct ACMEHTTPRequest: Sendable, Hashable {
    public enum Method: String, Sendable, Hashable {
        case get = "GET", head = "HEAD", post = "POST"
    }

    public var method: Method
    public var url: String
    /// Header names as sent; the client sets `User-Agent`, `Content-Type` (POST) and `Accept`.
    public var headers: [String: String]
    public var body: [UInt8]

    public init(method: Method, url: String, headers: [String: String] = [:], body: [UInt8] = []) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

/// One HTTP response. Header names are lowercased.
public struct ACMEHTTPResponse: Sendable, Hashable {
    public var status: Int
    public var headers: [String: String]
    public var body: [UInt8]
    /// When the response arrived, for `Retry-After` HTTP-dates.
    public var receivedAt: Date

    public init(status: Int, headers: [String: String] = [:], body: [UInt8] = [], receivedAt: Date = Date()) {
        self.status = status
        self.headers = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, last in last })
        self.body = body
        self.receivedAt = receivedAt
    }

    /// The header value for a lowercase `name`.
    public subscript(header name: String) -> String? { headers[name] }

    public var retryAfter: Duration? { headers["retry-after"].flatMap { RetryAfter.parse($0, now: receivedAt) } }
}

/// The HTTP layer under ``ACMEClient``: tests inject an in-memory fake, production uses
/// ``URLSessionACMETransport``.
public protocol ACMETransport: Sendable {
    func send(_ request: ACMEHTTPRequest) async throws -> ACMEHTTPResponse
}

/// ``ACMETransport`` over `URLSession` with ``AnchoredTrustDelegate``: an ephemeral session
/// (no cookies, cache or credential storage) that trusts `anchors` only, in process, or the
/// system roots when `anchors` is empty (Let's Encrypt). Never touches the keychain. On Linux,
/// requests with anchors go over OpenSSL instead (``OpenSSLAnchoredACMETransport``, #0165).
public final class URLSessionACMETransport: ACMETransport {
    let session: URLSession
    let timeout: TimeInterval
    /// Anchors were given on a platform without Security.framework trust evaluation.
    let unsupportedAnchors: Bool
    #if canImport(COpenSSL) && !canImport(Security)
    /// Linux with anchors: OpenSSL checks the server against them (#0165).
    let anchored: OpenSSLAnchoredACMETransport?
    #endif

    /// - Parameters:
    ///   - anchors: DER roots to trust instead of the system's (Pebble's CA in tests).
    ///   - timeout: per-request timeout.
    public init(anchors: [[UInt8]] = [], timeout: Duration = .seconds(30)) {
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        self.timeout = seconds
        #if canImport(Security)
        let configuration = AnchoredTrustDelegate.ephemeralConfiguration()
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds * 2
        unsupportedAnchors = false
        session = URLSession(configuration: configuration, delegate: AnchoredTrustDelegate(anchors: anchors), delegateQueue: nil)
        #else
        // FoundationNetworking (libcurl) never asks the delegate about server trust, so
        // in-process anchors cannot be honoured there. With OpenSSL (Linux, #0165) requests to
        // a CA with anchors go over ``OpenSSLAnchoredACMETransport`` instead; without it they
        // fail closed rather than trust the system roots for a private CA (#0164).
        #if canImport(COpenSSL)
        anchored = anchors.isEmpty ? nil : OpenSSLAnchoredACMETransport(anchors: anchors, timeout: timeout)
        #endif
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds * 2
        #if canImport(COpenSSL)
        unsupportedAnchors = false
        #else
        unsupportedAnchors = !anchors.isEmpty
        #endif
        session = URLSession(configuration: configuration)
        #endif
    }

    deinit {
        // URLSession retains its delegate until invalidated.
        session.invalidateAndCancel()
    }

    public func send(_ request: ACMEHTTPRequest) async throws -> ACMEHTTPResponse {
        #if canImport(COpenSSL) && !canImport(Security)
        if let anchored { return try await anchored.send(request) }
        #endif
        guard !unsupportedAnchors else {
            throw ACMEError.transport("custom trust anchors are not supported by this platform's URLSession")
        }
        guard let url = URL(string: request.url), url.scheme == "https" || url.scheme == "http" else {
            throw ACMEError.transport("bad URL \(request.url)")
        }
        var urlRequest = URLRequest(url: url, timeoutInterval: timeout)
        urlRequest.httpMethod = request.method.rawValue
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if request.method == .post { urlRequest.httpBody = Data(request.body) }
        let (data, response) = try await session.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw ACMEError.transport("not an HTTP response") }
        var headers: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        return ACMEHTTPResponse(status: http.statusCode, headers: headers, body: [UInt8](data))
    }
}

/// Provisions and removes challenge responses (RFC 8555 §8). HTTP-01 (#0150) serves
/// `keyAuthorization` at `/.well-known/acme-challenge/<token>`; DNS-01 would publish a TXT
/// record and overrides ``present(_:)`` / ``cleanUp(_:)``, which carry the identifier.
public protocol ACMEChallengeResponder: Sendable {
    /// The challenge type this responder answers (`http-01`, `dns-01`, …).
    var challengeType: ACMEChallengeType { get }

    /// Makes `keyAuthorization` available for `token`. Return only once the CA can see it.
    func present(token: String, keyAuthorization: String) async throws

    /// Removes what ``present(token:keyAuthorization:)`` added. Called on success and failure.
    func cleanUp(token: String) async

    /// The full challenge; the default forwards to ``present(token:keyAuthorization:)``.
    func present(_ challenge: ACMEPendingChallenge) async throws

    /// The full challenge; the default forwards to ``cleanUp(token:)``.
    func cleanUp(_ challenge: ACMEPendingChallenge) async
}

extension ACMEChallengeResponder {
    public func present(_ challenge: ACMEPendingChallenge) async throws {
        try await present(token: challenge.token, keyAuthorization: challenge.keyAuthorization)
    }

    public func cleanUp(_ challenge: ACMEPendingChallenge) async {
        await cleanUp(token: challenge.token)
    }
}
