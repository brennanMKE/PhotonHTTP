public import HTTPCore
import AccessLog
public import Synchronization

extension ReloadableHandler {
    /// Reopens every live chain's access log file by its path (`SIGHUP`, #0127), so lines
    /// written from now on go to a new file after a log rotator renamed the old one.
    public func reopenAccessLogs() {
        for handler in liveHandlers {
            for case let log as AccessLog in MiddlewareChainInspector.serverComponents(in: handler) {
                log.reopen()
            }
        }
    }
}

extension ServerSettings {
    /// The keys that take effect only at startup, because they configure the listeners, the
    /// protocols or the server itself rather than the handler chain: those whose values differ
    /// between `self` and `other` (#0127).
    ///
    /// `tls.identity` and `tls.password` / `tls.passwordEnv` are not listed: SIGHUP rereads the
    /// identity file and running listeners present it to new handshakes (#0140). Adding or
    /// removing `tls`, switching between `tls.identity` and `tls.acme` (#0152), or changing
    /// `tls.port`, needs a restart. `tls.acme` itself reloads: changed names or CA start a new
    /// order (the executable replaces the certificate manager).
    public func restartOnlyChanges(comparedTo other: ServerSettings) -> [String] {
        var keys: [String] = []
        if host != other.host { keys.append("host") }
        if port != other.port { keys.append("port") }
        if transport != other.transport { keys.append("transport") }
        switch (tls, other.tls) {
        case (nil, nil): break
        case (let new?, let old?):
            // #0152: `identity` ↔ `acme` swaps the certificate source, like adding `tls`.
            if (new.acme == nil) != (old.acme == nil) {
                keys.append("tls")
            } else if new.port != old.port {
                keys.append("tls.port")
            }
        default: keys.append("tls")
        }
        if http3 != other.http3 { keys.append("http3") }
        if http2 != other.http2 { keys.append("http2") }
        if maxConnections != other.maxConnections { keys.append("maxConnections") }
        if drainTimeout != other.drainTimeout { keys.append("drainTimeout") }
        if timeouts != other.timeouts { keys.append("timeouts") }
        if maxBodySize != other.maxBodySize { keys.append("maxBodySize") }
        return keys
    }
}

/// The non-generic part of a ``ReloadableHandler`` generation: the write-once link to its
/// successor. Non-generic so the request path's atomic load and lock are specialized code, not
/// generic code run through metadata.
///
/// The links are not read on the request path (#0142). They keep every newer generation
/// alive for as long as a connection holds an older one in its context, which is what makes
/// the request path's unretained load of the current generation safe.
@usableFromInline
class ReloadGenerationLink: @unchecked Sendable {
    /// The generation that replaced this one, held strongly; set once.
    private let successor = Mutex<ReloadGenerationLink?>(nil)

    init() {}

    /// Links `next` as this generation's successor. Once only.
    final func link(_ next: ReloadGenerationLink) {
        successor.withLock { $0 = next }
    }
}

/// The connection's generation in its ``RequestContext``. Not nested in the generic handler: a
/// generic key type would cost a metadata lookup per request. One ``ReloadableHandler`` per
/// chain.
@usableFromInline
enum ReloadGenerationKey: RequestContextKey {
    @usableFromInline static var defaultValue: ReloadGenerationLink? { nil }
}

/// The current generation.
///
/// - ``loadUnretained()`` is one acquiring atomic load and no reference counting: the request
///   path on a connection that holds a generation (#0142). The pointer stays valid because the
///   connection's generation is alive (its context holds it) and links strongly to every newer
///   one, and the current generation is never older than the connection's.
/// - ``load()`` takes the lock and returns a strong reference: requests without connection
///   state, which nothing else keeps alive across a swap.
@usableFromInline
final class ReloadCurrentGeneration: Sendable {
    let current: Mutex<ReloadGenerationLink>
    @usableFromInline let unretained: Atomic<Unmanaged<ReloadGenerationLink>>

    init(_ generation: ReloadGenerationLink) {
        current = Mutex(generation)
        unretained = Atomic(Unmanaged.passUnretained(generation))
    }

    @usableFromInline
    func load() -> ReloadGenerationLink {
        current.withLock { $0 }
    }

    @inlinable
    func loadUnretained() -> Unmanaged<ReloadGenerationLink> {
        unretained.load(ordering: .acquiring)
    }

    /// Called with the handler's state lock held, after `generation` was linked from its
    /// predecessor, so a request that loads it finds it alive.
    func store(_ generation: ReloadGenerationLink) {
        current.withLock { $0 = generation }
        unretained.store(Unmanaged.passUnretained(generation), ordering: .releasing)
    }
}

/// A handler chain that can be replaced while the server runs (#0127): `SIGHUP` builds a new
/// chain from the reloaded `http-config.json` and ``replace(with:)`` swaps it in for new
/// requests, while requests already running finish on the chain they started with.
///
/// The server sees one handler that is also a ``ConnectionObserver``, a ``ServerComponent``
/// and a ``RequestStartTimeConsumer``, and forwards each role to the chains inside it:
///
/// - **Requests** run on the chain that is current when the request starts: one acquiring
///   atomic load of the current generation, unretained, when the request's connection holds a
///   generation (#0142; a walk of the context's values, usually one node, tells). No lock, no
///   reference counting and no allocation; only a request without connection state (a runner
///   driven without ``ConnectionObservers``) takes the lock.
/// - **Connections** are opened and closed with the observers (an access log's buffers) of
///   the chain that was current when they opened.
/// - **Components** (an access log's writer, a proxy's pool) of each chain run as child tasks
///   of ``run(server:)``. An old chain is retired, and its components cancelled (an access log
///   writes what it still holds), once it is no longer current and every connection opened
///   while it or an older chain was current has closed: a request on such a connection may
///   still be running on it.
///
/// Start time is stamped for every request because a reloaded chain may add an access log.
/// Use at most one per chain: the connection's generation is kept under one context key.
public final class ReloadableHandler<Handler: HTTPHandler>: HTTPHandler, ConnectionObserver, ServerComponent,
    RequestStartTimeConsumer, Sendable
{
    /// One chain and what the server would have found in it.
    @usableFromInline
    final class Generation: ReloadGenerationLink, @unchecked Sendable {
        @usableFromInline let number: UInt64
        @usableFromInline let handler: Handler
        let components: [any ServerComponent]
        let observers: ConnectionObservers
        /// Error pages and access logs for the responses runners write themselves (#0139).
        let protocolObservers: ProtocolResponseObservers
        /// Triggers when the generation is retired.
        let retired = ShutdownSignal()
        /// The chain's extended CONNECT protocols, found once (#0207): HTTP/2 and HTTP/3 ask
        /// at every connection start.
        let extendedConnectProtocols: [String]

        init(number: UInt64, handler: Handler) {
            self.number = number
            self.handler = handler
            self.components = MiddlewareChainInspector.serverComponents(in: handler)
            self.observers = ConnectionObservers(chain: handler)
            self.protocolObservers = ProtocolResponseObservers(chain: handler)
            self.extendedConnectProtocols = MiddlewareChainInspector.extendedConnectProtocols(in: handler)
            super.init()
        }
    }

    /// Taken by reloads, by ``run(server:)``, by a connection of an old generation when it
    /// closes, and by ``current`` / ``liveHandlers`` (tests, SIGHUP log reopen); never by a
    /// connection of the current generation (#0207: not by connection starts either).
    @usableFromInline
    struct State {
        /// Live generations, oldest first; the last is current.
        @usableFromInline var generations: [Generation]
        /// Generations not yet started by ``run(server:)``.
        var pending: [Generation] = []
        var waiter: CheckedContinuation<Void, Never>?
    }

    /// One shard's view (#0190): the generation its new connections open on, and the
    /// connections opened minus closed on this shard per generation number. A connection
    /// opens and closes on its own thread's shard, so it never takes a lock that another
    /// shard's connections take. A connection can close on another shard than it opened on,
    /// so a shard's count can be negative; only the sum over the shards means anything.
    struct Shard: Sendable {
        var current: Generation
        var connections: [UInt64: Int] = [:]
    }

    let state: Mutex<State>
    let shards: PerShard<Shard>
    @usableFromInline let currentGeneration: ReloadCurrentGeneration

    /// Serves `handler` until the first ``replace(with:)``.
    public init(_ handler: Handler) {
        let first = Generation(number: 0, handler: handler)
        state = Mutex(State(generations: [first], pending: [first]))
        shards = PerShard { Shard(current: first) }
        currentGeneration = ReloadCurrentGeneration(first)
    }

    /// The chain new requests run on.
    public var current: Handler { state.withLock { $0.generations.last! }.handler }

    /// Chains not yet retired, oldest first (the last is ``current``).
    public var liveHandlers: [Handler] { state.withLock { $0.generations.map(\.handler) } }

    /// Makes `handler` the chain for new requests and connections. Its components start at
    /// once (when ``run(server:)`` is running); the previous chain retires when its
    /// connections have closed.
    public func replace(with handler: Handler) {
        let (waiter, retired) = state.withLock { state -> (CheckedContinuation<Void, Never>?, [Generation]) in
            let previous = state.generations.last!
            let next = Generation(number: previous.number &+ 1, handler: handler)
            state.generations.append(next)
            state.pending.append(next)
            previous.link(next)
            currentGeneration.store(next)
            // Every shard opens new connections on `next` before the sums below, so a
            // connection that opened on `previous` is in them.
            shards.forEach { $0.current = next }
            let waiter = state.waiter
            state.waiter = nil
            return (waiter, retireIdle(&state))
        }
        for generation in retired { generation.retired.trigger() }
        waiter?.resume()
    }

    /// Removes the oldest generations that are not current and have no open connections,
    /// summing each one's counts over the shards (O(shards), at a reload or when a connection
    /// of an old generation closes).
    func retireIdle(_ state: inout State) -> [Generation] {
        var retired: [Generation] = []
        while state.generations.count > 1 {
            let number = state.generations[0].number
            let open = shards.reduce(0) { sum, shard in sum += shard.connections[number, default: 0] }
            guard open == 0 else { break }
            shards.forEach { _ = $0.connections.removeValue(forKey: number) }
            retired.append(state.generations.removeFirst())
        }
        return retired
    }

    // MARK: HTTPHandler

    @inlinable
    public func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        try await generation(for: context).handler.handle(request, context: context)
    }

    /// The current generation. On a connection that holds a generation, an unretained atomic
    /// load (see ``ReloadCurrentGeneration``); otherwise the lock.
    /// Inlinable so the caller specializes the chain's `handle`.
    @inlinable
    func generation(for context: RequestContext) -> Generation {
        if context.contains(ReloadGenerationKey.self) {
            // Every link in this handler is one of its generations.
            return unsafeDowncast(currentGeneration.loadUnretained().takeUnretainedValue(), to: Generation.self)
        }
        return unsafeDowncast(currentGeneration.load(), to: Generation.self)
    }

    // MARK: ConnectionObserver

    public func connectionWillStart(_ connection: inout ConnectionContext) {
        let generation = shards.withCurrent { shard -> Generation in
            shard.connections[shard.current.number, default: 0] += 1
            return shard.current
        }
        connection.requestContext[ReloadGenerationKey.self] = generation
        // The connection's runner styles and records its own responses with this chain's
        // elements (the server cannot see inside a reloadable chain).
        if !generation.protocolObservers.isEmpty {
            connection.protocolResponseObservers = generation.protocolObservers
        }
        generation.observers.connectionWillStart(&connection)
    }

    public func connectionDidEnd(_ connection: ConnectionContext) {
        guard let link = connection.requestContext[ReloadGenerationKey.self] else { return }
        let generation = unsafeDowncast(link, to: Generation.self)
        generation.observers.connectionDidEnd(connection)
        let superseded = shards.withCurrent { shard -> Bool in
            shard.connections[generation.number, default: 0] -= 1
            return shard.current !== generation
        }
        // Still current on this shard: a reload has not reached it, and when it does it sums
        // this close. Otherwise this may have been the old generation's last connection.
        guard superseded else { return }
        let retired = state.withLock { retireIdle(&$0) }
        for generation in retired { generation.retired.trigger() }
    }

    // MARK: ServerComponent

    /// Runs every generation's components until cancelled: the current ones, and each new
    /// chain's as it is swapped in. A retired chain's components are cancelled. A component
    /// error shuts the server down as it would without reloading.
    public func run(server: ServerHandle) async throws {
        try await withThrowingDiscardingTaskGroup { group in
            while !Task.isCancelled {
                let started = state.withLock { state -> [Generation] in
                    defer { state.pending = [] }
                    return state.pending
                }
                for generation in started where !generation.components.isEmpty {
                    group.addTask {
                        try await Self.run(generation, server: server)
                    }
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let resumeNow = state.withLock { state -> Bool in
                            if !state.pending.isEmpty || Task.isCancelled { return true }
                            state.waiter = continuation
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
                        defer { state.waiter = nil }
                        return state.waiter
                    }
                    waiter?.resume()
                }
            }
        }
    }

    /// One generation's components, until it retires or the server cancels them.
    static func run(_ generation: Generation, server: ServerHandle) async throws {
        try await withThrowingTaskGroup { group in
            for component in generation.components {
                group.addTask { try await component.run(server: server) }
            }
            group.addTask {
                await generation.retired.wait()
                throw CancellationError()
            }
            do {
                // The first to finish: a component error, or the retirement.
                while try await group.next() != nil {}
            } catch is CancellationError {
                group.cancelAll()
                // Let the components finish their shutdown work (a log flush).
                while (try? await group.next()) != nil {}
            }
        }
    }
}

/// #0135: HTTP/2 and HTTP/3 look for extended CONNECT providers (WebSockets, a proxy with a
/// `websocket` mount) with ``MiddlewareChainInspector/extendedConnectProtocols(in:)`` when a
/// connection starts. The wrapper answers for its current chain, so a reload that adds or
/// removes one is seen by new connections. Each generation finds its protocols once, and a
/// connection reads them from its own shard's current generation (#0190's ``PerShard``), so a
/// connection start takes no lock other connections take (#0207). It is deliberately not a
/// ``MiddlewareChainContainer``: the server would then also find, and run a second time, the
/// chain's components and observers that the wrapper already manages per generation.
extension ReloadableHandler: ExtendedConnectProvider {
    public var extendedConnectProtocols: [String] {
        shards.withCurrent { $0.current }.extendedConnectProtocols
    }
}
