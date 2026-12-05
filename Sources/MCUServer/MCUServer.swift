/// Limits for ``MCUServer``. Each connection slot permanently holds a receive buffer of
/// ``maxHeadBytes`` and an index of ``maxHeaderCount`` fields.
public struct MCUServerConfiguration: Sendable, Hashable {
    /// Connections served at once. More wait in the network stack's backlog.
    public var maxConnections = 4
    /// Most bytes in a request head. More get `431`, or `414` if the URL alone is too long.
    public var maxHeadBytes = 2048
    /// Most header fields in a request. More get `431`.
    public var maxHeaderCount = 32
    /// How long a connection may sit between requests.
    public var idleTimeoutMilliseconds: UInt64 = 5_000
    /// How long a client may take to send a whole request head.
    public var headTimeoutMilliseconds: UInt64 = 5_000
    /// How long a client may go without accepting any response bytes.
    public var sendTimeoutMilliseconds: UInt64 = 10_000
    /// How long to wait for the client to close after the last response, so that unread request
    /// bytes do not reset the connection before the client has read the response.
    public var lingerTimeoutMilliseconds: UInt64 = 1_000

    public init() {}
}

/// A small HTTP/1.1 server for microcontrollers: one thread, a fixed number of connections, no
/// `async`, Foundation or files. It builds for Embedded Swift and for the Mac.
///
/// ```swift
/// var server = MCUServer(network: try POSIXNetwork(port: 8080)) { request in
///     request.isPath("/") ? .html(page) : MCUResponse(status: .notFound)
/// }
/// server.run()
/// ```
///
/// The handler runs on the server's thread, so while it runs no other connection makes progress.
///
/// Parsing and connection rules are the same ``HTTP1Parser`` and ``HTTP1Connection`` the full
/// server uses. Request bodies are never read: the handler still sees the request, and the
/// connection closes after the response. There is no TLS.
///
/// When every slot is taken and another client is waiting, the connection that has been idle
/// longest is closed to make room, since browsers hold idle connections open.
public struct MCUServer<Network: MCUNetwork & ~Copyable>: ~Copyable {
    public typealias Handler = (MCURequest) -> MCUResponse

    public var network: Network
    let configuration: MCUServerConfiguration
    let handler: Handler
    var slots: [MCUSlot]
    var interests: [MCUInterest] = []
    /// A client is waiting but no slot could be freed; don't watch the listener, which would
    /// report it again at once.
    var isFull = false

    /// How long a connection that has sent nothing is safe from being closed to make room.
    static var newConnectionGraceMilliseconds: UInt64 { 1_000 }
    static var fullRetryMilliseconds: UInt64 { 100 }

    public init(network: consuming Network, configuration: MCUServerConfiguration = MCUServerConfiguration(),
                handler: @escaping Handler) {
        precondition(configuration.maxConnections > 0, "maxConnections must be positive")
        precondition(configuration.maxHeadBytes > 1, "maxHeadBytes must be more than 1")
        self.network = network
        self.configuration = configuration
        self.handler = handler
        slots = []
        slots.reserveCapacity(configuration.maxConnections)
        for _ in 0..<configuration.maxConnections { slots.append(MCUSlot(configuration)) }
        interests.reserveCapacity(configuration.maxConnections)
    }

    /// Open connections.
    public var connectionCount: Int {
        var count = 0
        for i in slots.indices where slots[i].phase != .free { count += 1 }
        return count
    }

    /// Serves forever.
    public mutating func run() -> Never {
        while true { poll(timeoutMilliseconds: 1_000) }
    }

    /// Waits up to `timeoutMilliseconds` for something to do, then does what is possible without
    /// blocking. For callers with other work to do on the same thread.
    public mutating func poll(timeoutMilliseconds: Int32) {
        var now = network.nowMilliseconds()
        var timeout = UInt64(Swift.max(timeoutMilliseconds, 0))
        if isFull { timeout = Swift.min(timeout, Self.fullRetryMilliseconds) }
        interests.removeAll(keepingCapacity: true)
        for i in slots.indices where slots[i].phase != .free {
            interests.append(MCUInterest(socket: slots[i].socket, wantsWrite: slots[i].phase == .sending))
            let remaining = slots[i].deadline > now ? slots[i].deadline - now : 0
            timeout = Swift.min(timeout, slots[i].hasBufferedRequest ? 0 : remaining)
        }
        var connectionWaiting = network.wait(for: interests, acceptingConnections: !isFull,
                                             timeoutMilliseconds: Int32(timeout))
        if isFull {
            // The client that could not be served may have given up: ask again.
            connectionWaiting = network.wait(for: [], acceptingConnections: true, timeoutMilliseconds: 0)
            isFull = false
        }

        now = network.nowMilliseconds()
        for i in slots.indices where slots[i].phase != .free {
            slots[i].advance(&network, configuration, handler, now: now)
        }
        if connectionWaiting { acceptConnections(now: now) }
    }

    /// Accepts waiting connections into the free slots. Called only when one is waiting, so if
    /// there is no free slot, one idle connection is closed for it; any others that are waiting
    /// are reported again by the next `wait`.
    mutating func acceptConnections(now: UInt64) {
        if !slots.contains(where: { $0.phase == .free }) {
            guard let idle = evictableSlot(now: now) else {
                isFull = true
                return
            }
            slots[idle].close(&network)
        }
        for i in slots.indices where slots[i].phase == .free {
            guard let socket = network.accept() else { return }
            slots[i].open(socket, configuration, now: now)
        }
    }

    /// The slot whose connection has waited longest with no request in progress.
    func evictableSlot(now: UInt64) -> Int? {
        var best: Int?
        for i in slots.indices where slots[i].isEvictable(now: now, grace: Self.newConnectionGraceMilliseconds) {
            if let current = best, slots[current].idleSince <= slots[i].idleSince { continue }
            best = i
        }
        return best
    }
}
