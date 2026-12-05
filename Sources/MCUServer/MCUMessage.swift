public import HTTPWire
public import HTTP1Wire

/// A request as an ``MCUServer`` handler sees it. Request bodies are not read.
public struct MCURequest: Sendable, HTTPFieldCollection {
    @usableFromInline let head: HTTP1RequestHead
    @usableFromInline let fields: HTTPFieldIndex
    @usableFromInline let buffer: ByteBuffer

    @inlinable
    init(head: HTTP1RequestHead, fields: HTTPFieldIndex, buffer: ByteBuffer) {
        self.head = head
        self.fields = fields
        self.buffer = buffer
    }

    @inlinable public var method: HTTPMethod { head.method }

    /// Calls `body` with the path as sent: no percent-decoding, without the query.
    @inlinable
    public func withPath<R>(_ body: (Span<UInt8>) -> R) -> R { buffer.withSpan(of: head.path, body) }

    /// Calls `body` with the bytes after `?`, or an empty span.
    @inlinable
    public func withQuery<R>(_ body: (Span<UInt8>) -> R) -> R { buffer.withSpan(of: head.query, body) }

    /// True when the path is exactly `path`.
    @inlinable
    public func isPath(_ path: StaticString) -> Bool { withPath { ASCII.equals($0, path) } }

    @inlinable
    public func withFieldStorage<R, E: Error>(_ body: (HTTPFieldIndex, ByteBuffer) throws(E) -> R) throws(E) -> R {
        try body(fields, buffer)
    }
}

/// A response from an ``MCUServer`` handler.
///
/// The server writes `content-length` and `connection`, and drops a handler's own
/// `content-length` and `transfer-encoding`. `connection: close` ends the connection after the
/// response. There is no `date` field: a device without a clock must not send one
/// (RFC 9110 §6.6.1).
public struct MCUResponse: Sendable {
    public enum Body: Sendable {
        case empty
        /// A string literal, sent from where the linker put it (flash on a device) without
        /// being copied to the heap.
        case literal(StaticString)
        case bytes(ByteBuffer)

        @inlinable
        public var count: Int {
            switch self {
            case .empty: 0
            case .literal(let text): text.utf8CodeUnitCount
            case .bytes(let buffer): buffer.readableBytes
            }
        }
    }

    public var status: HTTPStatus
    public var headers: HTTPFields
    public var body: Body

    @inlinable
    public init(status: HTTPStatus = .ok, headers: HTTPFields = HTTPFields(), body: Body = .empty) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    @inlinable
    public init(status: HTTPStatus = .ok, contentType: StaticString, body: Body) {
        self.init(status: status, body: body)
        headers.append(.contentType, contentType)
    }

    /// A page of HTML in UTF-8.
    @inlinable
    public static func html(_ page: StaticString, status: HTTPStatus = .ok) -> MCUResponse {
        MCUResponse(status: status, contentType: "text/html; charset=utf-8", body: .literal(page))
    }
}
