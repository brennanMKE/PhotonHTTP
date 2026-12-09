public import HTTPCore
public import NetworkTransport

/// Where an ``HTTPClient`` connects (#0179).
public enum HTTPClientEndpoint: Sendable, Hashable, CustomStringConvertible {
    /// Cleartext TCP. `host` is a numeric address or `localhost`; on Apple platforms any
    /// name (resolved by Network.framework).
    case tcp(host: String, port: UInt16)
    #if canImport(Network)
    /// TLS over TCP (Network.framework): server pinning, SNI, ALPN and a client identity for
    /// mutual TLS come from `configuration`. Apple platforms only.
    case tls(host: String, port: UInt16, configuration: TLSClientConfiguration)
    #endif
    /// A Unix-domain stream socket. The connection's `info.peerCredentials` are the server
    /// process's.
    case unix(path: String)

    /// The `Host` field sent when a request has none: `host[:port]` for TCP and TLS,
    /// `localhost` for a Unix socket.
    public var defaultAuthority: String {
        switch self {
        case .tcp(let host, let port):
            return Self.authority(host: host, port: port, defaultPort: 80)
        #if canImport(Network)
        case .tls(let host, let port, let configuration):
            return Self.authority(host: configuration.serverName ?? host, port: port, defaultPort: 443)
        #endif
        case .unix:
            return "localhost"
        }
    }

    static func authority(host: String, port: UInt16, defaultPort: UInt16) -> String {
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return port == defaultPort ? bracketed : "\(bracketed):\(port)"
    }

    public var description: String {
        switch self {
        case .tcp(let host, let port): "http://\(Self.authority(host: host, port: port, defaultPort: 80))"
        #if canImport(Network)
        case .tls(let host, let port, _): "https://\(Self.authority(host: host, port: port, defaultPort: 443))"
        #endif
        case .unix(let path): "unix:\(path)"
        }
    }
}

/// Limits and timeouts of an ``HTTPClient`` or ``HTTPClientConnection``. `nil` disables a
/// timeout.
public struct HTTPClientConfiguration: Sendable, Hashable {
    /// Establishing the connection (and the TLS handshake).
    public var connectTimeout: Duration?
    /// From starting to send a request until the response head has arrived.
    public var responseTimeout: Duration?
    /// Longest wait for each read of the response body.
    public var readTimeout: Duration?
    /// Largest response head, in bytes.
    public var maxResponseHeadSize: Int
    /// Most response header fields.
    public var maxResponseHeaderFields: Int
    /// Largest body ``HTTPClient/send(_:)`` collects; a longer one throws
    /// ``HTTPClientError/responseTooLarge``. Streaming has no limit.
    public var maxResponseBodySize: Int
    /// Idle keep-alive connections an ``HTTPClient`` keeps for reuse.
    public var maxIdleConnections: Int

    public init(
        connectTimeout: Duration? = .seconds(10),
        responseTimeout: Duration? = .seconds(60),
        readTimeout: Duration? = .seconds(60),
        maxResponseHeadSize: Int = 64 * 1024,
        maxResponseHeaderFields: Int = 128,
        maxResponseBodySize: Int = 16 * 1024 * 1024,
        maxIdleConnections: Int = 4
    ) {
        precondition(maxResponseHeadSize > 0 && maxResponseHeaderFields > 0 && maxResponseBodySize >= 0
                     && maxIdleConnections >= 0)
        self.connectTimeout = connectTimeout
        self.responseTimeout = responseTimeout
        self.readTimeout = readTimeout
        self.maxResponseHeadSize = maxResponseHeadSize
        self.maxResponseHeaderFields = maxResponseHeaderFields
        self.maxResponseBodySize = maxResponseBodySize
        self.maxIdleConnections = maxIdleConnections
    }
}

/// An HTTP/1.1 request to send.
///
/// The client writes `Host` (``HTTPClientEndpoint/defaultAuthority`` unless `headers` has one)
/// and the body framing (`Content-Length` or chunked); `Content-Length` and
/// `Transfer-Encoding` in `headers` are ignored. `Connection: close` in `headers` closes the
/// connection after the response.
public struct HTTPClientRequest: Sendable {
    /// A request body.
    public enum Body: Sendable {
        /// No body.
        case empty
        /// Bytes in memory, sent with `Content-Length`.
        case bytes(ByteBuffer)
        /// Bytes produced by `writer`: with `Content-Length: length` when the length is known
        /// (the writer must write exactly that many bytes), chunked otherwise.
        case stream(length: Int?, writer: @Sendable (any HTTPBodyWriter) async throws -> Void)
    }

    public var method: HTTPMethod
    /// The request target in origin form: the path and optional query (`/a/b?c=d`).
    public var path: String
    public var headers: HTTPFields
    public var body: Body

    public init(method: HTTPMethod = .get, path: String = "/", headers: HTTPFields = HTTPFields(), body: Body = .empty) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

/// A response with its whole body.
public struct HTTPClientResponse: Sendable {
    public var status: HTTPStatus
    public var headers: HTTPFields
    public var body: ByteBuffer

    public init(status: HTTPStatus, headers: HTTPFields, body: ByteBuffer = ByteBuffer()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Errors thrown by ``HTTPClient`` and ``HTTPClientConnection``. Transport failures
/// (refused, reset) are thrown as `TransportError`.
public enum HTTPClientError: Error, Sendable, Hashable {
    /// The connection was not established within ``HTTPClientConfiguration/connectTimeout``.
    case connectTimeout
    /// The response head did not arrive within ``HTTPClientConfiguration/responseTimeout``.
    case responseTimeout
    /// A body read waited longer than ``HTTPClientConfiguration/readTimeout``.
    case readTimeout
    /// The response is not valid HTTP/1.1.
    case malformedResponse(String)
    /// The server closed the connection before the response was complete.
    case closedEarly
    /// The body is longer than ``HTTPClientConfiguration/maxResponseBodySize``.
    case responseTooLarge
    /// A streamed request body wrote more or fewer bytes than its declared length.
    case requestBodyLengthMismatch
    /// The connection is closed, upgraded, or no longer reusable after a failed or
    /// unfinished exchange.
    case connectionNotReusable
    /// Another request is in progress on this connection.
    case connectionBusy
    /// The endpoint cannot be reached on this platform (a host name to resolve on Linux).
    case unsupportedEndpoint(String)
    /// An upgrade request was answered with `status` instead of `101 Switching Protocols`.
    case upgradeRefused(status: HTTPStatus)
}
