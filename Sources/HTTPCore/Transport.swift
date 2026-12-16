/// The I/O boundary every protocol runs over (docs/ROADMAP.md §5.2).
///
/// Protocol code never touches sockets: HTTP/1.1, HTTP/2 and WebSockets run over a
/// ``ByteStreamTransport``; HTTP/3 runs over a ``MultiplexedTransport`` whose streams are
/// themselves byte streams. `NetworkTransport` adapts `NWConnection`; `HTTPTestSupport` provides
/// in-memory implementations so protocol logic is tested without sockets.

/// A bidirectional, demand-driven byte stream (a TCP or TLS connection, a QUIC stream, or an
/// in-memory pipe).
///
/// ## Demand
///
/// Bytes are read only when asked for: ``receive(into:maxLength:)`` performs the read, so a
/// connection that stops calling it applies backpressure to the peer. At most **one** receive
/// may be outstanding at a time; a second concurrent call is a programming error that
/// implementations report with ``TransportError/receiveAlreadyPending``. Callers also issue at
/// most one ``send(_:endOfStream:)`` at a time, so bytes are never interleaved.
///
/// ## Backpressure
///
/// ``send(_:endOfStream:)`` returns once the transport has *accepted* the bytes (copied them into
/// a bounded buffer or handed them to the kernel). It suspends while that buffer is full, so a
/// slow reader slows the writer instead of growing memory.
///
/// ## Cancellation
///
/// Cancelling the task that is suspended in `receive` or `send` makes the call throw
/// `CancellationError` promptly and leaves no continuation behind. A cancelled `send` may have
/// delivered a prefix of its bytes (as with a real socket); the stream is then in an undefined
/// position and should be closed.
///
/// ## Errors
///
/// Transport failures are thrown as ``TransportError``. Cancellation is `CancellationError`.
public protocol ByteStreamTransport: Sendable {
    /// Appends up to `maxLength` (> 0) bytes to `buffer`, suspending until at least one byte is
    /// available, and returns how many were appended.
    ///
    /// Returns `0` at end of stream: the peer finished sending (half-close or graceful close).
    /// End of stream is sticky; every later call also returns `0`.
    func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int

    /// Sends the readable bytes of `bytes`, then, if `endOfStream` is true, shuts down the
    /// sending direction (half-close: receiving continues to work).
    ///
    /// Returns once the transport has accepted the bytes. After `endOfStream` or ``close(_:)``,
    /// further sends throw ``TransportError/outputShutdown`` or ``TransportError/closed``.
    func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws

    /// Sends the bytes of a file region without loading the whole file.
    ///
    /// The default implementation (``ByteStreamTransport/sendFileByReading(_:chunkSize:)``) is a
    /// bounded `pread` loop over one reusable buffer. Adapters may override it with something
    /// cheaper (for example `sendfile`).
    func sendFile(_ region: FileRegion) async throws

    /// Closes both directions. Idempotent. A graceful reason flushes accepted bytes before the
    /// peer sees end of stream; ``CloseReason/abort`` discards them and resets the connection.
    /// A receive or send in progress on another task fails with ``TransportError/closed``.
    func close(_ reason: CloseReason) async

    /// Addresses and security properties of the connection. Constant for its lifetime.
    var info: ConnectionInfo { get }

    /// The executor the task serving this connection should prefer, or `nil` for the global
    /// executor (the default). The server starts each connection's task with this preference,
    /// so a transport whose I/O thread can run that task (the BSD transport's epoll loop on
    /// Linux, #0173) keeps every request of the connection on one thread.
    var preferredTaskExecutor: (any TaskExecutor)? { get }
}

extension ByteStreamTransport {
    public var preferredTaskExecutor: (any TaskExecutor)? { nil }
}

/// A multiplexed connection (QUIC) carrying many independent byte streams
/// (docs/ROADMAP.md §5.2). Implementations: `NWConnectionGroup` in #0098, in-memory in #0099.
public protocol MultiplexedTransport: Sendable {
    /// One stream of the connection.
    associatedtype Stream: ByteStreamTransport & StreamIdentified
    /// Streams opened by the peer, in the order they arrive. Iteration ends when the connection
    /// closes; it throws if the connection fails.
    associatedtype Inbound: AsyncSequence<Stream, any Error>

    /// Streams opened by the peer (bidirectional request streams and unidirectional streams).
    var inboundStreams: Inbound { get }

    /// Opens a locally initiated unidirectional stream (HTTP/3 control and QPACK streams).
    func openUnidirectionalStream() async throws -> Stream

    /// Closes the whole connection with an application error code (for HTTP/3, an
    /// `H3_*` code; `H3_NO_ERROR` is `0x100`).
    func close(applicationError: UInt64) async

    /// The executor the connection's task tree should prefer, or `nil` for the global executor
    /// (the default). The server starts each connection's task with this preference, so a
    /// transport whose I/O thread can run the connection's tasks (the ngtcp2 QUIC engine on
    /// Linux, #0191) serves every stream of the connection on that one thread.
    var preferredTaskExecutor: (any TaskExecutor)? { get }
}

extension MultiplexedTransport {
    public var preferredTaskExecutor: (any TaskExecutor)? { nil }
}

/// A stream that can be abandoned with an application error code: QUIC RESET_STREAM and
/// STOP_SENDING (RFC 9000 §3.5). HTTP/3 uses it for stream errors such as `H3_MESSAGE_ERROR`
/// and to ignore unknown unidirectional streams (RFC 9114 §6.2, §8).
///
/// Conformers: `QUICStreamTransport` (NetworkTransport) and `InMemoryMultiplexedTransport.Stream`
/// (HTTPTestSupport). Network.framework has no call that sends only STOP_SENDING, so there
/// ``stopSending(applicationError:)`` abandons both directions of the local end; callers must
/// not rely on the receive side surviving it.
public protocol ResettableStream: Sendable {
    /// Abandons the sending direction with RESET_STREAM(`applicationError`). Unsent bytes are
    /// discarded. Idempotent: the first code wins.
    func reset(applicationError: UInt64) async

    /// Asks the peer to stop sending with STOP_SENDING(`applicationError`).
    func stopSending(applicationError: UInt64) async
}

/// A stream that reports the peer abandoning it (RESET_STREAM or STOP_SENDING) even while no
/// receive or send is in progress, for example while an HTTP/3 handler is still computing its
/// response after the request body ended (#0104). Without it, a peer abort is only noticed by
/// the next receive or send.
///
/// Conformers: `QUICStreamTransport` (NetworkTransport, where the abort arrives as the stream
/// failing) and `InMemoryMultiplexedTransport.Stream` (HTTPTestSupport).
public protocol PeerAbortObserving: Sendable {
    /// Returns once the peer reset the stream or sent STOP_SENDING, or the stream or its
    /// connection failed. Returns early, without either, when the calling task is cancelled
    /// (check `Task.isCancelled` afterwards).
    func waitForPeerAbort() async
}

/// A ``PeerAbortObserving`` stream that can also report the abort through a callback, so a
/// protocol can react to it without a task parked in ``PeerAbortObserving/waitForPeerAbort()``
/// for every stream (#0215: HTTP/3 cancels the handler's task from the callback).
public protocol PeerAbortNotifying: PeerAbortObserving {
    /// Stores `handler`, called at most once, on any thread, when the peer resets the stream or
    /// sends STOP_SENDING, or the stream or its connection fails. Returns false (and stores
    /// nothing) if that already happened. One handler at a time; a later call replaces it.
    func setPeerAbortHandler(_ handler: @escaping @Sendable () -> Void) -> Bool

    /// Removes the handler. Returns true if it was called. Once this returns, the handler is
    /// not running and never runs.
    func clearPeerAbortHandler() -> Bool

    /// True when the peer reset the stream or sent STOP_SENDING; false when nothing was
    /// aborted or only the stream or its connection failed (#0224). HTTP/3 then knows whether
    /// a handler cancelled by its abort handler was abandoned by the peer or by the connection.
    var isAbortedByPeer: Bool { get }
}

/// A stream that can tell, without waiting, that every byte the peer will send has arrived
/// and been read: the peer ended its side and nothing is left to receive (#0215). HTTP/3 then
/// skips the body reader task for a request without a body.
public protocol InputCompletionReporting: Sendable {
    /// True once the peer's FIN arrived and every received byte was taken by `receive`.
    var isInputFullyConsumed: Bool { get }
}

/// A multiplexed connection whose stream credit (QUIC MAX_STREAMS, RFC 9000 §4.6) the
/// protocol can raise, so that the number of streams the peer can have open at once follows
/// the protocol's own concurrency limit. HTTP/3 grants one more request stream each time a
/// request finishes (#0102).
///
/// Conformers: `QUICConnection` (NetworkTransport) and `InMemoryMultiplexedTransport`
/// (HTTPTestSupport).
public protocol StreamCreditGranting: Sendable {
    /// Raises the *cumulative* number of bidirectional and unidirectional streams the peer may
    /// open (`nil` leaves a direction unchanged). Limits only grow; a smaller value is ignored.
    func raiseMaxStreams(bidirectional: UInt64?, unidirectional: UInt64?)
}

/// A stream with a transport-level identifier, such as a QUIC stream ID (RFC 9000 §2.1).
public protocol StreamIdentified {
    /// The stream's identifier. For QUIC, bit 0 is the initiator (0 = client) and bit 1 the
    /// directionality (0 = bidirectional).
    var streamID: UInt64 { get }
}

extension StreamIdentified {
    /// True when the stream ID marks a unidirectional QUIC stream (RFC 9000 §2.1).
    public var isUnidirectional: Bool { streamID & 0x2 != 0 }

    /// True when the stream ID marks a client-initiated QUIC stream (RFC 9000 §2.1).
    public var isClientInitiated: Bool { streamID & 0x1 == 0 }
}

/// Why a transport is being closed. Adapters use it to choose between a graceful close and a
/// reset, and observability records it.
public enum CloseReason: Sendable, Hashable {
    /// The conversation finished (for example `Connection: close`, or the peer's end of stream).
    case normal
    /// The connection was idle or a read/write deadline passed.
    case timeout
    /// The peer violated the protocol.
    case protocolError
    /// The server is draining or stopping.
    case shutdown
    /// Discard unsent bytes and reset the connection (TCP RST, QUIC stream reset).
    case abort

    /// True when accepted but undelivered bytes are discarded instead of flushed.
    public var isAbortive: Bool { self == .abort }
}

/// A host and port, or a Unix-domain socket path, rendered once per connection (not on the
/// request path).
public struct TransportAddress: Sendable, Hashable, CustomStringConvertible {
    /// A numeric IP address (`127.0.0.1`, `::1`) or, for test transports, any name. Empty for
    /// a Unix-domain socket address.
    public var host: String
    /// The port; 0 for a Unix-domain socket address.
    public var port: UInt16
    /// The socket's path when this is a Unix-domain socket address (#0178), else `nil`.
    public var unixPath: String?

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
        self.unixPath = nil
    }

    /// The address of a Unix-domain socket at `path` (#0178): ``host`` is empty and ``port``
    /// is 0.
    public init(unixPath path: String) {
        self.host = ""
        self.port = 0
        self.unixPath = path
    }

    /// `host:port`, with IPv6 hosts bracketed (`[::1]:8080`), or `unix:<path>`.
    public var description: String {
        if let unixPath { return "unix:\(unixPath)" }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

/// The credentials of the process on the other end of a Unix-domain socket (#0178), recorded
/// by the kernel when the connection was made: `getpeereid` and `LOCAL_PEERPID` on macOS,
/// `SO_PEERCRED` on Linux. The peer cannot forge them, so a handler can authorize a local
/// client by its user ID.
public struct PeerCredentials: Sendable, Hashable {
    /// The peer's effective user ID.
    public var uid: UInt32
    /// The peer's effective group ID.
    public var gid: UInt32
    /// The peer's process ID, when the platform reports it. Informational: a PID can be
    /// reused once its process exits.
    public var pid: Int32?

    public init(uid: UInt32, gid: UInt32, pid: Int32? = nil) {
        self.uid = uid
        self.gid = gid
        self.pid = pid
    }
}

/// Addresses and security properties of a connection (docs/ROADMAP.md §5.2).
public struct ConnectionInfo: Sendable, Hashable {
    public var localAddress: TransportAddress?
    public var remoteAddress: TransportAddress?
    /// True for TLS (and QUIC) connections.
    public var isSecure: Bool
    /// The ALPN protocol agreed in the TLS handshake (`"h2"`, `"http/1.1"`, `"h3"`), or `nil`
    /// for cleartext connections or when the client offered none.
    public var negotiatedALPN: String?
    /// The TLS version agreed in the handshake, or `nil` for cleartext connections.
    public var tlsVersion: TLSVersion?
    /// The certificates the peer presented in the TLS handshake, DER-encoded, leaf first
    /// (#0177). On a server connection with client authentication (mutual TLS) this is the
    /// client's chain, exactly the one `TLSConfiguration.ClientAuthentication.verify` accepted;
    /// pin a client by hashing the leaf's public key. On a client connection it is the
    /// server's chain. `nil` for cleartext connections and for
    /// TLS connections whose peer sent no certificate.
    ///
    /// Read from the connection's own TLS state once, when the handshake finishes; it never
    /// comes from request headers, and copying it per request is a reference-count retain.
    /// Filled by the macOS TCP+TLS transport and the Linux TLS transport (OpenSSL, #0181). The
    /// QUIC (HTTP/3) transports have no client authentication yet and leave it `nil`.
    public var peerCertificateChain: [[UInt8]]?
    /// The user, group and process on the other end of a Unix-domain socket connection
    /// (#0178), read from the kernel once, when the connection is accepted (or made). `nil`
    /// for TCP, TLS and QUIC connections. Authorize a local client with
    /// `peerCredentials?.uid == getuid()`.
    public var peerCredentials: PeerCredentials?

    public init(
        localAddress: TransportAddress? = nil,
        remoteAddress: TransportAddress? = nil,
        isSecure: Bool = false,
        negotiatedALPN: String? = nil,
        tlsVersion: TLSVersion? = nil,
        peerCertificateChain: [[UInt8]]? = nil,
        peerCredentials: PeerCredentials? = nil
    ) {
        self.peerCredentials = peerCredentials
        self.localAddress = localAddress
        self.remoteAddress = remoteAddress
        self.isSecure = isSecure
        self.negotiatedALPN = negotiatedALPN
        self.tlsVersion = tlsVersion
        self.peerCertificateChain = peerCertificateChain
    }
}

/// A TLS protocol version by its wire value (RFC 8446 §4.2.1: `0x0303` is TLS 1.2, `0x0304`
/// TLS 1.3).
public struct TLSVersion: RawRepresentable, Sendable, Hashable, Comparable, CustomStringConvertible {
    public var rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let v1_2 = TLSVersion(rawValue: 0x0303)
    public static let v1_3 = TLSVersion(rawValue: 0x0304)

    public static func < (lhs: TLSVersion, rhs: TLSVersion) -> Bool { lhs.rawValue < rhs.rawValue }

    public var description: String {
        switch self {
        case .v1_2: "TLSv1.2"
        case .v1_3: "TLSv1.3"
        default: "TLS(0x\(String(rawValue, radix: 16)))"
        }
    }
}

/// Errors thrown by ``ByteStreamTransport`` implementations.
public enum TransportError: Error, Sendable, Hashable {
    /// The transport was closed locally (``ByteStreamTransport/close(_:)``).
    case closed
    /// A send after the sending direction was shut down with `endOfStream`.
    case outputShutdown
    /// The peer reset the connection or stopped reading.
    case connectionReset
    /// A receive was started while another receive was outstanding.
    case receiveAlreadyPending
    /// A deadline passed.
    case timedOut
    /// Reading a ``FileRegion`` failed with `errno`.
    case fileReadFailed(errno: Int32)
    /// Opening or inspecting a file failed with `errno`.
    case fileOpenFailed(errno: Int32)
    /// The file ended before the ``FileRegion`` did (the file shrank).
    case unexpectedEndOfFile
    /// Any other platform failure, with its POSIX or framework error code.
    case failed(code: Int32)
}
