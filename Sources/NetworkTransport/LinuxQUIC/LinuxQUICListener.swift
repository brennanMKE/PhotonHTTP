#if canImport(CNGTCP2) && !canImport(Network) && OpenSSL
public import HTTPCore
import Synchronization

/// A QUIC listener on Linux over ngtcp2 and OpenSSL 3.5 (M19 #0162), with the API of the
/// macOS ``QUICListener`` (Network.framework), so `HTTP3` and `photon` use either unchanged.
///
/// One ``QUICEngine`` thread owns the UDP socket and all connections. A connection is handed
/// over once its handshake completes; at most ``Configuration/pendingConnectionLimit`` wait
/// for ``connections`` to take them, and one beyond that is closed with
/// ``Configuration/closeApplicationError``.
///
/// The TLS identity is taken from the store when each connection starts, so replacing it (a
/// reload) changes the certificate for new connections.
public final class QUICListener: Sendable {
    public struct Configuration: Sendable, Hashable {
        /// Numeric address to bind (`127.0.0.1`, `::1`, `0.0.0.0`, or `::` for both families).
        public var host: String
        /// UDP port to bind; 0 picks a free port.
        public var port: UInt16
        /// Most accepted connections held before ``QUICListener/connections`` takes them.
        public var pendingConnectionLimit: Int
        /// Application error code for connections the listener closes. Default `H3_NO_ERROR`.
        public var closeApplicationError: UInt64
        /// Transport settings for every connection, including the accepted ALPN list.
        public var quic: QUICConfiguration

        public init(host: String = "127.0.0.1", port: UInt16 = 0, pendingConnectionLimit: Int = 64,
                    closeApplicationError: UInt64 = 0x100, quic: QUICConfiguration = QUICConfiguration()) {
            precondition(pendingConnectionLimit > 0, "pendingConnectionLimit must be positive")
            self.host = host
            self.port = port
            self.pendingConnectionLimit = pendingConnectionLimit
            self.closeApplicationError = closeApplicationError
            self.quic = quic
        }
    }

    /// Whether this build can serve QUIC: it links OpenSSL 3.5 or later (QUIC TLS API).
    public static var isAvailable: Bool { QUICEngine.initialized }

    public let configuration: Configuration
    let identityStore: TLSIdentityStore
    let engine = Mutex<QUICEngine?>(nil)
    let closed = Mutex(false)

    public convenience init(configuration: Configuration = Configuration(), identity: TLSIdentity) throws {
        try self.init(configuration: configuration, identityStore: TLSIdentityStore(identity))
    }

    public init(configuration: Configuration = Configuration(), identityStore: TLSIdentityStore) throws {
        self.configuration = configuration
        self.identityStore = identityStore
    }

    /// Binds the UDP socket and starts the engine; returns the bound port.
    public func start() async throws -> UInt16 {
        if let running = engine.withLock({ $0 }) { return running.port }
        if closed.withLock({ $0 }) { throw TransportError.closed }
        let made: QUICEngine
        do {
            made = try QUICEngine(configuration: configuration.quic, host: configuration.host, port: configuration.port,
                                  identityStore: identityStore, pendingConnectionLimit: configuration.pendingConnectionLimit,
                                  closeApplicationError: configuration.closeApplicationError)
        } catch TransportError.failed(code: -1) {
            throw QUICUnavailableError()
        }
        engine.withLock { $0 = made }
        made.start()
        return made.port
    }

    /// The bound port (0 until started).
    public var port: UInt16 { engine.withLock { $0?.port ?? 0 } }

    public var connections: Connections { Connections(queue: engine.withLock { $0?.acceptQueue }) }

    public struct Connections: AsyncSequence, Sendable {
        public typealias Element = QUICConnection
        public typealias Failure = any Error
        let queue: BoundedAsyncQueue<QUICConnection>?

        public func makeAsyncIterator() -> Iterator { Iterator(queue: queue) }

        public struct Iterator: AsyncIteratorProtocol {
            let queue: BoundedAsyncQueue<QUICConnection>?
            public mutating func next() async throws -> QUICConnection? {
                guard let queue else { return nil }
                let connection = await queue.next()
                connection?.markTaken()
                return connection
            }
            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> QUICConnection? {
                guard let queue else { return nil }
                let connection = await queue.next()
                connection?.markTaken()
                return connection
            }
        }
    }

    /// Stops accepting and closes connections not yet taken; taken connections keep running
    /// (they drain), and the engine thread ends after the last one. Idempotent.
    public func close() async {
        closed.withLock { $0 = true }
        await engine.withLock { $0 }?.stopListening()
    }
}

/// HTTP/3 needs OpenSSL 3.5's QUIC TLS API; this build links an older OpenSSL.
public struct QUICUnavailableError: Error, CustomStringConvertible, Sendable {
    public var description: String {
        "HTTP/3 on Linux needs OpenSSL 3.5 or later (this build links an older one); build with scripts/linux/build-ubuntu.sh, or remove \"http3\""
    }
}

extension QUICListener: MultiplexedTransportListener {
    public func listen() async throws -> TransportAddress {
        let port = try await start()
        return TransportAddress(host: configuration.host, port: port)
    }

    public func connectionInfo(_ connection: QUICConnection) -> ConnectionInfo { connection.info }

    public func refuse(_ connection: QUICConnection) async {
        await connection.close(applicationError: configuration.closeApplicationError)
    }
}
#endif
