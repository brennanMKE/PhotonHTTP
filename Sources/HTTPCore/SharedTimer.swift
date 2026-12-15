import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A drop-in for `Task.sleep` for timers that are usually cancelled: per-connection and
/// per-stream timeouts (#0169).
///
/// A cancelled `Task.sleep` stays in the runtime's timer queue, with its allocations, until its
/// original deadline. A server that starts a 30 s timeout per connection and closes the
/// connection after a millisecond therefore holds every closed connection's timer for 30 s:
/// tens of megabytes under connection churn. Here one thread keeps every pending sleep and
/// resumes it when its deadline passes, and a cancelled sleep is removed and resumed at once,
/// so nothing outlives the task that slept.
///
/// Deadlines fire at most ``granularity`` late, so nearby deadlines coalesce into one wake.
public enum SharedTimer {
    /// How late a deadline may fire, so that wakes coalesce under load.
    public static let granularity: Duration = .milliseconds(2)

    /// Suspends for `duration`. Throws `CancellationError` when the task is cancelled, at once.
    public static func sleep(for duration: Duration) async throws {
        try await sleep(nanoseconds: TimerSweeper.nanoseconds(duration))
    }

    /// Suspends until `instant`. Throws `CancellationError` when the task is cancelled, at once.
    public static func sleep(until instant: ContinuousClock.Instant) async throws {
        try await sleep(for: ContinuousClock.now.duration(to: instant))
    }

    private static func sleep(nanoseconds: UInt64) async throws {
        try Task.checkCancellation()
        guard nanoseconds > 0 else { return }
        let sleeper = TimerSleeper(deadline: TimerSweeper.now() &+ nanoseconds)
        let sweeper = TimerSweeper.shared
        let elapsed = await withTaskCancellationHandler {
            await withUnsafeContinuation { continuation in
                sweeper.add(sleeper, continuation)
            }
        } onCancel: {
            sweeper.cancel(sleeper)
        }
        if !elapsed { throw CancellationError() }
    }
}

/// One pending sleep. Its fields are guarded by the sweeper's lock.
final class TimerSleeper: @unchecked Sendable {
    let deadline: UInt64
    var continuation: UnsafeContinuation<Bool, Never>?
    var slot = -1
    var cancelled = false

    init(deadline: UInt64) {
        self.deadline = deadline
    }
}

/// The thread behind ``SharedTimer``: waits until the earliest pending deadline (or until an
/// earlier one is added), resumes what expired, and waits again. It is started on first use
/// and parks when nothing is pending.
///
/// The pending sleeps are guarded by a `Mutex` (an unfair lock: adds and cancels come from
/// every connection); the condition variable and its pthread mutex are used only to park the
/// thread and to wake it early.
final class TimerSweeper: @unchecked Sendable {
    static let shared = TimerSweeper()

    private struct State: ~Copyable {
        var slots: [TimerSleeper?] = []
        var free: [Int] = []
        var count = 0
        /// When the thread will next look (monotonic ns), or `.max` while it waits for work.
        var plannedWake = UInt64.max
        var started = false
    }

    private let state = SharedMutex(State())
    private let wakeMutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    /// Guarded by `wakeMutex`: an add asked for an earlier look.
    private var wakeRequested = false

    private static let granularity = nanoseconds(SharedTimer.granularity)

    private init() {
        pthread_mutex_init(wakeMutex, nil)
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

    /// Monotonic nanoseconds: the clock the condition variable waits on.
    static func now() -> UInt64 {
        var spec = timespec()
        clock_gettime(CLOCK_MONOTONIC, &spec)
        return UInt64(spec.tv_sec) &* 1_000_000_000 &+ UInt64(spec.tv_nsec)
    }

    static func nanoseconds(_ duration: Duration) -> UInt64 {
        let (seconds, attoseconds) = duration.components
        guard seconds >= 0, attoseconds >= 0 || seconds > 0 else { return 0 }
        let total = Double(seconds) * 1e9 + Double(attoseconds) / 1e9
        return total >= 1.8e19 ? UInt64.max / 2 : UInt64(Swift.max(total, 0))
    }

    func add(_ sleeper: TimerSleeper, _ continuation: UnsafeContinuation<Bool, Never>) {
        enum Next { case cancelled, none, start, wake }
        let next = state.withLock { state -> Next in
            if sleeper.cancelled { return .cancelled }
            sleeper.continuation = continuation
            if let slot = state.free.popLast() {
                sleeper.slot = slot
                state.slots[slot] = sleeper
            } else {
                sleeper.slot = state.slots.count
                state.slots.append(sleeper)
            }
            state.count += 1
            if !state.started {
                state.started = true
                return .start
            }
            // Wake the thread only when this deadline is meaningfully earlier than its plan.
            guard sleeper.deadline &+ Self.granularity < state.plannedWake else { return .none }
            state.plannedWake = sleeper.deadline
            return .wake
        }
        switch next {
        case .cancelled:
            continuation.resume(returning: false)
        case .none:
            break
        case .start:
            startThread()
        case .wake:
            pthread_mutex_lock(wakeMutex)
            wakeRequested = true
            pthread_cond_signal(condition)
            pthread_mutex_unlock(wakeMutex)
        }
    }

    func cancel(_ sleeper: TimerSleeper) {
        let continuation = state.withLock { state -> UnsafeContinuation<Bool, Never>? in
            sleeper.cancelled = true
            let continuation = sleeper.continuation
            sleeper.continuation = nil
            if sleeper.slot >= 0 {
                state.slots[sleeper.slot] = nil
                state.free.append(sleeper.slot)
                sleeper.slot = -1
                state.count -= 1
            }
            return continuation
        }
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
            let sweeper = Unmanaged<TimerSweeper>.fromOpaque(context).takeRetainedValue()
            #else
            let sweeper = Unmanaged<TimerSweeper>.fromOpaque(context!).takeRetainedValue()
            #endif
            sweeper.run()
            return nil
        }, context)
        precondition(result == 0, "SharedTimer could not start its thread (\(result))")
        #if canImport(Darwin) || canImport(Musl)
        pthread_detach(thread!)
        #else
        pthread_detach(thread)
        #endif
    }

    private func run() {
        var ready: [UnsafeContinuation<Bool, Never>] = []
        while true {
            let now = Self.now()
            let plan = state.withLock { state -> UInt64 in
                var earliest = UInt64.max
                if state.count > 0 {
                    for index in state.slots.indices {
                        guard let sleeper = state.slots[index] else { continue }
                        if sleeper.deadline <= now {
                            if let continuation = sleeper.continuation { ready.append(continuation) }
                            sleeper.continuation = nil
                            sleeper.slot = -1
                            state.slots[index] = nil
                            state.free.append(index)
                            state.count -= 1
                        } else {
                            earliest = Swift.min(earliest, sleeper.deadline)
                        }
                    }
                    if state.count == 0 {
                        state.slots.removeAll(keepingCapacity: true)
                        state.free.removeAll(keepingCapacity: true)
                    }
                }
                // While continuations are resumed, adds must not try to wake the thread.
                state.plannedWake = ready.isEmpty
                    ? (earliest == .max ? .max : now &+ Swift.max(earliest &- now, Self.granularity))
                    : 0
                return state.plannedWake
            }
            if !ready.isEmpty {
                for continuation in ready { continuation.resume(returning: true) }
                ready.removeAll(keepingCapacity: true)
                continue   // sleepers may have been added meanwhile: look again
            }
            pthread_mutex_lock(wakeMutex)
            if !wakeRequested {
                if plan == .max {
                    pthread_cond_wait(condition, wakeMutex)
                } else {
                    wait(nanoseconds: plan &- Swift.min(plan, Self.now()))
                }
            }
            wakeRequested = false
            pthread_mutex_unlock(wakeMutex)
        }
    }

    /// Waits on the condition for at most `nanoseconds` (`wakeMutex` is held).
    private func wait(nanoseconds: UInt64) {
        guard nanoseconds > 0 else { return }
        #if canImport(Darwin)
        var relative = timespec(tv_sec: Int(nanoseconds / 1_000_000_000),
                                tv_nsec: Int(nanoseconds % 1_000_000_000))
        pthread_cond_timedwait_relative_np(condition, wakeMutex, &relative)
        #else
        let target = Self.now() &+ nanoseconds
        var absolute = timespec()
        absolute.tv_sec = Int(target / 1_000_000_000)
        absolute.tv_nsec = Int(target % 1_000_000_000)
        pthread_cond_timedwait(condition, wakeMutex, &absolute)
        #endif
    }
}
