#if canImport(Network) // Network.framework transports: Apple platforms only (Linux uses BSDSocket*, #0154)
public import HTTPCore
import Dispatch
import Network
import os
import Synchronization

/// A TCP listener over `NWListener` whose accepted connections are a demand-driven
/// `AsyncSequence` of ``TCPTransport`` (issue #0078).
///
/// ## Bounded accept queue
///
/// `NWListener` hands over connections as they arrive, whether or not anyone is accepting.
/// The listener keeps at most ``Configuration/pendingConnectionLimit`` connections that have
/// been handed over but not yet taken by ``connections`` (still in the TCP handshake or ready
/// and waiting). A connection beyond that is cancelled at once and counted in
/// ``rejectedConnectionCount``; the peer sees the connection close. Nothing is buffered
/// without bound.
///
/// ## Binding
///
/// The listener binds with `requiredLocalEndpoint` to ``Configuration/host`` (loopback by
/// default, which never triggers the application firewall prompt; see AGENTS.md). Port 0 picks
/// a free port; ``start()`` returns the actual port once the listener is ready.
///
/// Handlers are installed in `init`, before `start(queue:)`.
///
/// ## TLS
///
/// With a ``TLSConfiguration`` (#0087) every accepted connection runs the TLS handshake inside
/// Network.framework and is handed over only once it is done, with the negotiated ALPN token
/// and TLS version in ``TCPTransport/info``. A handshake that fails (a client speaking
/// cleartext, a bad ALPN offer, a rejected certificate) is logged, counted in
/// ``failedHandshakeCount`` and closed; one that does not finish within
/// ``TLSConfiguration/handshakeTimeout`` is reset. Neither reaches ``connections``.
public final class TCPListener: Sendable {
    public struct Configuration: Sendable, Hashable {
        /// Numeric address to bind (`127.0.0.1`, `::1`, or `0.0.0.0` for all interfaces).
        public var host: String
        /// Port to bind; 0 picks a free port.
        public var port: UInt16
        /// Most accepted connections held before ``TCPListener/connections`` takes them.
        public var pendingConnectionLimit: Int
        /// Socket options for accepted connections.
        public var tcp: TCPConfiguration

        public init(
            host: String = "127.0.0.1",
            port: UInt16 = 0,
            pendingConnectionLimit: Int = 64,
            tcp: TCPConfiguration = TCPConfiguration()
        ) {
            precondition(pendingConnectionLimit > 0, "pendingConnectionLimit must be positive")
            self.host = host
            self.port = port
            self.pendingConnectionLimit = pendingConnectionLimit
            self.tcp = tcp
        }
    }

    let listener: NWListener
    let queue: DispatchQueue
    let core: Core
    public let configuration: Configuration
    /// The TLS settings, or `nil` for cleartext TCP.
    public let tls: TLSConfiguration?

    /// Creates the listener and installs its handlers. Nothing is bound until ``start()``.
    /// With `tls`, it serves TLS over TCP (#0087).
    public init(configuration: Configuration = Configuration(), tls: TLSConfiguration? = nil) throws {
        self.configuration = configuration
        self.tls = tls
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(configuration.host),
            port: NWEndpoint.Port(rawValue: configuration.port) ?? .any)
        let parameters = configuration.tcp.makeParameters(localEndpoint: endpoint, tls: try tls?.makeOptions())
        do {
            listener = try NWListener(using: parameters)
        } catch let error as NWError {
            throw TransportError(error)
        }
        queue = DispatchQueue(label: tls == nil ? "sws.tcp.listener" : "sws.tls.listener")
        let core = Core(limit: configuration.pendingConnectionLimit, handshakeTimeout: tls?.handshakeTimeout, queue: queue)
        self.core = core

        listener.stateUpdateHandler = { [core, weak listener] state in
            core.handle(state, listener: listener)
        }
        listener.newConnectionHandler = { [core] connection in
            core.accept(connection)
        }
    }

    deinit {
        listener.cancel()
    }

    /// Binds and starts listening; returns the bound port once the listener is ready.
    @discardableResult
    public func start() async throws -> UInt16 {
        try await core.accept.start({ [listener, queue] in listener.start(queue: queue) },
                                    onCancel: { [listener] in listener.cancel() })
    }

    /// The bound port (0 until the listener is ready).
    public var port: UInt16 { core.accept.read { $0.port } }

    /// The bound address (`nil` until the listener is ready).
    public var localAddress: TransportAddress? {
        let port = self.port
        return port == 0 ? nil : TransportAddress(host: configuration.host, port: port)
    }

    /// Connections cancelled because the pending-accept queue was full.
    public var rejectedConnectionCount: Int { core.accept.read { $0.rejected } }

    /// Accepted connections whose TCP or TLS handshake failed, or that were reset by the
    /// handshake timeout (TLS only). They never reach ``connections``.
    public var failedHandshakeCount: Int { core.accept.read { _ in core.failedHandshakes } }

    /// Connections handed over by Network.framework and not yet taken by ``connections``.
    public var pendingConnectionCount: Int { core.accept.read { $0.pendingCount } }

    /// Accepted connections, ready to use, in arrival order. One consumer at a time. Iteration
    /// ends when the listener is closed and throws if it fails, or returns `nil` after
    /// ``detach()``.
    public var connections: Connections { Connections(core: core) }

    /// Stops listening, cancels connections not yet taken, and ends ``connections``.
    /// Connections already taken are unaffected. Idempotent.
    public func close() async {
        let (pending, first) = await core.accept.markClosed()
        for transport in pending {
            await transport.close(.shutdown)
        }
        guard first else { return }
        await core.accept.waitUntilCancelled { [listener] in listener.cancel() }
    }

    // MARK: Connections

    /// A demand-driven sequence of accepted connections: `next()` takes one from the bounded
    /// pending queue or suspends until one is ready.
    public struct Connections: AsyncSequence, Sendable {
        public typealias Element = TCPTransport
        public typealias Failure = any Error
        let core: Core

        public func makeAsyncIterator() -> Iterator { Iterator(core: core, epoch: core.accept.currentEpoch) }

        public struct Iterator: AsyncIteratorProtocol {
            let core: Core
            let epoch: UInt64

            public mutating func next() async throws -> TCPTransport? {
                try await core.accept.next(epoch: epoch)
            }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> TCPTransport? {
                try await core.accept.next(epoch: epoch)
            }
        }
    }
}

// MARK: - Core

extension TCPListener: DetachableListener {
    /// Ends the current ``connections`` iteration (its `next()` returns `nil`) without closing
    /// the listener; a new iterator continues with the connections that follow (#0144).
    public func detach() { core.accept.detach() }
}

extension TCPListener {
    /// The listener's accept state, confined to its queue (#0208): `newConnectionHandler`, the
    /// handshake timers and each connection's settle hop all run there, so nothing per
    /// connection takes a lock.
    final class Core: @unchecked Sendable {
        // @unchecked: `failedHandshakes` is touched only on `accept.queue`.
        let accept: NWAcceptQueue<TCPTransport>
        /// Accepted connections whose handshake failed or timed out (on the queue).
        var failedHandshakes = 0
        /// TLS only: how long a connection may stay in the handshake.
        let handshakeTimeout: Duration?
        var queue: DispatchQueue { accept.queue }

        static let log = Logger(subsystem: "PhotonHTTP", category: "TLS")

        init(limit: Int, handshakeTimeout: Duration?, queue: DispatchQueue) {
            self.handshakeTimeout = handshakeTimeout
            accept = NWAcceptQueue(queue: queue, limit: limit)
        }

        // MARK: Accept (on the listener queue)

        /// `newConnectionHandler`: admit the connection into the bounded queue or cancel it.
        func accept(_ connection: NWConnection) {
            let handedOverAt = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard accept.admit() else {
                connection.cancel()
                return
            }
            let box = NWSettleBox()
            let transport = TCPTransport(connection: connection, failsWhileWaiting: false) { [self] failure in
                // On the connection's own queue: hop to the listener queue, which owns the
                // accept state (#0208).
                queue.async { self.settled(box.id, failure: failure) }
            }
            box.id = ObjectIdentifier(transport)
            transport.core.state.withLock { $0.handedOverAt = handedOverAt }
            accept.prepare(transport)
            transport.startConnection()
            if let handshakeTimeout {
                let (seconds, attoseconds) = handshakeTimeout.components
                let nanoseconds = Int(clamping: seconds) &* 1_000_000_000 &+ Int(attoseconds / 1_000_000_000)
                // The transport weakly, not its ObjectIdentifier (#0233): by the time the timer
                // fires the transport may be gone and a later connection's, allocated at the same
                // address, in its handshake under the same identifier; the timer reset it.
                queue.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { [weak self, weak transport] in
                    guard let transport else { return }
                    self?.handshakeTimedOut(transport)
                }
            }
        }

        /// The handshake timer fired: reset the connection if it is still in the handshake.
        /// Its `.cancelled` state then settles it as failed.
        private func handshakeTimedOut(_ timed: TCPTransport) {
            guard let transport = accept.preparingElement(ObjectIdentifier(timed)), transport === timed else { return }
            let remote = transport.connection.endpoint
            Self.log.info("TLS handshake with \(String(describing: remote), privacy: .public) timed out; closing")
            transport.core.state.withLock { $0.handshakeTimedOut = true }
            transport.connection.forceCancel()
        }

        /// An accepted connection became ready (hand it over) or failed (drop it).
        private func settled(_ id: ObjectIdentifier?, failure: TransportError?) {
            guard let id, let transport = accept.removePreparing(id) else { return }
            if let failure {
                guard !accept.closeCalled else { return }
                failedHandshakes += 1
                let timedOut = transport.core.state.withLock { $0.handshakeTimedOut }
                if !timedOut {
                    // Logged outside the hot path: a failed handshake is per connection.
                    let remote = transport.connection.endpoint
                    Self.log.info("handshake with \(String(describing: remote), privacy: .public) failed: \(String(describing: failure), privacy: .public); closing")
                }
                return
            }
            accept.deliver(transport)
        }

        // MARK: State

        func handle(_ newState: NWListener.State, listener: NWListener?) {
            accept.handle(newState, listener: listener)
            if case .cancelled = newState {
                listener?.stateUpdateHandler = nil
                listener?.newConnectionHandler = nil
            }
        }
    }
}
#endif
