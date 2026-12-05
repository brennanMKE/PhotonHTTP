public import HTTPWire

/// What the connection decided about persistence, plus the request facts that change how a
/// response is framed. Built by the connection state machine (#0080) for each response.
public struct HTTP1ResponseContext: Sendable, Hashable {
    /// The `Connection` field the serializer writes. The decision belongs to the connection
    /// state machine (#0080); the serializer only renders it.
    public enum Persistence: Sendable, Hashable {
        /// `connection: keep-alive`: the connection stays open for the next request.
        case keepAlive
        /// `connection: close`: the connection closes after this response.
        case close
    }

    /// The method of the request being answered. `HEAD` responses carry no content.
    public var requestMethod: HTTPMethod
    public var persistence: Persistence
    /// The version of the request being answered. HTTP/1.0 has no chunked coding, so a
    /// `.stream` of unknown length is delimited by closing the connection instead.
    public var requestVersion: HTTP1Version

    @inlinable
    public init(requestMethod: HTTPMethod = .get, persistence: Persistence = .keepAlive,
                requestVersion: HTTP1Version = .http1_1) {
        self.requestMethod = requestMethod
        self.persistence = persistence
        self.requestVersion = requestVersion
    }

    /// True when the request was `HEAD`.
    @inlinable
    public var isHead: Bool {
        if case .head = requestMethod { return true }
        return false
    }
}
