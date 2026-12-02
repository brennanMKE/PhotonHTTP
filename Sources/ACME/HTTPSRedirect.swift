public import HTTPCore

/// Redirects cleartext requests to HTTPS (#0150): `308 Permanent Redirect` to
/// `https://host[:port]/path?query`.
///
/// - Requests on a TLS or QUIC connection (``ConnectionInfo/isSecure``) pass to `next`, so one
///   chain can serve both listeners; that check is the whole cost on HTTPS.
/// - HTTP-01 challenge paths (``HTTP01ChallengePath``) pass to `next` too: a CA validates over
///   port 80 and does not follow a redirect to a certificate that does not exist yet. Put
///   ``ACMEChallengeMiddleware`` in front of this, or leave the paths to `StaticFiles` for an
///   external client's webroot.
/// - The host is the request's `:authority` (HTTP/2, HTTP/3, absolute-form targets) or else
///   its `Host` field, without its port. A request with no host, a host that is not a name or
///   an IP literal (`user@host`, `a/b`), or a target that is not a path (`*`) gets `400`
///   rather than a redirect to somewhere made up.
/// - The port is omitted when it is 443.
/// - The path and query are copied byte for byte, still percent-encoded.
///
/// It lives in the `ACME` target because it is half of automatic HTTPS, next to the challenge
/// responder whose paths it must skip, and it needs only `HTTPCore`: no feature code goes into
/// `HTTP1` or `HTTPServer` (docs/ROADMAP.md §5.2).
public struct HTTPSRedirect: HTTPMiddleware {
    /// The HTTPS port the redirect names (the `tls.port` of the configuration).
    // No references stored: a middleware is copied into every request's frame, so the
    // pass-through on HTTPS costs no retain.
    public let port: UInt16

    public init(port: UInt16 = 443) {
        self.port = port
    }

    @inlinable
    public func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext,
                                          next: Next) async throws -> HTTPResponse {
        if context.connection.isSecure || HTTP01ChallengePath.contains(request) {
            return try await next.handle(request, context: context)
        }
        return redirect(request)
    }

    /// The `308`, or `400` when the request has no usable host or path.
    @usableFromInline
    func redirect(_ request: HTTPRequest) -> HTTPResponse {
        guard let headers = locationField(for: request) else { return HTTPResponse(status: .badRequest) }
        return HTTPResponse(status: .permanentRedirect, headers: headers)
    }

    /// The `Location` value for `request`, or `nil` when there is no usable host or path.
    public func location(for request: HTTPRequest) -> String? {
        guard let fields = locationField(for: request) else { return nil }
        guard let view = fields.firstValue(for: .location) else { return nil }
        return fields.withFieldStorage { _, arena in view.string(in: arena) }
    }

    /// A field set holding only `Location`. One allocation (the fields' storage).
    func locationField(for request: HTTPRequest) -> HTTPFields? {
        var authority = request.authority
        if authority.isEmpty {
            guard let host = request.headers.firstValue(for: .host) else { return nil }
            authority = host
        }
        guard let hostLength = request.withSpan(of: authority, { Self.hostLength(in: $0) }) else { return nil }
        let host = authority.subview(0..<hostLength)
        let path = request.path
        guard !path.isEmpty, request.withSpan(of: path, { $0[0] }) == UInt8(ascii: "/") else { return nil }
        let query = request.query

        let scheme: StaticString = "https://"
        let portDigits = port == 443 ? 0 : 1 + ASCII.decimalDigitCount(UInt64(port))
        let length = scheme.utf8CodeUnitCount + host.length + portDigits + path.length
            + (query.isEmpty ? 0 : 1 + query.length)
        var location = ByteBuffer(capacity: length)
        location.append(scheme)
        request.withSpan(of: host) { location.append(contentsOf: $0) }
        if portDigits > 0 {
            location.append(UInt8(ascii: ":"))
            location.append(decimal: port)
        }
        request.withSpan(of: path) { location.append(contentsOf: $0) }
        if !query.isEmpty {
            location.append(UInt8(ascii: "?"))
            request.withSpan(of: query) { location.append(contentsOf: $0) }
        }
        var fields = HTTPFields(minimumCapacity: 1, arenaCapacity: location.readableBytes)
        location.withSpan(of: location.readableView) { fields.append(.location, value: $0) }
        return fields
    }

    /// The length of the host in an authority `host[:port]`, or `nil` when the host is empty or
    /// not a registered name, IPv4 address or bracketed IPv6 literal, or the port is not digits.
    static func hostLength(in authority: Span<UInt8>) -> Int? {
        guard !authority.isEmpty else { return nil }
        var end = 0
        if authority[0] == UInt8(ascii: "[") {
            // IP-literal (RFC 3986 §3.2.2): hex digits, `:` and `.`, plus a zone (`%25en0`).
            var i = 1
            while i < authority.count, authority[i] != UInt8(ascii: "]") {
                let byte = authority[i]
                guard ASCII.isHexDigit(byte) || byte == UInt8(ascii: ":") || byte == UInt8(ascii: ".")
                        || byte == UInt8(ascii: "%") || isNameCharacter(byte) else { return nil }
                i += 1
            }
            guard i < authority.count, i > 1 else { return nil }
            end = i + 1
        } else {
            while end < authority.count, authority[end] != UInt8(ascii: ":") {
                guard isNameCharacter(authority[end]) else { return nil }
                end += 1
            }
            guard end > 0 else { return nil }
        }
        if end < authority.count {
            guard authority[end] == UInt8(ascii: ":") else { return nil }
            for i in (end + 1)..<authority.count where !ASCII.isDigit(authority[i]) { return nil }
        }
        return end
    }

    /// Letters, digits, `-`, `.`, `_` and `~`: a DNS name, an IPv4 address or punycode.
    static func isNameCharacter(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."),
             UInt8(ascii: "_"), UInt8(ascii: "~"):
            true
        default:
            false
        }
    }
}
