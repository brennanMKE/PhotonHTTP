public import HTTPCore
import Synchronization

/// The HTTP-01 resource path (RFC 8555 §8.3), matched on the request's bytes.
///
/// `/.well-known/acme-challenge` and everything under `/.well-known/acme-challenge/` belong to
/// the challenge responder; any other path does not. The check is one length comparison and,
/// for paths that long, a byte comparison that usually stops at the second byte: no
/// allocation, no `String`.
public enum HTTP01ChallengePath {
    /// `/.well-known/acme-challenge`, without the trailing slash.
    public static let directory: StaticString = "/.well-known/acme-challenge"

    /// The offset of the token in `path` when `path` is the challenge directory or under it,
    /// else `nil`. The token is `path[offset...]`; it is empty for the directory itself.
    @inlinable
    public static func tokenOffset(in path: Span<UInt8>) -> Int? {
        let length = directory.utf8CodeUnitCount
        guard path.count >= length, path[1] == UInt8(ascii: "."),
              ASCII.equals(path.extracting(0..<length), directory) else { return nil }
        if path.count == length { return length }
        guard path[length] == UInt8(ascii: "/") else { return nil }
        return length + 1
    }

    /// The token offset in `request`'s path (see ``tokenOffset(in:)-(Span<UInt8>)``), or `nil`.
    /// Shorter paths, nearly every request, are rejected on the length alone, before the
    /// bytes are touched.
    @inlinable @inline(__always)
    public static func tokenOffset(in request: HTTPRequest) -> Int? {
        guard request.path.length >= directory.utf8CodeUnitCount else { return nil }
        return request.withSpan(of: request.path) { tokenOffset(in: $0) }
    }

    /// True when `request`'s path is the challenge directory or under it.
    @inlinable @inline(__always)
    public static func contains(_ request: HTTPRequest) -> Bool {
        tokenOffset(in: request) != nil
    }

    /// True for a non-empty token of base64url characters (RFC 8555 §8.3: `[A-Za-z0-9_-]+`).
    @inlinable
    public static func isValidToken(_ token: Span<UInt8>) -> Bool {
        guard !token.isEmpty else { return false }
        for i in token.indices {
            switch token[i] {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                continue
            default:
                return false
            }
        }
        return true
    }
}

/// The pending HTTP-01 challenges: a `Mutex`-guarded map from token to key authorization
/// (#0150). It is the ``ACMEChallengeResponder`` that ``ACMEClient`` presents challenges to,
/// and what ``ACMEChallengeMiddleware`` serves from; share one store between them.
///
/// ```swift
/// let challenges = HTTP01ChallengeStore()
/// let handler = MiddlewareBuilder.build {
///     ACMEChallengeMiddleware(store: challenges)   // before VirtualHosts, StaticFiles, Auth, Proxy
///     HTTPSRedirect(port: 443)
///     sites
/// }
/// _ = try await client.issue(names: ["example.com"], certificateKey: key, responder: challenges)
/// ```
///
/// Tokens are not tied to a host: the CA fetches the token from whichever name it validates,
/// and the token is unguessable, so every virtual host answers every pending token.
public final class HTTP01ChallengeStore: ACMEChallengeResponder {
    struct Entry {
        var token: [UInt8]
        var body: ByteBuffer
    }

    // Pending challenges are few (one per name of an order), so a list scanned without
    // allocating beats a dictionary that would need an owned key per lookup.
    let entries = Mutex<[Entry]>([])
    /// `Content-Type: text/plain`, for every challenge response.
    let headers: HTTPFields
    let notFound = HTTPResponse(status: .notFound)

    public init() {
        var headers = HTTPFields()
        headers.append(.contentType, "text/plain")
        self.headers = headers
    }

    public var challengeType: ACMEChallengeType { .http01 }

    /// Serves `keyAuthorization` at `/.well-known/acme-challenge/<token>` from now on,
    /// replacing an earlier value for the same token. Throws ``ACMEError/challengeResponder(_:)``
    /// for a token that is not base64url (RFC 8555 §8.3), which no path could carry intact.
    public func present(token: String, keyAuthorization: String) async throws {
        try add(token: token, keyAuthorization: keyAuthorization)
    }

    /// Stops serving `token`. Unknown tokens are ignored.
    public func cleanUp(token: String) async {
        remove(token: token)
    }

    /// The synchronous form of ``present(token:keyAuthorization:)``.
    public func add(token: String, keyAuthorization: String) throws {
        let bytes = Array(token.utf8)
        let valid = bytes.withUnsafeBufferPointer { HTTP01ChallengePath.isValidToken($0.span) }
        guard valid else { throw ACMEError.challengeResponder("HTTP-01 token is not base64url: \(token)") }
        let entry = Entry(token: bytes, body: ByteBuffer(bytes: keyAuthorization.utf8))
        entries.withLock { entries in
            if let index = entries.firstIndex(where: { $0.token == bytes }) {
                entries[index] = entry
            } else {
                entries.append(entry)
            }
        }
    }

    /// The synchronous form of ``cleanUp(token:)``.
    public func remove(token: String) {
        let bytes = Array(token.utf8)
        entries.withLock { $0.removeAll { $0.token == bytes } }
    }

    /// The tokens being served.
    public var tokens: [String] {
        entries.withLock { $0.map { String(decoding: $0.token, as: UTF8.self) } }
    }

    /// The key authorization served for `token`, or `nil`.
    public func keyAuthorization(for token: String) -> String? {
        let bytes = Array(token.utf8)
        return entries.withLock { entries in
            entries.first { $0.token == bytes }.map { String(decoding: $0.body.readableBytesArray, as: UTF8.self) }
        }
    }

    /// The body for `token`, or `nil`. Retains the stored buffer; does not allocate.
    func body(for token: Span<UInt8>) -> ByteBuffer? {
        entries.withLock { entries in
            for entry in entries where entry.token.count == token.count {
                let same = entry.token.withUnsafeBufferPointer { stored in
                    for i in 0..<stored.count where stored[i] != token[i] { return false }
                    return true
                }
                if same { return entry.body }
            }
            return nil
        }
    }
}

extension ByteBuffer {
    fileprivate var readableBytesArray: [UInt8] {
        withSpan(of: readableView) { span in
            var bytes: [UInt8] = []
            bytes.reserveCapacity(span.count)
            for i in span.indices { bytes.append(span[i]) }
            return bytes
        }
    }
}

/// Answers HTTP-01 challenges (RFC 8555 §8.3) from an ``HTTP01ChallengeStore`` (#0150).
///
/// - `GET` or `HEAD /.well-known/acme-challenge/<token>` for a pending token: `200` with the key
///   authorization as the body, exactly, `Content-Type: text/plain`.
/// - Anything else under `/.well-known/acme-challenge` (an unknown token, the directory, a
///   nested path, another method): `404`. Nothing there reaches the rest of the chain, so no
///   file, directory listing, proxy or login can answer it.
/// - Every other path goes to `next`, after a byte comparison of the path that allocates
///   nothing (`sws-bench h1conn`, row `acme-challenge`).
///
/// Register it before `VirtualHosts`, `StaticFiles`, `Auth` and `Proxy`, so none of them can
/// block or rewrite a challenge, and before ``HTTPSRedirect``. It is also the store's
/// ``ACMEChallengeResponder``, so it can be handed to ``ACMEClient/issue(names:certificateKey:responder:profile:)``
/// directly.
public struct ACMEChallengeMiddleware: HTTPMiddleware, ACMEChallengeResponder {
    /// The tokens this middleware serves.
    // The only stored property: a middleware is copied into every request's frame, and each
    // reference it holds is a retain and release per request (sws-bench h1conn showed 15 ns
    // when the prebuilt responses lived here). They live in the store instead.
    public let store: HTTP01ChallengeStore

    public init(store: HTTP01ChallengeStore = HTTP01ChallengeStore()) {
        self.store = store
    }

    @inlinable
    public func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext,
                                          next: Next) async throws -> HTTPResponse {
        guard let offset = HTTP01ChallengePath.tokenOffset(in: request) else {
            return try await next.handle(request, context: context)
        }
        return respond(request, tokenOffset: offset)
    }

    /// The answer for a request under the challenge directory.
    @usableFromInline
    func respond(_ request: HTTPRequest, tokenOffset: Int) -> HTTPResponse {
        let store = store
        guard request.method == .get || request.method == .head else { return store.notFound }
        let token = request.path.subview(tokenOffset..<request.path.length)
        let body: ByteBuffer? = request.withSpan(of: token) { span in
            HTTP01ChallengePath.isValidToken(span) ? store.body(for: span) : nil
        }
        guard let body else { return store.notFound }
        return HTTPResponse(status: .ok, headers: store.headers, body: .bytes(body))
    }

    // MARK: ACMEChallengeResponder

    public var challengeType: ACMEChallengeType { .http01 }

    public func present(token: String, keyAuthorization: String) async throws {
        try await store.present(token: token, keyAuthorization: keyAuthorization)
    }

    public func cleanUp(token: String) async {
        await store.cleanUp(token: token)
    }
}
