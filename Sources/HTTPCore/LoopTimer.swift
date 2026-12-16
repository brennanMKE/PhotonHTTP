import Dispatch   // DispatchSemaphore only: the timer shards' wake-up (#0208)
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A drop-in for `Task.sleep` for per-connection and per-stream timeouts, sharded by owner so
/// that no sleep touches state another connection touches (#0187, docs/PRIORITY.md).
///
/// - **On an event loop's thread** (a task that runs on its socket's loop, ``LoopTimers``
///   installed): the sleep goes into that loop's timer wheel, which only that thread touches.
///   No lock, no atomic shared with another connection, no wake-up: the loop checks the wheel in
///   its `kevent`/`epoll_wait` timeout, like nginx's per-worker timers.
/// - **Anywhere else** (Network.framework's queues, the global pool): the sleep goes into its
///   connection's ``ConnectionTimers`` (bound by ``withConnectionTimers(_:)``): the connection's
///   own list and lock, and its own deadline word, which one of N ``TimerShard`` threads reads
///   (#0208). The connection registers with the shard once, not per sleep. A sleep outside any
///   connection gets a ``ConnectionTimers`` of its own.
///
/// Like `SharedTimer` before it (#0169), a cancelled sleep resumes at once and its entry is
/// removed, so a closed connection holds no timer memory (off the loops, the connection's own
/// record is dropped by its shard within ``TimerShard/reapInterval``). Loop deadlines fire at
/// most one tick (``granularity``) late, so nearby deadlines coalesce into one wake.
public enum LoopTimer {
    /// How late a deadline may fire.
    public static let granularity: Duration = .nanoseconds(Int64(1) << TimerWheel.tickShift)

    /// Suspends for `duration`. Throws `CancellationError` when the task is cancelled, at once.
    public static func sleep(for duration: Duration) async throws {
        try await sleep(nanoseconds: TimerClock.nanoseconds(duration))
    }

    /// Suspends until `instant`. Throws `CancellationError` when the task is cancelled, at once.
    public static func sleep(until instant: ContinuousClock.Instant) async throws {
        try await sleep(for: ContinuousClock.now.duration(to: instant))
    }

    private static func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        guard nanoseconds > 0 else { return }
        let now = TimerClock.now()
        let node = TimerNode(deadline: now &+ nanoseconds)
        if let wheel = LoopTimers.current {
            // The loop's own wheel: only this thread touches it. A cancel from another thread
            // only flips the node's state and resumes the task; the entry is unlinked below,
            // back on this thread (the task resumes on its loop).
            let elapsed = await withTaskCancellationHandler {
                await withUnsafeContinuation { continuation in
                    node.continuation = continuation
                    guard node.arm() else { return continuation.resume(returning: false) }
                    wheel.insert(node, now: now)
                }
            } onCancel: {
                node.cancel()
            }
            if !elapsed {
                if node.isLinked, LoopTimers.current === wheel { wheel.remove(node) }
                throw CancellationError()
            }
        } else if let timers = ConnectionTimers.current {
            // The connection's own timers (#0208): no lock or word another connection touches.
            if !(await timers.sleep(node)) { throw CancellationError() }
        } else {
            // No connection bound: a connection of its own for this one sleep.
            let hash = withUnsafeCurrentTask { $0?.hashValue } ?? 0
            let timers = ConnectionTimers(shard: .shard(for: hash), closed: true)
            if !(await timers.sleep(node)) { throw CancellationError() }
        }
    }

    /// Runs `body` with its own ``ConnectionTimers`` for the sleeps of its task tree (#0208):
    /// a connection's sleeps off the event loops then touch only that connection's state. On an
    /// event loop's thread it just runs `body` (the loop's wheel serves those sleeps). Servers
    /// call it once per connection.
    public static func withConnectionTimers(_ body: () async -> Void) async {
        if LoopTimers.current != nil { return await body() }
        let hash = withUnsafeCurrentTask { $0?.hashValue } ?? 0
        let timers = ConnectionTimers(shard: .shard(for: hash))
        await ConnectionTimers.$current.withValue(timers) { await body() }
        timers.close()
    }
}

/// Monotonic nanoseconds.
package enum TimerClock {
    @inline(__always)
    package static func now() -> UInt64 {
        var spec = timespec()
        clock_gettime(CLOCK_MONOTONIC, &spec)
        return UInt64(spec.tv_sec) &* 1_000_000_000 &+ UInt64(spec.tv_nsec)
    }

    package static func nanoseconds(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0, attoseconds >= 0 || seconds > 0 else { return 0 }
        let total = Double(seconds) * 1e9 + Double(attoseconds) / 1e9
        return total >= 1.8e19 ? UInt64.max / 4 : UInt64(Swift.max(total, 0))
    }
}

/// One pending sleep. `state` is the only field touched by more than one thread, and only by
/// the sleeping task, its canceller and its wheel's owner (or its connection's shard thread):
/// one connection's own state.
package final class TimerNode: @unchecked Sendable {
    // @unchecked: the links and `slot` belong to the wheel's owner (its loop thread, or its
    // connection's lock off the loops, #0208); `continuation` is written before `arm()` and read after a successful
    // transition out of `armed`.
    let deadline: UInt64
    var continuation: UnsafeContinuation<Bool, Never>?
    var next: TimerNode?
    var previous: TimerNode?
    var slot: Int32 = -1
    private let state = Atomic<UInt8>(State.initial)

    private enum State {
        static let initial: UInt8 = 0, armed: UInt8 = 1, fired: UInt8 = 2, cancelled: UInt8 = 3
    }

    init(deadline: UInt64) {
        self.deadline = deadline
    }

    var isLinked: Bool { slot >= 0 }

    /// The continuation is set: arms the node. False when it was cancelled first.
    func arm() -> Bool {
        state.compareExchange(expected: State.initial, desired: State.armed, ordering: .acquiringAndReleasing).exchanged
    }

    /// The deadline passed: resumes the sleep with `true`, unless it was cancelled.
    func fire() {
        guard state.compareExchange(expected: State.armed, desired: State.fired, ordering: .acquiringAndReleasing).exchanged
        else { return }
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: true)
    }

    /// Cancels the sleep from any thread: resumes it with `false` if it was armed and has not
    /// fired.
    func cancel() {
        takeForCancel()?.resume(returning: false)
    }

    /// Marks the sleep cancelled. Returns the continuation to resume with `false` when it was
    /// armed and had not fired.
    func takeForCancel() -> UnsafeContinuation<Bool, Never>? {
        guard state.exchange(State.cancelled, ordering: .acquiringAndReleasing) == State.armed else { return nil }
        let continuation = self.continuation
        self.continuation = nil
        return continuation
    }
}

/// A hashed timing wheel (O(1) insert and remove) with ``tickShift``-sized ticks. Not
/// thread-safe: one owner (a loop thread, or a shard's lock) uses it.
///
/// A node goes in the slot of its deadline's tick (or the current tick, if that has passed) and
/// fires when the owner's ``expire(now:into:)`` reaches that slot after its deadline. Deadlines
/// beyond one turn of the wheel stay in their slot and are looked at once per turn.
package final class TimerWheel {
    /// 2^21 ns, about 2.1 ms per tick.
    package static let tickShift: UInt64 = 21
    static let slotCount = 1024
    private static let slotMask = UInt64(slotCount - 1)

    private var heads = [TimerNode?](repeating: nil, count: TimerWheel.slotCount)
    /// One bit per non-empty slot.
    private var occupied = [UInt64](repeating: 0, count: TimerWheel.slotCount / 64)
    /// The tick the wheel has expired up to (its slot is looked at again next time).
    private var cursor: UInt64 = 0
    /// Pending nodes.
    package private(set) var count = 0
    /// No node can be due before this (monotonic ns); `.max` when empty.
    package private(set) var nextCheck = UInt64.max

    package init() {}

    package func insert(_ node: TimerNode, now: UInt64) {
        if count == 0 { cursor = now >> Self.tickShift }
        let tick = Swift.max(node.deadline >> Self.tickShift, cursor)
        let slot = Int(tick & Self.slotMask)
        node.slot = Int32(slot)
        node.previous = nil
        node.next = heads[slot]
        heads[slot]?.previous = node
        heads[slot] = node
        occupied[slot >> 6] |= 1 << UInt64(slot & 63)
        count += 1
        nextCheck = Swift.min(nextCheck, (tick &+ 1) << Self.tickShift)
    }

    package func remove(_ node: TimerNode) {
        guard node.slot >= 0 else { return }
        let slot = Int(node.slot)
        if let previous = node.previous {
            previous.next = node.next
        } else {
            heads[slot] = node.next
            if node.next == nil { occupied[slot >> 6] &= ~(1 << UInt64(slot & 63)) }
        }
        node.next?.previous = node.previous
        node.next = nil
        node.previous = nil
        node.slot = -1
        count -= 1
        if count == 0 { nextCheck = .max }
    }

    /// Unlinks every node due at `now` and appends it to `due` (the caller fires them, after
    /// it has let go of the wheel). Recomputes ``nextCheck``.
    package func expire(now: UInt64, into due: inout [TimerNode]) {
        guard count > 0 else { nextCheck = .max; return }
        let nowTick = now >> Self.tickShift
        if nowTick >= cursor {
            let span = Swift.min(nowTick &- cursor, UInt64(Self.slotCount - 1))
            var tick = nowTick &- span
            while true {
                expireSlot(Int(tick & Self.slotMask), now: now, into: &due)
                if tick == nowTick { break }
                tick &+= 1
            }
            cursor = nowTick
        }
        nextCheck = count == 0 ? .max : nextOccupiedTickEnd()
    }

    private func expireSlot(_ slot: Int, now: UInt64, into due: inout [TimerNode]) {
        var node = heads[slot]
        while let current = node {
            node = current.next
            if current.deadline <= now {
                remove(current)
                due.append(current)
            }
        }
    }

    /// The end of the first tick, from the cursor on, whose slot holds a node.
    private func nextOccupiedTickEnd() -> UInt64 {
        let start = Int(cursor & Self.slotMask)
        let words = occupied.count
        var distance = 0
        var word = start >> 6
        var bits = occupied[word] & (~0 << UInt64(start & 63))
        distance = -(start & 63)
        for _ in 0...words {
            if bits != 0 {
                let offset = distance + bits.trailingZeroBitCount
                return (cursor &+ UInt64(offset) &+ 1) << Self.tickShift
            }
            distance += 64
            word = (word + 1) % words
            bits = occupied[word]
        }
        return (cursor &+ 1) << Self.tickShift   // unreachable while count > 0
    }
}

/// The timer wheel of an event loop thread (#0187): installed by the loop at start, used by
/// ``LoopTimer`` sleeps that run on that thread, and checked by the loop in its wait timeout.
/// Every method must be called on the loop's thread.
package final class LoopTimers: @unchecked Sendable {
    // @unchecked: thread-confined to the loop that installed it.
    private let wheel = TimerWheel()
    private var due: [TimerNode] = []

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, nil) == 0, "pthread_key_create failed")
        return key
    }()

    package init() {
        due.reserveCapacity(64)
    }

    /// The calling thread's wheel, or `nil` when it is not an event loop thread.
    @inline(__always)
    package static var current: LoopTimers? {
        guard let raw = pthread_getspecific(key) else { return nil }
        return Unmanaged<LoopTimers>.fromOpaque(raw).takeUnretainedValue()
    }

    /// Makes `self` the calling thread's wheel for the rest of the thread's life.
    package func install() {
        pthread_setspecific(Self.key, Unmanaged.passRetained(self).toOpaque())
    }

    /// Pending sleeps.
    package var count: Int { wheel.count }

    func insert(_ node: TimerNode, now: UInt64) { wheel.insert(node, now: now) }
    func remove(_ node: TimerNode) { wheel.remove(node) }

    /// How long the loop may block (ns) before a deadline may be due, or `nil` for no limit.
    @inline(__always)
    package func timeout() -> UInt64? {
        guard wheel.count > 0 else { return nil }
        let now = TimerClock.now()
        return wheel.nextCheck > now ? wheel.nextCheck - now : 0
    }

    /// Fires the sleeps whose deadlines passed. Cheap when none is due: one clock read.
    @inline(__always)
    package func fireDue() {
        guard wheel.count > 0 else { return }
        let now = TimerClock.now()
        guard now >= wheel.nextCheck else { return }
        wheel.expire(now: now, into: &due)
        guard !due.isEmpty else { return }
        for node in due { node.fire() }   // resumed tasks queue on this loop
        due.removeAll(keepingCapacity: true)
    }
}

/// The timers of one connection whose tasks run off the event loops (#0208): Network.framework
/// transports (macOS TLS and QUIC), tasks on the global pool.
///
/// The connection keeps its pending sleeps in its own list, under its own lock, and publishes
/// the earliest deadline in its own atomic word (``earliest``). It registers with one
/// ``TimerShard`` once, at its first off-loop sleep, and leaves it after it closed and its last
/// sleep ended; the shard's thread reads the registered connections' words at its tick and takes
/// a connection's lock only when that connection has a deadline due. So a sleep or a cancel
/// touches only its own connection's state: nothing another connection touches.
///
/// ``LoopTimer/withConnectionTimers(_:)`` binds one to a connection's task tree (a task-local).
/// A sleep outside any binding gets a connection of its own (registered for that sleep only).
package final class ConnectionTimers: @unchecked Sendable {
    // @unchecked: `inboxNext` is written before the push that publishes it (a releasing CAS)
    // and read by the shard's thread after the acquiring exchange that takes the inbox.
    struct State {
        /// Pending sleeps (linked through `TimerNode.next`/`previous`, `slot == 0`).
        var head: TimerNode?
        var count = 0
        /// The value of ``ConnectionTimers/earliest``.
        var earliest = UInt64.max
        /// The connection's scope ended: leave the shard once no sleep is pending.
        var closed: Bool
        /// In the shard's inbox or list.
        var registered = false
        /// Times it registered with its shard (tests).
        var registrations = 0
    }

    /// Per connection: its own tasks and, when one of its deadlines is due, its shard's thread.
    let state: Mutex<State>
    /// Earliest pending deadline (monotonic ns): `.max` when none, 0 when closed and empty (the
    /// shard drops it at its next scan). Written under ``state``, read by the shard's thread.
    let earliest = Atomic<UInt64>(.max)
    let shard: TimerShard
    /// Next connection in the shard's inbox (an `Unmanaged` pointer's bits, retained).
    var inboxNext: UInt = 0

    @TaskLocal package static var current: ConnectionTimers?

    package init(shard: TimerShard, closed: Bool = false) {
        self.shard = shard
        state = Mutex(State(closed: closed))
    }

    /// Pending sleeps (tests).
    package var count: Int { state.withLock { $0.count } }
    /// Times it registered with its shard (tests): once per connection, however many sleeps.
    package var registrations: Int { state.withLock { $0.registrations } }

    /// Sleeps until `node`'s deadline. False when cancelled.
    func sleep(_ node: TimerNode) async -> Bool {
        await withTaskCancellationHandler {
            await withUnsafeContinuation { continuation in
                node.continuation = continuation
                add(node)
            }
        } onCancel: {
            cancel(node)
        }
    }

    /// Arms and links `node` (its continuation is set), or resumes it if it was cancelled.
    private func add(_ node: TimerNode) {
        enum Outcome { case cancelled, added(lowered: Bool, register: Bool) }
        let outcome = state.withLock { state -> Outcome in
            guard node.arm() else { return .cancelled }
            node.slot = 0
            node.previous = nil
            node.next = state.head
            state.head?.previous = node
            state.head = node
            state.count += 1
            var register = false
            if !state.registered {
                state.registered = true
                state.registrations += 1
                register = true
            }
            let lowered = state.count == 1 || node.deadline < state.earliest
            if lowered {
                state.earliest = node.deadline
                earliest.store(node.deadline, ordering: .sequentiallyConsistent)
            }
            return .added(lowered: lowered, register: register)
        }
        switch outcome {
        case .cancelled:
            node.continuation?.resume(returning: false)
        case .added(let lowered, let register):
            if register { shard.register(self) }
            if lowered { shard.wake(before: node.deadline) }
        }
    }

    private func cancel(_ node: TimerNode) {
        let continuation = node.takeForCancel()
        state.withLock { state in
            guard node.isLinked else { return }
            unlink(node, &state)
            if node.deadline <= state.earliest { republish(&state) }
        }
        continuation?.resume(returning: false)
    }

    /// The connection's scope ended. It leaves its shard once its last sleep ends.
    func close() {
        state.withLock { state in
            state.closed = true
            if state.registered && state.count == 0 { republish(&state) }
        }
    }

    /// Shard thread: unlinks the sleeps due at `now` into `due`. Returns the new earliest
    /// deadline, or `nil` when the connection left the shard (closed, nothing pending).
    func expire(now: UInt64, into due: inout [TimerNode]) -> UInt64? {
        state.withLock { state -> UInt64? in
            var node = state.head
            while let current = node {
                node = current.next
                if current.deadline <= now {
                    unlink(current, &state)
                    due.append(current)
                }
            }
            if state.closed && state.count == 0 {
                state.registered = false
                state.earliest = .max
                earliest.store(.max, ordering: .sequentiallyConsistent)
                return nil
            }
            republish(&state)
            return state.earliest
        }
    }

    private func unlink(_ node: TimerNode, _ state: inout State) {
        if let previous = node.previous { previous.next = node.next } else { state.head = node.next }
        node.next?.previous = node.previous
        node.next = nil
        node.previous = nil
        node.slot = -1
        state.count -= 1
    }

    /// Recomputes and publishes the earliest deadline (O(pending), a handful per connection).
    private func republish(_ state: inout State) {
        var earliest = UInt64.max
        var node = state.head
        while let current = node {
            earliest = Swift.min(earliest, current.deadline)
            node = current.next
        }
        if state.closed && state.count == 0 { earliest = 0 }   // the shard drops it next scan
        state.earliest = earliest
        self.earliest.store(earliest, ordering: .sequentiallyConsistent)
    }
}

/// A thread that fires the deadlines of the connections registered with it (#0187, #0208), for
/// sleeps that run off the event loops. There are N shards (N = cores, at most 64); a
/// connection is assigned one by its identity and keeps it.
///
/// Nothing is taken per sleep: a connection registers once (one CAS push onto the shard's
/// inbox) and leaves when the shard's thread finds it closed and empty. The shard's thread reads
/// each registered connection's ``ConnectionTimers/earliest`` word when it wakes, expires the
/// due ones under their own locks, and sleeps until the earliest deadline (at most
/// ``reapInterval``, so closed connections are dropped promptly). A sleep that lowers its
/// connection's earliest deadline below the shard's planned wake signals it (rare: timeouts
/// mostly lie beyond the earliest pending one). The thread starts with the first registration
/// and exits when the shard has had no connection for ``idleExit``.
package final class TimerShard: @unchecked Sendable {
    // @unchecked: `connections` belongs to the shard's thread (one at a time, handed over by
    // `running`); everything else is atomic or the semaphore.
    /// Connections pushed by ``register(_:)`` and not yet taken by the thread (a Treiber
    /// stack of retained `Unmanaged` pointers' bits; 0 is empty).
    private let inbox = Atomic<UInt>(0)
    private let running = Atomic<Bool>(false)
    /// When the thread will next look (monotonic ns); `.max` while it scans, so a sleep that
    /// publishes meanwhile signals it.
    private let plannedWake = Atomic<UInt64>(.max)
    private let wakeRequested = Atomic<Bool>(false)
    /// Connections the thread holds (tests): written by the thread after each scan.
    private let registeredCount = Atomic<Int>(0)
    private let semaphore = DispatchSemaphore(value: 0)
    private var connections: [ConnectionTimers] = []
    private let idleExit: UInt64

    /// How long an empty shard keeps its thread.
    package static let idleExit: Duration = .seconds(1)
    /// The longest the thread sleeps while it holds connections, so a closed connection's
    /// record is freed within about this long.
    package static let reapInterval: UInt64 = 250_000_000

    package static let shards: [TimerShard] = {
        let cores = Int(sysconf(Int32(_SC_NPROCESSORS_ONLN)))
        return (0..<Swift.max(1, Swift.min(cores, 64))).map { _ in TimerShard() }
    }()

    /// The shard for `hash` (a task's or a connection's identity).
    static func shard(for hash: Int) -> TimerShard {
        let shards = Self.shards
        // Object addresses are 16-byte aligned: drop the low bits so they spread.
        return shards[Int((UInt(bitPattern: hash) >> 4) % UInt(shards.count))]
    }

    package init(idleExit: Duration = TimerShard.idleExit) {
        self.idleExit = TimerClock.nanoseconds(idleExit)
    }

    /// Whether the shard's thread is running (tests).
    package var isRunning: Bool { running.load(ordering: .sequentiallyConsistent) }

    /// Connections the shard's thread held after its last scan (tests).
    package var count: Int { registeredCount.load(ordering: .relaxed) }

    /// Sleeps in this shard, as a connection of its own (tests; ``LoopTimer`` picks the shard).
    package func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        let deadline = TimerClock.now() &+ TimerClock.nanoseconds(duration)
        let timers = ConnectionTimers(shard: self, closed: true)
        if !(await timers.sleep(TimerNode(deadline: deadline))) { throw CancellationError() }
    }

    /// Hands `timers` to the shard's thread (once per connection), starting it if needed.
    func register(_ timers: ConnectionTimers) {
        let raw = UInt(bitPattern: Unmanaged.passRetained(timers).toOpaque())
        var head = inbox.load(ordering: .relaxed)
        while true {
            timers.inboxNext = head
            let (exchanged, original) = inbox.compareExchange(
                expected: head, desired: raw, ordering: .sequentiallyConsistent)
            if exchanged { break }
            head = original
        }
        if !running.load(ordering: .sequentiallyConsistent),
           running.compareExchange(expected: false, desired: true, ordering: .sequentiallyConsistent).exchanged {
            startThread()
        }
    }

    /// A connection's earliest deadline dropped to `deadline`: signals the thread if it planned
    /// to look later.
    @inline(__always)
    func wake(before deadline: UInt64) {
        guard deadline < plannedWake.load(ordering: .sequentiallyConsistent) else { return }
        if !wakeRequested.load(ordering: .relaxed),
           !wakeRequested.exchange(true, ordering: .sequentiallyConsistent) {
            semaphore.signal()
        }
    }

    private func startThread() {
        let context = Unmanaged.passRetained(self).toOpaque()
        #if canImport(Darwin) || canImport(Musl)
        var thread: pthread_t?   // a pointer type here (#0182); an integer on glibc
        #else
        var thread = pthread_t()
        #endif
        let result = pthread_create(&thread, nil, { context in
            #if canImport(Darwin)
            let shard = Unmanaged<TimerShard>.fromOpaque(context).takeRetainedValue()
            #else
            let shard = Unmanaged<TimerShard>.fromOpaque(context!).takeRetainedValue()
            #endif
            shard.run()
            return nil
        }, context)
        precondition(result == 0, "LoopTimer could not start a shard thread (\(result))")
        #if canImport(Darwin) || canImport(Musl)
        pthread_detach(thread!)
        #else
        pthread_detach(thread)
        #endif
    }

    /// Moves the inbox's connections into `connections`.
    private func drainInbox() {
        var raw = inbox.exchange(0, ordering: .sequentiallyConsistent)
        while raw != 0 {
            let timers = Unmanaged<ConnectionTimers>.fromOpaque(UnsafeRawPointer(bitPattern: raw)!).takeRetainedValue()
            raw = timers.inboxNext
            timers.inboxNext = 0
            connections.append(timers)
        }
    }

    private func run() {
        var due: [TimerNode] = []
        var emptySince = UInt64.max
        while true {
            wakeRequested.store(false, ordering: .sequentiallyConsistent)
            plannedWake.store(.max, ordering: .sequentiallyConsistent)
            drainInbox()
            let now = TimerClock.now()
            var next = UInt64.max
            var index = 0
            while index < connections.count {
                let timers = connections[index]
                var earliest = timers.earliest.load(ordering: .sequentiallyConsistent)
                if earliest <= now {
                    guard let remaining = timers.expire(now: now, into: &due) else {
                        connections.swapAt(index, connections.count - 1)
                        connections.removeLast()
                        continue
                    }
                    earliest = remaining
                }
                next = Swift.min(next, earliest)
                index += 1
            }
            registeredCount.store(connections.count, ordering: .relaxed)
            if !due.isEmpty {
                for node in due { node.fire() }
                due.removeAll(keepingCapacity: true)
            }
            let wakeAt: UInt64
            if connections.isEmpty {
                if emptySince == .max { emptySince = now }
                if now &- emptySince >= idleExit {
                    running.store(false, ordering: .sequentiallyConsistent)
                    // A registration that saw `running` still true is in the inbox: keep going.
                    if inbox.load(ordering: .sequentiallyConsistent) != 0,
                       running.compareExchange(expected: false, desired: true, ordering: .sequentiallyConsistent).exchanged {
                        emptySince = .max
                        continue
                    }
                    plannedWake.store(.max, ordering: .sequentiallyConsistent)
                    return
                }
                wakeAt = emptySince &+ idleExit
            } else {
                emptySince = .max
                wakeAt = Swift.min(next, now &+ Self.reapInterval)
            }
            plannedWake.store(wakeAt, ordering: .sequentiallyConsistent)
            let current = TimerClock.now()
            if wakeAt > current {
                _ = semaphore.wait(timeout: .now() + .nanoseconds(Int(clamping: wakeAt &- current)))
            }
        }
    }
}
