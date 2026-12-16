import HTTPCore
import Synchronization

/// Limits against hostile HTTP/3 clients (RFC 9114 §10, and the HTTP/2 DoS list in
/// `docs/HTTP2.md`, adapted to QUIC streams; #0104). `nil` turns a limit off.
///
/// | Limit | Counts | When it passes |
/// |---|---|---|
/// | ``maxAbortedRequestsPerWindow`` | request streams the peer resets (or STOP_SENDINGs) before the response is complete, or ends without a complete request (a rapid-reset analogue) | CONNECTION_CLOSE `H3_EXCESSIVE_LOAD` |
/// | ``maxIgnoredUniStreamsPerWindow`` | reserved and unknown unidirectional streams (each is refused with STOP_SENDING, but costs a stream) | CONNECTION_CLOSE `H3_EXCESSIVE_LOAD` |
/// | ``maxQPACKInstructionsPerWindow`` | instructions on the peer's QPACK encoder and decoder streams (with a table capacity of 0 the only legal encoder instruction is a no-op; with a dynamic table each insert counts) | CONNECTION_CLOSE `H3_EXCESSIVE_LOAD` |
/// | ``maxControlFramesPerWindow`` | frames on the peer's control stream after SETTINGS, unknown and reserved ones included | CONNECTION_CLOSE `H3_EXCESSIVE_LOAD` |
/// | ``maxUnknownRequestFramesPerWindow`` | reserved and unknown frames on request streams | CONNECTION_CLOSE `H3_EXCESSIVE_LOAD` |
/// | ``maxUnknownFrameLength`` | the declared length of one reserved or unknown frame, on any stream | CONNECTION_CLOSE `H3_EXCESSIVE_LOAD` |
/// | ``maxConnectionSendBuffer`` | response bytes inside sends that have not completed, across the connection | further sends wait (with ``H3Timeouts/send``, a slow reader's streams are reset with `H3_REQUEST_CANCELLED`) |
/// | ``maxIdleConnections`` | connections of one ``HTTP3`` value with no open request stream | checked when a connection opens (#0189): the longest-idle ones over the limit get GOAWAY, then CONNECTION_CLOSE `H3_NO_ERROR` |
///
/// The per-window counts use one fixed ``window`` per connection: a count starts at the first
/// event and resets once ``window`` has passed since then. Each count is checked under the
/// connection's lock, only when its event happens (never per DATA byte).
public struct H3AbuseLimits: Sendable, Hashable {
    public var window: Duration
    public var maxAbortedRequestsPerWindow: Int?
    public var maxIgnoredUniStreamsPerWindow: Int?
    public var maxQPACKInstructionsPerWindow: Int?
    public var maxControlFramesPerWindow: Int?
    public var maxUnknownRequestFramesPerWindow: Int?
    public var maxUnknownFrameLength: Int?
    public var maxConnectionSendBuffer: Int?
    public var maxIdleConnections: Int?

    public static let defaultWindow = Duration.seconds(10)

    public init(
        window: Duration = H3AbuseLimits.defaultWindow,
        maxAbortedRequestsPerWindow: Int? = 100,
        maxIgnoredUniStreamsPerWindow: Int? = 16,
        maxQPACKInstructionsPerWindow: Int? = 1000,
        maxControlFramesPerWindow: Int? = 1000,
        maxUnknownRequestFramesPerWindow: Int? = 1000,
        maxUnknownFrameLength: Int? = 16 * 1024,
        maxConnectionSendBuffer: Int? = 4 * 1024 * 1024,
        maxIdleConnections: Int? = 1000
    ) {
        precondition(window > .zero, "H3AbuseLimits.window must be positive")
        for limit in [maxAbortedRequestsPerWindow, maxIgnoredUniStreamsPerWindow, maxQPACKInstructionsPerWindow,
                      maxControlFramesPerWindow, maxUnknownRequestFramesPerWindow, maxUnknownFrameLength] {
            if let limit { precondition(limit >= 0, "H3AbuseLimits limits must not be negative") }
        }
        if let maxConnectionSendBuffer { precondition(maxConnectionSendBuffer > 0, "H3AbuseLimits.maxConnectionSendBuffer must be positive") }
        if let maxIdleConnections { precondition(maxIdleConnections >= 0, "H3AbuseLimits.maxIdleConnections must not be negative") }
        self.window = window
        self.maxAbortedRequestsPerWindow = maxAbortedRequestsPerWindow
        self.maxIgnoredUniStreamsPerWindow = maxIgnoredUniStreamsPerWindow
        self.maxQPACKInstructionsPerWindow = maxQPACKInstructionsPerWindow
        self.maxControlFramesPerWindow = maxControlFramesPerWindow
        self.maxUnknownRequestFramesPerWindow = maxUnknownRequestFramesPerWindow
        self.maxUnknownFrameLength = maxUnknownFrameLength
        self.maxConnectionSendBuffer = maxConnectionSendBuffer
        self.maxIdleConnections = maxIdleConnections
    }

    /// No limits at all.
    public static let disabled = H3AbuseLimits(
        maxAbortedRequestsPerWindow: nil, maxIgnoredUniStreamsPerWindow: nil, maxQPACKInstructionsPerWindow: nil,
        maxControlFramesPerWindow: nil, maxUnknownRequestFramesPerWindow: nil, maxUnknownFrameLength: nil,
        maxConnectionSendBuffer: nil, maxIdleConnections: nil)
}

/// What a hostile peer did too often (``H3Failure/excessiveLoad(_:)``).
public enum H3AbuseKind: Sendable, Hashable, CaseIterable {
    /// ``H3AbuseLimits/maxAbortedRequestsPerWindow``.
    case abortedRequests
    /// ``H3AbuseLimits/maxIgnoredUniStreamsPerWindow``.
    case ignoredUniStreams
    /// ``H3AbuseLimits/maxQPACKInstructionsPerWindow``.
    case qpackInstructions
    /// ``H3AbuseLimits/maxControlFramesPerWindow``.
    case controlFrames
    /// ``H3AbuseLimits/maxUnknownRequestFramesPerWindow``.
    case unknownRequestFrames
}

/// The per-connection counts behind ``H3AbuseLimits``. A value type with no I/O; the runner
/// keeps it under the connection's lock and passes the time in.
public struct H3AbuseMonitor: Sendable {
    struct Count: Sendable {
        var windowStart: ContinuousClock.Instant?
        var count = 0
    }

    public let limits: H3AbuseLimits
    var counts = [Count](repeating: Count(), count: H3AbuseKind.allCases.count)

    public init(limits: H3AbuseLimits) {
        self.limits = limits
    }

    func limit(_ kind: H3AbuseKind) -> Int? {
        switch kind {
        case .abortedRequests: limits.maxAbortedRequestsPerWindow
        case .ignoredUniStreams: limits.maxIgnoredUniStreamsPerWindow
        case .qpackInstructions: limits.maxQPACKInstructionsPerWindow
        case .controlFrames: limits.maxControlFramesPerWindow
        case .unknownRequestFrames: limits.maxUnknownRequestFramesPerWindow
        }
    }

    static func index(_ kind: H3AbuseKind) -> Int {
        switch kind {
        case .abortedRequests: 0
        case .ignoredUniStreams: 1
        case .qpackInstructions: 2
        case .controlFrames: 3
        case .unknownRequestFrames: 4
        }
    }

    /// Records `amount` events of `kind` at `now`. Returns `false` when the window's count is
    /// now over the limit.
    public mutating func record(_ kind: H3AbuseKind, amount: Int = 1, now: ContinuousClock.Instant) -> Bool {
        guard let limit = limit(kind), amount > 0 else { return true }
        let i = Self.index(kind)
        if let start = counts[i].windowStart, start.advanced(by: limits.window) > now {
            counts[i].count += amount
        } else {
            counts[i] = Count(windowStart: now, count: amount)
        }
        return counts[i].count <= limit
    }

    /// The count of `kind` in the current window (for tests).
    public func count(_ kind: H3AbuseKind) -> Int { counts[Self.index(kind)].count }
}

/// A connection-wide byte budget for response sends (``H3AbuseLimits/maxConnectionSendBuffer``):
/// a send takes `min(bytes, capacity)` before it starts and gives it back when it completes,
/// so sends stalled by a client that does not read hold at most `capacity` bytes in total, and
/// later sends on the connection wait. Cancelling a waiting task ends its wait with
/// `CancellationError`.
///
/// Waiting sends are served by RFC 9218 priority (#0107): lower urgency first; at equal
/// urgency non-incremental streams in stream order, then incremental ones first come, first
/// served (a stream's next send queues behind the others, so they take turns). Every
/// ``fairShareInterval``th grant goes to the oldest waiter, so lower priorities still move.
/// Sends without a priority count as the default (`u=3`). This only orders sends while the
/// budget is exhausted: QUIC's own packet scheduling belongs to Network.framework.
final class H3SendBudget: Sendable {
    struct Waiter {
        let id: UInt64
        let amount: Int
        let priority: H3StreamPriority?
        let continuation: UnsafeContinuation<Void, any Error>

        var schedulingKey: (UInt8, UInt8, UInt64) {
            priority?.schedulingKey ?? HTTPPriority.default.schedulingKey(streamID: UInt64.max)
        }
    }

    struct State {
        var available: Int
        var waiters: [Waiter] = []
        var nextID: UInt64 = 0
        var highWater = 0
        var priorityGrants = 0

        /// The waiter to serve next (index into ``waiters``).
        func next() -> Int? {
            guard !waiters.isEmpty else { return nil }
            // The oldest waiter's turn by fairness.
            if priorityGrants + 1 >= H3SendBudget.fairShareInterval { return 0 }
            var best = 0
            var bestKey = waiters[0].schedulingKey
            for index in 1..<waiters.count {
                let key = waiters[index].schedulingKey
                if key < bestKey {
                    best = index
                    bestKey = key
                }
            }
            return best
        }

        /// Serves waiter `index`: takes it out and counts the turn.
        mutating func grant(_ index: Int) -> Waiter {
            priorityGrants = index == 0 ? 0 : priorityGrants + 1
            available -= waiters[index].amount
            return waiters.remove(at: index)
        }
    }

    /// One grant in this many goes to the oldest waiter, whatever its priority.
    static let fairShareInterval = 16

    let capacity: Int
    private let state: Mutex<State>

    init(capacity: Int) {
        self.capacity = capacity
        state = Mutex(State(available: capacity))
    }

    /// The most bytes held at once so far.
    var highWater: Int { state.withLock { $0.highWater } }
    /// Bytes held now.
    var inUse: Int { state.withLock { capacity - $0.available } }
    /// Sends waiting for budget now.
    var waiting: Int { state.withLock { $0.waiters.count } }

    /// Takes `min(bytes, capacity)` (returned) once it is available.
    func acquire(_ bytes: Int, priority: H3StreamPriority? = nil) async throws -> Int {
        let amount = Swift.min(bytes, capacity)
        guard amount > 0 else { return 0 }
        let id: UInt64? = state.withLock { state in
            if state.waiters.isEmpty && state.available >= amount {
                state.available -= amount
                state.highWater = Swift.max(state.highWater, capacity - state.available)
                return nil
            }
            defer { state.nextID &+= 1 }
            return state.nextID
        }
        guard let id else { return amount }
        try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<Void, any Error>) in
                let immediate: (any Error)?? = state.withLock { state in
                    if Task.isCancelled { return .some(CancellationError()) }
                    if state.waiters.isEmpty && state.available >= amount {
                        state.available -= amount
                        state.highWater = Swift.max(state.highWater, capacity - state.available)
                        return .some(nil)
                    }
                    state.waiters.append(Waiter(id: id, amount: amount, priority: priority, continuation: continuation))
                    return nil
                }
                switch immediate {
                case .some(.some(let error)): continuation.resume(throwing: error)
                case .some(.none): continuation.resume()
                case .none: break
                }
            }
        } onCancel: {
            let removed = state.withLock { state -> Waiter? in
                guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return state.waiters.remove(at: index)
            }
            removed?.continuation.resume(throwing: CancellationError())
            // A waiter at the head that left may unblock the ones behind it.
            if removed != nil { release(0) }
        }
        return amount
    }

    /// Gives back what ``acquire(_:)`` returned.
    func release(_ amount: Int) {
        let ready = state.withLock { state -> [Waiter] in
            state.available += amount
            var ready: [Waiter] = []
            while let index = state.next(), state.waiters[index].amount <= state.available {
                ready.append(state.grant(index))
            }
            if !ready.isEmpty { state.highWater = Swift.max(state.highWater, capacity - state.available) }
            return ready
        }
        for waiter in ready { waiter.continuation.resume() }
    }
}

/// One connection's own accounting (#0189): whether and since when it is idle, and the debug
/// counters of what it has alive. Only that connection's tasks write it; ``H3ConnectionTracker``
/// reads it when a connection opens over the idle limit, and when tests ask for totals. Nothing
/// here is shared with another connection, so a request touches no server-wide state.
final class H3ConnectionRecord: Sendable {
    /// ``Libc/uptimeNanoseconds()`` when the connection last became idle; 0 while a request
    /// stream is open.
    let idleSince = Atomic<UInt64>(0)
    /// Set once the tracker has told this connection to shut down for being idle too long.
    let evicted = Atomic<Bool>(false)
    /// Set when the connection ended on another thread than the one whose shard registered it
    /// (#0207): the record stays in that shard's table, skipped, until the shard compacts.
    let closed = Atomic<Bool>(false)
    let evict: ShutdownSignal
    /// The tracker shard this connection is registered in.
    let shard: Int

    let requestStreams = Atomic<Int>(0)
    let handlers = Atomic<Int>(0)
    let bodyChannels = Atomic<Int>(0)
    let dynamicInserts = Atomic<Int>(0)
    let dynamicSections = Atomic<Int>(0)
    /// Sleeps of the connection's per-stream deadline checker (#0188): one per wake, however
    /// many streams are open.
    let deadlineSleeps = Atomic<Int>(0)
    /// Tasks the deadline checker started for streams whose deadline passed.
    let timeoutTasks = Atomic<Int>(0)

    init(evict: ShutdownSignal, shard: Int) {
        self.evict = evict
        self.shard = shard
    }

    /// The connection has no open request stream (called under the connection's own lock).
    func becameIdle() {
        idleSince.store(max(1, Libc.uptimeNanoseconds()), ordering: .relaxed)
    }

    /// The connection has an open request stream again.
    func becameBusy() {
        idleSince.store(0, ordering: .relaxed)
    }

    func requestStreamStarted() { requestStreams.add(1, ordering: .relaxed) }
    func requestStreamEnded() { requestStreams.subtract(1, ordering: .relaxed) }
    func qpackInserted(_ count: Int) { dynamicInserts.add(count, ordering: .relaxed) }
    func qpackDynamicSectionDecoded() { dynamicSections.add(1, ordering: .relaxed) }
    func handlerStarted() { handlers.add(1, ordering: .relaxed) }
    func handlerEnded() { handlers.subtract(1, ordering: .relaxed) }
    func bodyChannelCreated() { bodyChannels.add(1, ordering: .relaxed) }
    func bodyChannelReleased() { bodyChannels.subtract(1, ordering: .relaxed) }
    func deadlineSleepStarted() { deadlineSleeps.add(1, ordering: .relaxed) }
    func timeoutTaskStarted() { timeoutTasks.add(1, ordering: .relaxed) }
}

/// Per-``HTTP3`` connection accounting: the idle-connection limit
/// (``H3AbuseLimits/maxIdleConnections``) and debug counters of what is alive, which tests use
/// to check that cancelled requests leave no task or stream behind (#0104).
///
/// ## No server-wide state per request or per connection (#0189, #0207)
///
/// Each connection keeps its idle-since instant and its counters in its own
/// ``H3ConnectionRecord``; a request touches only that. The tracker is a registry of the live
/// connections with one shard per thread (``ThreadIndex``: the ngtcp2 engine or event loop
/// that owns the connection by its worker index, other threads such as Network.framework's by
/// an index of their own). A connection registers in its opening thread's shard, and a shard is
/// written only by its own thread:
///
/// - Opening inserts the record into the own shard's table and adds to the shard's `opened`.
/// - Closing on the same thread (always, on an engine or loop) removes it there. Closing on
///   another thread (Network.framework's pool) flags the record `closed` and counts the close,
///   and the ended connection's cumulative counters, in the closing thread's own shard; the
///   owning shard drops flagged records when its table has doubled since it last compacted.
/// - ``liveConnections`` is the sum of every shard's `opened` minus `closed`.
///
/// The idle limit is enforced by a sweep, merged over the shards (O(shards)), when a connection
/// opens while more connections are live than ``H3AbuseLimits/maxIdleConnections``: the
/// longest-idle connections over the limit are told to shut down (GOAWAY, then
/// `H3_NO_ERROR`). An open does not read the other shards: each shard re-reads their counts at
/// most once per ``idleCheckInterval`` and adds its own live count to that, and sweeps at most
/// once per interval. So the limit can be passed for up to one interval (50 ms) per shard
/// before a sweep notices; a connection that goes idle later is counted at the next sweep, and
/// its QUIC idle timeout closes it meanwhile. The counters read here are the sums over the live
/// connections (and, for the cumulative QPACK counts, the ended ones), computed when read.
public final class H3ConnectionTracker: Sendable {
    struct ShardState {
        var connections: [ObjectIdentifier: H3ConnectionRecord] = [:]
        /// Compact (drop records flagged `closed`) when the table reaches this size.
        var compactAt = 16
        /// Cumulative counts of the connections that ended on this shard's thread.
        var endedDynamicInserts = 0
        var endedDynamicSections = 0
        var evicted = 0
        var sendBufferHighWater = 0
        /// Idle-limit bookkeeping, this shard's own (``Libc/uptimeNanoseconds()``).
        var lastRefresh: UInt64 = 0
        var lastSweep: UInt64 = 0
        /// The other shards' live connections at `lastRefresh`.
        var othersLive = 0
    }

    final class Shard: Sendable {
        /// Taken by the shard's own thread per open (and per close on that thread), and by
        /// sweeps and statistics, one shard at a time.
        let state = Mutex(ShardState())
        /// Connections registered in this shard. Written only by the shard's thread.
        let opened = Atomic<Int>(0)
        /// Connections that ended on this shard's thread (wherever they opened). Written only
        /// by the shard's thread.
        let closed = Atomic<Int>(0)
        // Keeps the next shard (written by another thread) off this one's cache lines.
        private let padding: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                              UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

        var live: Int { opened.load(ordering: .relaxed) &- closed.load(ordering: .relaxed) }
    }

    /// Shards: one per ``ThreadIndex``.
    static let shardCount = ThreadIndex.capacity
    /// The default least time between two reads of the other shards, and between two sweeps,
    /// per shard.
    static let sweepInterval: UInt64 = 50_000_000

    let shards: [Shard] = (0..<H3ConnectionTracker.shardCount).map { _ in Shard() }
    /// Nanoseconds between a shard's reads of the other shards' counts, and between its sweeps.
    let idleCheckInterval: UInt64

    public init() {
        idleCheckInterval = Self.sweepInterval
    }

    /// Tests use 0: every open re-reads the counts, so the limit is exact.
    package init(idleCheckInterval: UInt64) {
        self.idleCheckInterval = idleCheckInterval
    }

    private func sum(_ value: (H3ConnectionRecord) -> Int, ended: (ShardState) -> Int = { _ in 0 }) -> Int {
        shards.reduce(0) { total, shard in
            total + shard.state.withLock { state in
                state.connections.values.reduce(ended(state)) { total, record in
                    record.closed.load(ordering: .acquiring) ? total : total + value(record)
                }
            }
        }
    }

    /// Connections being served.
    public var liveConnections: Int { shards.reduce(0) { $0 + $1.live } }
    /// Request stream tasks running (admitted or rejected, until the stream is closed).
    public var liveRequestStreams: Int { sum { $0.requestStreams.load(ordering: .relaxed) } }
    /// Handler calls in progress (a `.stream` body writer counts until it returns).
    public var liveHandlers: Int { sum { $0.handlers.load(ordering: .relaxed) } }
    /// Request body channels alive (each holds the body queue and its waiters).
    public var liveBodyChannels: Int { sum { $0.bodyChannels.load(ordering: .relaxed) } }
    /// QPACK dynamic table entries the peers' encoder streams inserted, over all connections
    /// (#0106).
    public var qpackDynamicInserts: Int {
        sum({ $0.dynamicInserts.load(ordering: .relaxed) }, ended: { $0.endedDynamicInserts })
    }
    /// Request field sections with a non-zero Required Insert Count (that is, referencing the
    /// QPACK dynamic table), over all connections (#0106).
    public var qpackDynamicSections: Int {
        sum({ $0.dynamicSections.load(ordering: .relaxed) }, ended: { $0.endedDynamicSections })
    }
    /// Timer sleeps of the live connections' per-stream deadline checkers (#0188).
    var deadlineSleeps: Int { sum { $0.deadlineSleeps.load(ordering: .relaxed) } }
    /// Tasks the live connections' deadline checkers started for timed-out streams (#0188).
    var timeoutTasks: Int { sum { $0.timeoutTasks.load(ordering: .relaxed) } }
    /// Connections with no open request stream.
    public var idleConnections: Int {
        sum { $0.idleSince.load(ordering: .relaxed) != 0 && !$0.evicted.load(ordering: .relaxed) ? 1 : 0 }
    }
    /// Connections shut down because there were more than ``H3AbuseLimits/maxIdleConnections``.
    public var evictedConnections: Int { shards.reduce(0) { $0 + $1.state.withLock { $0.evicted } } }
    /// The most response bytes any ended connection held in stalled sends at once
    /// (``H3AbuseLimits/maxConnectionSendBuffer``).
    public var sendBufferHighWater: Int {
        shards.reduce(0) { Swift.max($0, $1.state.withLock { $0.sendBufferHighWater }) }
    }

    // MARK: Runner side

    /// Registers a new connection (idle, since it has no request stream yet) in the calling
    /// thread's shard and, when more connections are live than `idleLimit`, sweeps for idle
    /// ones over the limit.
    func connectionStarted(evict: ShutdownSignal, idleLimit: Int?) -> H3ConnectionRecord {
        let record = H3ConnectionRecord(evict: evict, shard: Self.shardIndex(for: evict))
        record.becameIdle()
        let shard = shards[record.shard]
        let interval = idleCheckInterval
        let sweepDue = shard.state.withLock { state -> Bool in
            state.connections[ObjectIdentifier(record)] = record
            if state.connections.count >= state.compactAt { Self.compact(&state) }
            shard.opened.wrappingAdd(1, ordering: .relaxed)
            guard let idleLimit else { return false }
            let now = Libc.uptimeNanoseconds()
            let own = shard.live
            if state.lastRefresh == 0 || now &- state.lastRefresh >= interval {
                state.lastRefresh = now
                state.othersLive = liveConnections &- own
            }
            guard state.othersLive &+ own > idleLimit,
                  state.lastSweep == 0 || now &- state.lastSweep >= interval else { return false }
            state.lastSweep = now
            return true
        }
        if sweepDue, let idleLimit { sweep(limit: idleLimit) }
        return record
    }

    func connectionEnded(_ record: H3ConnectionRecord, sendBufferHighWater: Int) {
        let here = ThreadIndex.current
        if let here, here != record.shard {
            // Opened on another thread's shard: leave its table to its own thread.
            record.closed.store(true, ordering: .releasing)
            let shard = shards[here]
            shard.state.withLock { state in Self.addEnded(record, sendBufferHighWater, to: &state) }
            shard.closed.wrappingAdd(1, ordering: .relaxed)
            return
        }
        // Its own shard (or, with no thread index, the shard it registered in).
        let shard = shards[record.shard]
        shard.state.withLock { state in
            state.connections.removeValue(forKey: ObjectIdentifier(record))
            Self.addEnded(record, sendBufferHighWater, to: &state)
        }
        shard.closed.wrappingAdd(1, ordering: .relaxed)
    }

    private static func addEnded(_ record: H3ConnectionRecord, _ sendBufferHighWater: Int, to state: inout ShardState) {
        state.endedDynamicInserts += record.dynamicInserts.load(ordering: .relaxed)
        state.endedDynamicSections += record.dynamicSections.load(ordering: .relaxed)
        state.sendBufferHighWater = Swift.max(state.sendBufferHighWater, sendBufferHighWater)
    }

    /// Drops the records of connections that ended on another thread; amortized O(1) per open.
    private static func compact(_ state: inout ShardState) {
        state.connections = state.connections.filter { !$0.value.closed.load(ordering: .acquiring) }
        state.compactAt = Swift.max(16, state.connections.count * 2)
    }

    /// The shard for a connection opening on the calling thread: its own (``ThreadIndex``),
    /// else (more threads than indices) one picked by the address of the connection's own
    /// `object`.
    static func shardIndex(for object: AnyObject) -> Int {
        if let index = ThreadIndex.current { return index }
        let address = UInt(bitPattern: ObjectIdentifier(object))
        return Int(truncatingIfNeeded: ((address >> 4) ^ (address >> 12)) % UInt(shardCount))
    }

    /// Tells the longest-idle connections over `limit` to shut down, merging every shard's
    /// table one lock at a time. Runs at most once per ``idleCheckInterval`` per shard, only
    /// while the limit is passed.
    func sweep(limit: Int) {
        var idle: [(since: UInt64, record: H3ConnectionRecord)] = []
        for shard in shards {
            shard.state.withLock { state in
                for record in state.connections.values where !record.closed.load(ordering: .acquiring) {
                    let since = record.idleSince.load(ordering: .relaxed)
                    if since != 0 && !record.evicted.load(ordering: .relaxed) { idle.append((since, record)) }
                }
            }
        }
        guard idle.count > limit else { return }
        idle.sort { $0.since < $1.since }
        for (_, record) in idle.prefix(idle.count - limit)
        where !record.evicted.exchange(true, ordering: .relaxed) {
            shards[record.shard].state.withLock { $0.evicted += 1 }
            record.evict.trigger()
        }
    }
}
