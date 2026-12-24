import Auth
public import HTTPCore

/// Someone who signed in. It is kept in a signed cookie, not on the server, so no request waits
/// for state that another connection uses (docs/PRIORITY.md).
///
/// Signing out removes the cookie from the browser. A copy of it stays valid until ``expiresAt``
/// unless the app refuses it (by ``id``, ``identity`` or ``signedInAt``).
public struct Session: Sendable, Hashable {
    /// Random, different for every sign-in.
    public let id: String
    public let identity: Identity
    /// Seconds since 1970.
    public let signedInAt: Int64
    public let expiresAt: Int64

    init(id: String = Session.randomID(), identity: Identity, signedInAt: Int64, expiresAt: Int64) {
        self.id = id
        self.identity = identity
        self.signedInAt = signedInAt
        self.expiresAt = expiresAt
    }

    /// 128 random bits from the system's generator, base64url.
    static func randomID() -> String {
        var generator = SystemRandomNumberGenerator()
        return Base64.encode((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) }, alphabet: .url, padded: false)
    }

    // MARK: Cookie

    static let cookieName = "__Host-photon-session"

    /// The `Set-Cookie` value, or `nil` when the identity is too long for a cookie.
    func cookie(_ name: String = cookieName, keys: CookieKeys) -> String? {
        SignedValue.seal([id, identity.issuer, identity.subject, String(signedInAt), String(expiresAt)], for: .session, keys: keys)
            .map { HostCookie.set(name, $0, maxAge: max(0, expiresAt - signedInAt)) }
    }

    /// The session in a request's cookies, if this server made it and it has not expired.
    init?(headers: HTTPFieldsView, cookie name: String = cookieName, keys: CookieKeys, now: Int64) {
        guard let value = HostCookie.value(name, in: headers),
              let fields = SignedValue.open(value, count: 5, for: .session, keys: keys),
              let signedInAt = Int64(fields[3]), let expiresAt = Int64(fields[4]), now < expiresAt else { return nil }
        self.init(id: fields[0], identity: Identity(issuer: fields[1], subject: fields[2]), signedInAt: signedInAt, expiresAt: expiresAt)
    }
}

/// The context key of ``Session``.
public enum SessionKey: RequestContextKey {
    public static var defaultValue: Session? { nil }
}

extension RequestContext {
    /// Who is signed in, set by the sign-in middleware for the handlers after it.
    public var session: Session? { self[SessionKey.self] }
}
