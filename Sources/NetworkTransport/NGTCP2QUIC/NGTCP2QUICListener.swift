// ngtcp2 QUIC (#0162): on Linux with OpenSSL, and on macOS with the NGTCP2 trait next to
// Network.framework's QUIC (#0186). Both only with the HTTP3 trait.
#if HTTP3 && canImport(CNGTCP2) && ((os(Linux) && OpenSSL) || NGTCP2)
public import HTTPCore
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import Synchronization

/// A QUIC listener over ngtcp2 and OpenSSL 3.5: Linux's QUIC listener (M19 #0162; `QUICListener`
/// there), and on macOS with the NGTCP2 trait an alternative to the Network.framework
/// `QUICListener` (#0186). Both conform to ``MultiplexedTransportListener``, so `HTTP3` and
/// `photon` use either unchanged.
///
/// ``QUICConfiguration/engineThreads`` ``NGTCP2QUICEngine`` threads each own a UDP socket on the port
/// and the connections they accepted (#0186; one per core by default, #0212). A connection is handed
/// over once its handshake completes; at most ``Configuration/pendingConnectionLimit`` per
/// engine wait to be taken, and one beyond that is closed with
/// ``Configuration/closeApplicationError``.
///
/// A server takes connections through ``loopAcceptors()`` (#0209): one acceptor per engine,
/// whose task runs on the engine, so a connection is handed over and its task tree started on
/// the thread that owns it, with nothing shared between engines. ``connections`` (one consumer
/// for every engine, through one queue) is the fallback for other consumers; once it is read,
/// the engines hand connections to it instead.
///
/// The TLS identity is taken from the store when each connection starts, so replacing it (a
/// reload) changes the certificate for new connections.
public final class NGTCP2QUICListener: Sendable {
    public struct Configuration: Sendable, Hashable {
        /// Numeric address to bind (`127.0.0.1`, `::1`, `0.0.0.0`, or `::` for both families).
        public var host: String
        /// UDP port to bind; 0 picks a free port.
        public var port: UInt16
        /// Most accepted connections held before ``NGTCP2QUICListener/connections`` takes them.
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
    public static var isAvailable: Bool { NGTCP2QUICEngine.initialized }

    public let configuration: Configuration
    let identityStore: TLSIdentityStore
    let engines = Mutex<[NGTCP2QUICEngine]>([])
    let acceptQueue: BoundedAsyncQueue<NGTCP2QUICConnection>
    let closed = Mutex(false)
    /// Loop acceptors' generation and whether ``connections`` was read. Taken when the server
    /// starts accepting, at a restart's hand-over and by ``connections``, never per connection.
    let accepting = Mutex(AcceptingState())

    struct AcceptingState {
        var epoch: UInt64 = 0
        var shared = false
    }

    public convenience init(configuration: Configuration = Configuration(), identity: TLSIdentity) throws {
        try self.init(configuration: configuration, identityStore: TLSIdentityStore(identity))
    }

    public init(configuration: Configuration = Configuration(), identityStore: TLSIdentityStore) throws {
        self.configuration = configuration
        self.identityStore = identityStore
        self.acceptQueue = BoundedAsyncQueue(capacity: configuration.pendingConnectionLimit)
    }

    /// Engine threads to run: ``QUICConfiguration/engineThreads``, 0 (the default) meaning one
    /// per core.
    ///
    /// #0212: one per core is the same count as the event loops (``WorkerIndices/loopCount``,
    /// active processors capped at ``WorkerThread/capacity``), so HTTP/3 uses every core the
    /// way TCP does; a single engine capped default-config h3 at one core. No higher cap: an
    /// engine that has no datagrams sleeps in `poll`, and the kernel's `SO_REUSEPORT` hash
    /// spreads connections over all of them. Engines past the free worker indices still run,
    /// only without per-worker caches (``WorkerIndices/borrow()``).
    var engineCount: Int {
        // macOS (#0214): Darwin's SO_REUSEPORT does not spread UDP datagrams over sockets, so
        // engines share the port through per-connection connected sockets instead
        // (NGTCP2QUICEngine+Darwin.swift).
        let requested = configuration.quic.engineThreads
        return requested > 0 ? requested : min(255, WorkerIndices.loopCount)
    }

    /// Binds the UDP socket and starts the engine; returns the bound port.
    public func start() async throws -> UInt16 {
        if let running = engines.withLock({ $0.first }) { return running.port }
        if closed.withLock({ $0 }) { throw TransportError.closed }
        let count = engineCount
        #if os(Linux)
        let reusePort = count > 1, connected = false
        func listens(_ shard: Int) -> Bool { true }
        #else
        // macOS (#0214): shard 0 alone listens; every client address gets its own connected
        // socket, with one engine too (no per-datagram addresses: 25.7k → 35.6k req/s).
        let connected = true
        let reusePort = true
        func listens(_ shard: Int) -> Bool { shard == 0 }
        #endif
        var made: [NGTCP2QUICEngine] = []
        do {
            for shard in 0..<count {
                // The first engine binds the configured port (0: a free one); the rest join it.
                made.append(try NGTCP2QUICEngine(configuration: configuration.quic, host: configuration.host,
                                           port: made.first?.port ?? configuration.port, identityStore: identityStore,
                                           acceptQueue: acceptQueue, pendingConnectionLimit: configuration.pendingConnectionLimit,
                                           closeApplicationError: configuration.closeApplicationError,
                                           shard: UInt8(shard), engineCount: count, reusePort: reusePort,
                                           listens: listens(shard), connectedSockets: connected))
            }
        } catch TransportError.failed(code: -1) {
            for engine in made { engine.closeUnstarted() }
            throw QUICUnavailableError()
        } catch {
            for engine in made { engine.closeUnstarted() }
            throw error
        }
        for engine in made { engine.shards = made }
        engines.withLock { $0 = made }
        for engine in made { engine.start() }
        return made[0].port
    }

    /// The bound port (0 until started).
    public var port: UInt16 { engines.withLock { $0.first?.port ?? 0 } }

    /// Every engine's connections, through one queue. One consumer at a time; do not use
    /// ``loopAcceptors()`` as well.
    public var connections: Connections {
        let running = engines.withLock { $0 }
        guard !running.isEmpty else { return Connections(queue: nil) }
        let switching = accepting.withLock { state -> Bool in
            defer { state.shared = true }
            return !state.shared
        }
        if switching {
            for engine in running { engine.perform { engine.useSharedAcceptQueue() } }
        }
        return Connections(queue: acceptQueue)
    }

    // MARK: Loop acceptors (#0209)

    /// One acceptor per engine, of a new generation: each runs on its engine and takes the
    /// connections that engine accepted. Throws ``TransportError/closed`` before ``start()``,
    /// after ``close()`` or once ``connections`` was read. (An engine without a worker index
    /// still works: its acceptor and connections reach it through ``NGTCP2QUICEngine/perform(_:)``.)
    public func loopAcceptors() throws -> [NGTCP2QUICLoopAcceptor] {
        let running = engines.withLock { $0 }
        guard !running.isEmpty, !closed.withLock({ $0 }) else { throw TransportError.closed }
        let epoch = try accepting.withLock { state throws(TransportError) -> UInt64 in
            if state.shared { throw .closed }
            return state.epoch
        }
        return running.map { NGTCP2QUICLoopAcceptor(engine: $0, epoch: epoch) }
    }

    /// Whether ``connections`` was read (tests: the server used the acceptors instead).
    package var connectionsWereRead: Bool { accepting.withLock { $0.shared } }

    /// Ends the current acceptors (their waits return false and they take nothing more)
    /// without closing the listener: a restart hands the listener to the next generation,
    /// whose ``loopAcceptors()`` continue with the connections that follow.
    public func detachLoopAcceptors() {
        let epoch = accepting.withLock { state -> UInt64 in
            state.epoch += 1
            return state.epoch
        }
        for engine in engines.withLock({ $0 }) { engine.perform { engine.detachAcceptors(before: epoch) } }
    }

    public struct Connections: AsyncSequence, Sendable {
        public typealias Element = NGTCP2QUICConnection
        public typealias Failure = any Error
        let queue: BoundedAsyncQueue<NGTCP2QUICConnection>?

        public func makeAsyncIterator() -> Iterator { Iterator(queue: queue) }

        public struct Iterator: AsyncIteratorProtocol {
            let queue: BoundedAsyncQueue<NGTCP2QUICConnection>?
            public mutating func next() async throws -> NGTCP2QUICConnection? {
                guard let queue else { return nil }
                let connection = await queue.next()
                connection?.markTaken()
                return connection
            }
            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> NGTCP2QUICConnection? {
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
        for engine in engines.withLock({ $0 }) { await engine.stopListening() }
    }
}

/// HTTP/3 needs OpenSSL 3.5's QUIC TLS API; this build links an older OpenSSL.
public struct QUICUnavailableError: Error, CustomStringConvertible, Sendable {
    public var description: String {
        "HTTP/3 on Linux needs OpenSSL 3.5 or later (this build links an older one); build with scripts/linux/build-ubuntu.sh, or remove \"http3\""
    }
}

extension NGTCP2QUICListener: LoopAcceptingMultiplexedListener {}

/// One engine's share of an ``NGTCP2QUICListener`` (#0209): its task runs on the engine and
/// takes the connections that engine accepted, handed over on the engine's own thread.
public struct NGTCP2QUICLoopAcceptor: LoopAcceptor {
    public typealias Transport = NGTCP2QUICConnection

    let engine: NGTCP2QUICEngine
    let epoch: UInt64

    public var executor: any TaskExecutor { engine }

    public func accept() async throws -> NGTCP2QUICConnection? {
        await engine.takeAccepted(epoch: epoch)
    }

    public func waitForConnection() async throws -> Bool {
        switch await engine.waitForAccepted(epoch: epoch) {
        case .ready: return true
        case .ended: return false
        case .cancelled: throw CancellationError()
        }
    }
}

extension NGTCP2QUICListener: MultiplexedTransportListener {
    public func listen() async throws -> TransportAddress {
        let port = try await start()
        return TransportAddress(host: configuration.host, port: port)
    }

    public func connectionInfo(_ connection: NGTCP2QUICConnection) -> ConnectionInfo { connection.info }

    public func refuse(_ connection: NGTCP2QUICConnection) async {
        await connection.close(applicationError: configuration.closeApplicationError)
    }
}
#endif

#if os(Linux) && HTTP3 && canImport(CNGTCP2) && OpenSSL
// On Linux the ngtcp2 types are the QUIC transport, under the names the macOS Network.framework
// ones use (#0186).
public typealias QUICListener = NGTCP2QUICListener
public typealias QUICConnection = NGTCP2QUICConnection
public typealias QUICStreamTransport = NGTCP2QUICStreamTransport
#endif
