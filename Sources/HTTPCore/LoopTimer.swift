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
/// - **Anywhere else** (Network.framework's queues, the global pool): the sleep goes into one of
///   N ``TimerShard``s, picked by the sleeping task, each with its own lock, wheel and thread.
///   That lock is shared only by the tasks that hash to the same shard (O(shards), not one
///   process-wide lock); the thread exits when its shard has been empty for a second.
///
/// Like ``SharedTimer`` before it (#0169), a cancelled sleep resumes at once and its entry is
/// removed, so a closed connection holds no timer memory. Deadlines fire at most one tick
/// (``granularity``) late, so nearby deadlines coalesce into one wake.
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
        } else {
            let shard = TimerShard.forCurrentTask()
            let elapsed = await withTaskCancellationHandler {
                await withUnsafeContinuation { continuation in
                    node.continuation = continuation
                    shard.add(node, now: now)
                }
            } onCancel: {
                shard.cancel(node)
            }
            if !elapsed { throw CancellationError() }
        }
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
/// the sleeping task, its canceller and its wheel's owner: one connection's own state.
package final class TimerNode: @unchecked Sendable {
    // @unchecked: the links and `slot` belong to the wheel's owner (its loop thread, or the
    // shard's lock); `continuation` is written before `arm()` and read after a successful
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

/// Timers for sleeps that run off the event loops (#0187): Network.framework transports (macOS
/// TLS and QUIC), tasks on the global pool. One of N shards is picked by the sleeping task, so
/// a connection's sleeps keep to one shard and connections spread over all of them.
///
/// Each shard has its own lock, wheel and thread. The thread starts on the first sleep and exits
/// when the shard has been empty for ``idleExit``. The lock is taken per sleep (add, and cancel
/// or expiry): Network.framework hands Photon no thread of its own to keep timers on, so the
/// alternative (per-connection deadline words registered at open and close) would need a
/// connection object in every caller. Striped this way, a shard is shared only by the tasks
/// that hash to it.
package final class TimerShard: @unchecked Sendable {
    // @unchecked: `wheel`, `running` and `plannedWake` are guarded by `mutex`.
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    private let wheel = TimerWheel()
    private var running = false
    private var plannedWake = UInt64.max
    private let idleExit: UInt64

    /// How long an empty shard keeps its thread.
    package static let idleExit: Duration = .seconds(1)

    package static let shards: [TimerShard] = {
        let cores = Int(sysconf(Int32(_SC_NPROCESSORS_ONLN)))
        return (0..<Swift.max(1, Swift.min(cores, 64))).map { _ in TimerShard() }
    }()

    /// The current task's shard.
    static func forCurrentTask() -> TimerShard {
        let hash = withUnsafeCurrentTask { $0?.hashValue } ?? 0
        let shards = Self.shards
        return shards[Int(UInt(bitPattern: hash) % UInt(shards.count))]
    }

    package init(idleExit: Duration = TimerShard.idleExit) {
        self.idleExit = TimerClock.nanoseconds(idleExit)
        pthread_mutex_init(mutex, nil)
        #if canImport(Darwin)
        pthread_cond_init(condition, nil)
        #else
        var attributes = pthread_condattr_t()
        pthread_condattr_init(&attributes)
        pthread_condattr_setclock(&attributes, CLOCK_MONOTONIC)
        pthread_cond_init(condition, &attributes)
        pthread_condattr_destroy(&attributes)
        #endif
    }

    /// Whether the shard's thread is running (tests).
    package var isRunning: Bool {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return running
    }

    /// Pending sleeps (tests).
    package var count: Int {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return wheel.count
    }

    /// Sleeps in this shard (tests; ``LoopTimer`` picks the shard itself).
    package func sleep(for duration: Duration) async throws {
        try Task.checkCancellation()
        let now = TimerClock.now()
        let node = TimerNode(deadline: now &+ TimerClock.nanoseconds(duration))
        let elapsed = await withTaskCancellationHandler {
            await withUnsafeContinuation { continuation in
                node.continuation = continuation
                add(node, now: now)
            }
        } onCancel: {
            cancel(node)
        }
        if !elapsed { throw CancellationError() }
    }

    /// Arms and inserts `node` (its continuation is set), or resumes it if it was cancelled.
    func add(_ node: TimerNode, now: UInt64) {
        pthread_mutex_lock(mutex)
        guard node.arm() else {
            pthread_mutex_unlock(mutex)
            node.continuation?.resume(returning: false)
            return
        }
        wheel.insert(node, now: now)
        if !running {
            running = true
            startThread()
        } else if wheel.nextCheck < plannedWake {
            plannedWake = wheel.nextCheck
            pthread_cond_signal(condition)
        }
        pthread_mutex_unlock(mutex)
    }

    func cancel(_ node: TimerNode) {
        // Under the lock, so that an add cannot insert the node after it was removed here.
        pthread_mutex_lock(mutex)
        let continuation = node.takeForCancel()
        wheel.remove(node)
        pthread_mutex_unlock(mutex)
        continuation?.resume(returning: false)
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

    private func run() {
        var due: [TimerNode] = []
        pthread_mutex_lock(mutex)
        var emptySince = UInt64.max
        while true {
            let now = TimerClock.now()
            wheel.expire(now: now, into: &due)
            if !due.isEmpty {
                plannedWake = 0   // adds need not signal while this thread is awake
                pthread_mutex_unlock(mutex)
                for node in due { node.fire() }
                due.removeAll(keepingCapacity: true)
                pthread_mutex_lock(mutex)
                continue
            }
            if wheel.count == 0 {
                if emptySince == .max { emptySince = now }
                if now &- emptySince >= idleExit {
                    running = false
                    plannedWake = .max
                    pthread_mutex_unlock(mutex)
                    return
                }
                plannedWake = emptySince &+ idleExit
            } else {
                emptySince = .max
                plannedWake = wheel.nextCheck
            }
            if plannedWake > now { wait(nanoseconds: plannedWake &- now) }
        }
    }

    /// Waits on the condition for at most `nanoseconds` (`mutex` is held).
    private func wait(nanoseconds: UInt64) {
        #if canImport(Darwin)
        var relative = timespec(tv_sec: Int(nanoseconds / 1_000_000_000),
                                tv_nsec: Int(nanoseconds % 1_000_000_000))
        pthread_cond_timedwait_relative_np(condition, mutex, &relative)
        #else
        let target = TimerClock.now() &+ nanoseconds
        var absolute = timespec()
        absolute.tv_sec = Int(target / 1_000_000_000)
        absolute.tv_nsec = Int(target % 1_000_000_000)
        pthread_cond_timedwait(condition, mutex, &absolute)
        #endif
    }
}
