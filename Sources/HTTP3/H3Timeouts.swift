import HTTPCore
import Synchronization

/// Time limits for an HTTP/3 connection and its request streams (#0102), the counterpart of
/// HTTP/1.1's `HTTP1Timeouts` (#0082). `nil` turns a limit off. Handler time is never limited.
///
/// | Limit | Runs while | When it passes |
/// |---|---|---|
/// | ``header`` | a request stream has not delivered its HEADERS, from the stream's arrival | RESET_STREAM `H3_REQUEST_REJECTED` |
/// | ``idle`` | the connection has no open request stream | GOAWAY, then CONNECTION_CLOSE `H3_NO_ERROR` |
/// | ``body`` | the handler waits for request body bytes; restarts on each chunk | `408` (or RESET_STREAM `H3_REQUEST_CANCELLED` once the response started) |
/// | ``send`` | one response send waits (for the connection's send budget, or for the peer to read: a slow reader, #0104) | RESET_STREAM `H3_REQUEST_CANCELLED` |
/// | ``unreadBody`` | the response is complete and the rest of the request body is read and discarded | STOP_SENDING `H3_NO_ERROR` |
/// | ``drain`` | after the final GOAWAY, requests below its ID finish | CONNECTION_CLOSE `H3_NO_ERROR` |
/// | ``goawayGrace`` | between a first GOAWAY with the largest stream ID and the final one (RFC 9114 §5.2) | the final GOAWAY |
/// | ``closeLinger`` | after the drain (or the drain timeout), until the peer closes | CONNECTION_CLOSE `H3_NO_ERROR` |
///
/// ``header`` is not renewed by progress, so a client trickling its HEADERS is cut off.
/// ``closeLinger`` gives the peer time to read the GOAWAY and the last responses before
/// CONNECTION_CLOSE discards what it has not acknowledged; a peer that closes first ends it
/// early.
public struct H3Timeouts: Sendable, Hashable {
    public var header: Duration?
    public var idle: Duration?
    public var body: Duration?
    public var unreadBody: Duration?
    public var send: Duration?
    /// `nil`: in-flight requests run until the server's drain deadline cancels the connection.
    public var drain: Duration?
    /// `nil`: one GOAWAY with the next unprocessed stream ID.
    public var goawayGrace: Duration?
    public var closeLinger: Duration?

    public static let defaultHeader = Duration.seconds(10)
    public static let defaultIdle = Duration.seconds(30)
    public static let defaultBody = Duration.seconds(30)
    public static let defaultUnreadBody = Duration.seconds(2)
    public static let defaultSend = Duration.seconds(30)
    public static let defaultCloseLinger = Duration.seconds(1)

    public init(
        header: Duration? = H3Timeouts.defaultHeader,
        idle: Duration? = H3Timeouts.defaultIdle,
        body: Duration? = H3Timeouts.defaultBody,
        unreadBody: Duration? = H3Timeouts.defaultUnreadBody,
        send: Duration? = H3Timeouts.defaultSend,
        drain: Duration? = nil,
        goawayGrace: Duration? = nil,
        closeLinger: Duration? = H3Timeouts.defaultCloseLinger
    ) {
        for value in [header, idle, body, unreadBody, send, drain, goawayGrace, closeLinger] {
            if let value { precondition(value > .zero, "H3Timeouts values must be positive") }
        }
        self.header = header
        self.idle = idle
        self.body = body
        self.unreadBody = unreadBody
        self.send = send
        self.drain = drain
        self.goawayGrace = goawayGrace
        self.closeLinger = closeLinger
    }

    /// No limits at all.
    public static let disabled = H3Timeouts(
        header: nil, idle: nil, body: nil, unreadBody: nil, send: nil, drain: nil, goawayGrace: nil, closeLinger: nil)

    /// The shortest per-stream limit, or `nil` when none is set (no deadline checker is needed).
    var streamTick: Duration? {
        [header, body, unreadBody, send].compactMap { $0 }.min()
    }
}


/// The per-stream deadlines that ``H3Timeouts`` imposes, for every request stream of one
/// connection, checked by one task per connection (#0188).
///
/// Each stream publishes its phase in its slot of this table: ``Phase/head`` (a fixed deadline
/// from the stream's arrival), ``Phase/body`` (a deadline only while the handler waits for body
/// bytes, renewed per wait), ``Phase/drain`` (a fixed deadline once the response is complete),
/// and a ``Phase/send`` deadline while a response send waits (any phase).
///
/// ``run()`` is the connection's deadline checker: it sleeps (``LoopTimer``) until the earliest
/// deadline, at most ``tick`` at a time so that a deadline armed meanwhile (never earlier than
/// `now + tick`) is not missed, and parks while no deadline is armed (the next one wakes it).
/// When a stream's deadline passed it marks the stream fired and cancels the stream's task.
/// The stream's tasks end; the stream then hands the timeout's I/O (a `408`, a reset) to a
/// task the checker started for it, which is not cancelled, and waits for it. A stream creates
/// no task and no timer registration of its own: in the common case it only takes this lock,
/// which belongs to its connection, when its phase changes.
final class H3StreamDeadlines: Sendable {
    enum Phase: Sendable, Hashable {
        case head
        case body
        case drain
        /// One response send waited longer than ``H3Timeouts/send`` (any phase).
        case send
    }

    /// A stream's deadline passed.
    struct Fired: Sendable {
        var phase: Phase
        var responseStarted: Bool
    }

    /// The timeout's I/O, which a fired stream hands to the checker's task for it.
    typealias TimeoutWork = @Sendable () async -> Void

    /// The task serving a stream, cancelled by the checker when the stream's deadline passed.
    /// Used only under the lock while the stream is registered, so the task is alive.
    private struct TaskHandle: @unchecked Sendable {
        let task: UnsafeCurrentTask
    }

    private struct Entry {
        var inUse = false
        var phase = Phase.head
        /// The head or drain deadline.
        var fixed: ContinuousClock.Instant?
        /// The body deadline while the handler waits for body bytes.
        var body: ContinuousClock.Instant?
        /// The deadline of the response send in progress.
        var send: ContinuousClock.Instant?
        var responseStarted = false
        var fired: Phase?
        var task: TaskHandle?
        /// The hand-off between a fired stream and the checker's task for it.
        var work: TimeoutWork?
        var streamWaiter: UnsafeContinuation<Void, Never>?
        var timeoutWaiter: UnsafeContinuation<TimeoutWork, Never>?
    }

    private struct State {
        var entries: [Entry] = []
        var free: [Int] = []
        /// The checker, parked while no deadline is armed.
        var parked: UnsafeContinuation<Void, Never>?
        /// A deadline was armed since the checker last looked.
        var wake = false
        var stopped = false
    }

    let timeouts: H3Timeouts
    let tick: Duration
    /// The connection's own counters (``H3ConnectionRecord/deadlineSleeps``).
    let record: H3ConnectionRecord?
    private let state = Mutex(State())

    /// A table for a connection, or `nil` when no per-stream limit is set (no checker needed).
    static func make(_ timeouts: H3Timeouts, record: H3ConnectionRecord? = nil) -> H3StreamDeadlines? {
        guard let tick = timeouts.streamTick else { return nil }
        return H3StreamDeadlines(timeouts: timeouts, tick: tick, record: record)
    }

    private init(timeouts: H3Timeouts, tick: Duration, record: H3ConnectionRecord?) {
        self.timeouts = timeouts
        self.tick = tick
        self.record = record
    }

    /// Takes the parked checker to resume (after the lock), or notes the new deadline for it.
    private static func wakeChecker(_ state: inout State) -> UnsafeContinuation<Void, Never>? {
        guard let parked = state.parked else {
            state.wake = true
            return nil
        }
        state.parked = nil
        return parked
    }

    // MARK: Stream side

    /// Registers a stream that arrived `now`, served by the calling task (which the checker
    /// cancels when a deadline passes). The stream must call ``finish(_:)`` before its task
    /// ends.
    func register(now: ContinuousClock.Instant = .now) -> H3StreamWatch {
        let deadline = timeouts.header.map { now.advanced(by: $0) }
        let task = withUnsafeCurrentTask { $0.map(TaskHandle.init) }
        let (slot, waiter) = state.withLock { state -> (Int, UnsafeContinuation<Void, Never>?) in
            let slot: Int
            if let reused = state.free.popLast() {
                slot = reused
            } else {
                slot = state.entries.count
                state.entries.append(Entry())
            }
            state.entries[slot].inUse = true
            state.entries[slot].fixed = deadline
            state.entries[slot].task = task
            return (slot, deadline == nil ? nil : Self.wakeChecker(&state))
        }
        waiter?.resume()
        return H3StreamWatch(deadlines: self, slot: slot)
    }

    func enterBody(_ slot: Int) {
        state.withLock { state in
            state.entries[slot].phase = .body
            state.entries[slot].fixed = nil
            state.entries[slot].body = nil
        }
    }

    func armBody(_ slot: Int) {
        guard let limit = timeouts.body else { return }
        let deadline = ContinuousClock.now.advanced(by: limit)
        let waiter = state.withLock { state -> UnsafeContinuation<Void, Never>? in
            guard state.entries[slot].phase == .body else { return nil }
            state.entries[slot].body = deadline
            return Self.wakeChecker(&state)
        }
        waiter?.resume()
    }

    func disarmBody(_ slot: Int) {
        guard timeouts.body != nil else { return }
        state.withLock { $0.entries[slot].body = nil }
    }

    func enterDrain(_ slot: Int) {
        let deadline = timeouts.unreadBody.map { ContinuousClock.now.advanced(by: $0) }
        let waiter = state.withLock { state -> UnsafeContinuation<Void, Never>? in
            state.entries[slot].phase = .drain
            state.entries[slot].fixed = deadline
            state.entries[slot].body = nil
            return deadline == nil ? nil : Self.wakeChecker(&state)
        }
        waiter?.resume()
    }

    func armSend(_ slot: Int) {
        guard let limit = timeouts.send else { return }
        let deadline = ContinuousClock.now.advanced(by: limit)
        let waiter = state.withLock { state -> UnsafeContinuation<Void, Never>? in
            state.entries[slot].send = deadline
            return Self.wakeChecker(&state)
        }
        waiter?.resume()
    }

    func disarmSend(_ slot: Int) {
        guard timeouts.send != nil else { return }
        state.withLock { $0.entries[slot].send = nil }
    }

    func markResponseStarted(_ slot: Int) {
        state.withLock { $0.entries[slot].responseStarted = true }
    }

    /// The stream's tasks ended. Returns `nil` and frees the slot when no deadline passed;
    /// otherwise the stream must ``handOff(_:work:)`` its timeout.
    func finish(_ slot: Int) -> Fired? {
        state.withLock { state -> Fired? in
            state.entries[slot].task = nil
            guard let phase = state.entries[slot].fired else {
                state.entries[slot] = Entry()
                state.free.append(slot)
                return nil
            }
            return Fired(phase: phase, responseStarted: state.entries[slot].responseStarted)
        }
    }

    /// Runs `work` in the checker's task for this fired stream (not cancelled, unlike the
    /// stream's), waits for it, and frees the slot.
    func handOff(_ slot: Int, work: @escaping TimeoutWork) async {
        await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
            let waiting = state.withLock { state -> UnsafeContinuation<TimeoutWork, Never>? in
                state.entries[slot].streamWaiter = continuation
                guard let waiting = state.entries[slot].timeoutWaiter else {
                    state.entries[slot].work = work
                    return nil
                }
                state.entries[slot].timeoutWaiter = nil
                return waiting
            }
            waiting?.resume(returning: work)
        }
        state.withLock { state in
            state.entries[slot] = Entry()
            state.free.append(slot)
        }
    }

    // MARK: Checker

    /// The connection's deadline checker: runs until cancelled (the connection ended), then
    /// waits for the timeouts it started.
    func run() async {
        await withDiscardingTaskGroup { group in
            var fired: [Int] = []
            // Deadlines were armed since the last look (or the checker was just woken).
            var armed = false
            while true {
                let now = ContinuousClock.now
                let earliest = state.withLock { state in
                    if state.wake { armed = true }
                    state.wake = false
                    return Self.check(&state, now: now, fired: &fired)
                }
                for slot in fired {
                    record?.timeoutTaskStarted()
                    group.addTask { await self.runTimeout(slot) }
                }
                fired.removeAll(keepingCapacity: true)
                do {
                    if let earliest {
                        record?.deadlineSleepStarted()
                        try await LoopTimer.sleep(for: Swift.min(now.duration(to: earliest), tick))
                    } else if armed {
                        // #0224: requests come and go faster than a park and a wake-up (a
                        // complete request is often served before this task runs): wait a tick,
                        // as with a deadline armed, and park only after a tick without any.
                        record?.deadlineSleepStarted()
                        try await LoopTimer.sleep(for: tick)
                    } else {
                        try await park()
                        armed = true
                        continue
                    }
                    armed = false
                } catch {
                    return
                }
            }
        }
    }

    /// Fires the streams whose deadline passed (cancelling their tasks) and returns the earliest
    /// deadline still armed.
    private static func check(_ state: inout State, now: ContinuousClock.Instant, fired: inout [Int]) -> ContinuousClock.Instant? {
        var earliest: ContinuousClock.Instant?
        for slot in state.entries.indices where state.entries[slot].inUse && state.entries[slot].fired == nil {
            let entry = state.entries[slot]
            var phase: Phase?
            var deadline = entry.phase == .body ? entry.body : entry.fixed
            if let send = entry.send {
                if send <= now {
                    phase = .send
                } else if deadline.map({ send < $0 }) ?? true {
                    deadline = send
                }
            }
            if phase == nil, let deadline, deadline <= now { phase = entry.phase }
            if let phase {
                state.entries[slot].fired = phase
                // The stream is registered, so its task is alive. Its cancellation handlers
                // never take this lock.
                state.entries[slot].task?.task.cancel()
                state.entries[slot].task = nil
                fired.append(slot)
            } else if let deadline, earliest.map({ deadline < $0 }) ?? true {
                earliest = deadline
            }
        }
        return earliest
    }

    /// Waits for the fired stream's tasks to end and runs the timeout it hands over.
    private func runTimeout(_ slot: Int) async {
        let work = await withUnsafeContinuation { (continuation: UnsafeContinuation<TimeoutWork, Never>) in
            let ready = state.withLock { state -> TimeoutWork? in
                guard let work = state.entries[slot].work else {
                    state.entries[slot].timeoutWaiter = continuation
                    return nil
                }
                state.entries[slot].work = nil
                return work
            }
            if let ready { continuation.resume(returning: ready) }
        }
        await work()
        let stream = state.withLock { state -> UnsafeContinuation<Void, Never>? in
            defer { state.entries[slot].streamWaiter = nil }
            return state.entries[slot].streamWaiter
        }
        stream?.resume()
    }

    /// Waits until a deadline is armed. Throws `CancellationError` when cancelled.
    private func park() async throws {
        await withTaskCancellationHandler {
            await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
                let now = state.withLock { state -> Bool in
                    if state.stopped || state.wake { return true }
                    state.parked = continuation
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let parked = state.withLock { state -> UnsafeContinuation<Void, Never>? in
                state.stopped = true
                defer { state.parked = nil }
                return state.parked
            }
            parked?.resume()
        }
        try Task.checkCancellation()
    }
}

/// One request stream's handle on its connection's ``H3StreamDeadlines`` (#0188).
struct H3StreamWatch: Sendable {
    let deadlines: H3StreamDeadlines
    let slot: Int

    /// The head arrived: from now on only the handler's waits for body bytes are limited.
    func enterBody() { deadlines.enterBody(slot) }
    /// The handler starts waiting for body bytes.
    func armBody() { deadlines.armBody(slot) }
    /// The handler's wait for body bytes ended.
    func disarmBody() { deadlines.disarmBody(slot) }
    /// The response is complete; the rest of the body is read and discarded until the
    /// ``H3Timeouts/unreadBody`` deadline.
    func enterDrain() { deadlines.enterDrain(slot) }
    /// A response send starts waiting.
    func armSend() { deadlines.armSend(slot) }
    /// The response send in progress completed or failed.
    func disarmSend() { deadlines.disarmSend(slot) }
    /// The response's first bytes are about to be sent.
    func markResponseStarted() { deadlines.markResponseStarted(slot) }
    /// The stream's tasks ended; non-`nil` when a deadline passed (see
    /// ``H3StreamDeadlines/finish(_:)``).
    func finish() -> H3StreamDeadlines.Fired? { deadlines.finish(slot) }
    /// Runs the timeout's I/O outside the stream's cancelled task and frees the slot.
    func handOff(_ work: @escaping H3StreamDeadlines.TimeoutWork) async { await deadlines.handOff(slot, work: work) }
}
