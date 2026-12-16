#if canImport(Network) // Network.framework transports: Apple platforms only (Linux uses BSDSocket*, #0154)
public import HTTPCore
import Dispatch
import Network
import Synchronization

/// A QUIC listener over `NWListener` with `newConnectionGroupHandler` (issue #0098, ROADMAP §6):
/// one `NWConnectionGroup`, and so one ``QUICConnection``, per QUIC connection. Accepted
/// connections are a demand-driven `AsyncSequence`.
///
/// ## Bounded accept queue
///
/// At most ``Configuration/pendingConnectionLimit`` connections are held that Network.framework
/// has handed over but ``connections`` has not taken (in the handshake, or usable and
/// waiting). A connection beyond that is closed at once and counted in
/// ``rejectedConnectionCount``.
///
/// A connection is handed over once it is usable: its group is ready, or one of its streams
/// is (group state can lag behind streams, spike gotcha 7).
///
/// ## Binding and identity
///
/// Binds with `requiredLocalEndpoint` to ``Configuration/host`` (loopback by default, so no
/// firewall prompt; AGENTS.md). Port 0 picks a free port; ``start()`` returns it. The TLS
/// identity is a ``TLSIdentity`` loaded in memory only.
public final class QUICListener: Sendable {
    public struct Configuration: Sendable, Hashable {
        /// Numeric address to bind (`127.0.0.1`, `::1`, or `0.0.0.0` for all interfaces).
        public var host: String
        /// UDP port to bind; 0 picks a free port.
        public var port: UInt16
        /// Most accepted connections held before ``QUICListener/connections`` takes them.
        public var pendingConnectionLimit: Int
        /// Application error code for connections closed by the listener (over the limit, or
        /// not yet taken at ``QUICListener/close()``). Default `H3_NO_ERROR` (0x100).
        public var closeApplicationError: UInt64
        /// Transport settings for every connection, including the accepted ALPN list.
        public var quic: QUICConfiguration

        public init(
            host: String = "127.0.0.1",
            port: UInt16 = 0,
            pendingConnectionLimit: Int = 64,
            closeApplicationError: UInt64 = 0x100,
            quic: QUICConfiguration = QUICConfiguration()
        ) {
            precondition(pendingConnectionLimit > 0, "pendingConnectionLimit must be positive")
            self.host = host
            self.port = port
            self.pendingConnectionLimit = pendingConnectionLimit
            self.closeApplicationError = closeApplicationError
            self.quic = quic
        }
    }

    let listener: NWListener
    let queue: DispatchQueue
    let core: Core
    public let configuration: Configuration

    /// Creates the listener and installs its handlers. Nothing is bound until ``start()``.
    public convenience init(configuration: Configuration = Configuration(), identity: TLSIdentity) throws {
        try self.init(configuration: configuration, identityStore: TLSIdentityStore(identity))
    }

    /// Takes the TLS identity from `identityStore` on every handshake, so replacing it changes
    /// the certificate for new connections without restarting the listener (#0140).
    public init(configuration: Configuration = Configuration(), identityStore: TLSIdentityStore) throws {
        self.configuration = configuration
        let quic = configuration.quic.makeOptions()
        identityStore.install(on: quic.securityProtocolOptions)
        let parameters = NWParameters(quic: quic)
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = false
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(configuration.host),
            port: NWEndpoint.Port(rawValue: configuration.port) ?? .any)
        do {
            listener = try NWListener(using: parameters)
        } catch let error as NWError {
            throw TransportError(error)
        }
        queue = DispatchQueue(label: "sws.quic.listener")
        let core = Core(configuration: configuration, queue: queue)
        self.core = core

        listener.stateUpdateHandler = { [core, weak listener] state in
            core.handle(state, listener: listener)
        }
        listener.newConnectionGroupHandler = { [core] group in
            core.accept(group)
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

    /// The bound UDP port (0 until the listener is ready).
    public var port: UInt16 { core.accept.read { $0.port } }

    /// Connections closed because the pending-accept queue was full.
    public var rejectedConnectionCount: Int { core.accept.read { $0.rejected } }

    /// Connections handed over by Network.framework and not yet taken by ``connections``.
    public var pendingConnectionCount: Int { core.accept.read { $0.pendingCount } }

    /// Accepted, usable connections in the order they became usable. One consumer at a time.
    /// Iteration ends when the listener is closed and throws if it fails, or returns `nil`
    /// after ``detach()``.
    public var connections: Connections { Connections(core: core) }

    /// Stops listening, closes connections not yet taken, and ends ``connections``.
    /// Connections already taken are unaffected. Idempotent.
    public func close() async {
        let (pending, first) = await core.accept.markClosed()
        for connection in pending {
            await connection.close(applicationError: configuration.closeApplicationError)
        }
        guard first else { return }
        await core.accept.waitUntilCancelled { [listener] in listener.cancel() }
    }

    // MARK: Connections

    public struct Connections: AsyncSequence, Sendable {
        public typealias Element = QUICConnection
        public typealias Failure = any Error
        let core: Core

        public func makeAsyncIterator() -> Iterator { Iterator(core: core, epoch: core.accept.currentEpoch) }

        public struct Iterator: AsyncIteratorProtocol {
            public typealias Element = QUICConnection
            public typealias Failure = any Error
            let core: Core
            let epoch: UInt64

            public mutating func next() async throws -> QUICConnection? {
                try await core.accept.next(epoch: epoch)
            }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> QUICConnection? {
                try await core.accept.next(epoch: epoch)
            }
        }
    }
}

// MARK: - Core

extension QUICListener: DetachableListener {
    /// Ends the current ``connections`` iteration (its `next()` returns `nil`) without closing
    /// the listener; a new iterator continues with the connections that follow (#0144).
    public func detach() { core.accept.detach() }
}

extension QUICListener {
    /// The listener's accept state, confined to its queue (#0208): `newConnectionGroupHandler`
    /// and each connection's usability hop run there, so nothing per connection takes a lock.
    final class Core: Sendable {
        let accept: NWAcceptQueue<QUICConnection>
        let configuration: Configuration

        init(configuration: Configuration, queue: DispatchQueue) {
            self.configuration = configuration
            accept = NWAcceptQueue(queue: queue, limit: configuration.pendingConnectionLimit)
        }

        // MARK: Accept (on the listener queue)

        /// `newConnectionGroupHandler`: admit the connection into the bounded queue or close it.
        func accept(_ group: NWConnectionGroup) {
            let admitted = accept.admit()
            let box = NWSettleBox()
            var onUsable: (@Sendable (Bool) -> Void)?
            if admitted {
                let queue = accept.queue
                // On the connection's own queue: hop to the listener queue (#0208).
                onUsable = { [self] usable in queue.async { self.settled(box.id, usable: usable) } }
            }
            // The peer's address, so requests see it from the start (a proxy's
            // X-Forwarded-For, #0124); streams fill it in later otherwise.
            let remote = (group.descriptor as? NWMultiplexGroup)?.members.first
            let connection = QUICConnection(
                group: group, configuration: configuration.quic, remote: remote, onUsable: onUsable)
            guard admitted else {
                // Start it so it can be closed: an unstarted group cannot send anything.
                connection.startGroup()
                connection.core.abandon()
                return
            }
            box.id = ObjectIdentifier(connection)
            accept.prepare(connection)
            connection.startGroup()
        }

        /// A connection became usable (hand it over) or ended before that (drop it).
        private func settled(_ id: ObjectIdentifier?, usable: Bool) {
            guard let id, let connection = accept.removePreparing(id), usable else { return }
            accept.deliver(connection)
        }

        // MARK: State

        func handle(_ newState: NWListener.State, listener: NWListener?) {
            accept.handle(newState, listener: listener)
            if case .cancelled = newState {
                listener?.stateUpdateHandler = nil
                listener?.newConnectionGroupHandler = nil
            }
        }
    }
}
#endif
