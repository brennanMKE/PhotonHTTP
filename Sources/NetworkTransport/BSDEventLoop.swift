#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(CLinuxSystem)
import CLinuxSystem
#endif
import Foundation
import HTTPCore
import Synchronization

/// The two readiness directions a ``BSDEventLoop`` waits for. On Apple platforms these are
/// the kqueue filters; on Linux they are only labels (#0155).
enum EventFilter {
    #if canImport(Darwin)
    static let read = Int16(EVFILT_READ)
    static let write = Int16(EVFILT_WRITE)
    #else
    static let read: Int16 = 1
    static let write: Int16 = 2
    #endif
}

/// Something a readiness event wakes (a ``BSDSocketTransport`` or ``BSDSocketListener`` core).
///
/// `@unchecked Sendable`: subclasses keep all mutable state in a `Mutex`.
class KQueueTarget: @unchecked Sendable {
    #if !canImport(Darwin)
    /// Registered with the epoll instance (Linux registers each descriptor once, on its first
    /// wait).
    let epollRegistered = Atomic<Bool>(false)
    #endif

    /// Called on the event loop's thread when a wait fires. Must not block. On Linux it can also
    /// fire when nothing waits (edge-triggered readiness); the target remembers it.
    func eventFired(filter: Int16) {}

    /// Linux: register with `EPOLLEXCLUSIVE` (read readiness only). See ``SocketCore``.
    var wakesExclusively: Bool { false }
}

/// The run queue of a loop's `TaskExecutor` (#0173, #0192, #0209), shared by the kqueue and
/// epoll backends and the QUIC engines.
///
/// A job enqueued **on the loop's own thread** (a continuation resumed by a readiness event,
/// a task the connection itself starts, a connection task its loop's acceptor starts, a
/// timer of the loop's own wheel) goes on a thread-confined list: no lock, no atomic, no
/// wake-up.
///
/// A job enqueued from **another thread that has a producer slot** (``HandoffProducer``: the
/// other loops and engines, and ``BlockingPool``'s threads, whose completions resume
/// connection tasks that ran blocking work) goes on that producer's own single-producer,
/// single-consumer ring in this loop (``InboundRings``, #0209): no producer shares a lock, an
/// atomic or a cache line with another, and the loop reads each ring's cursor once per round.
///
/// Only a thread **without a slot** (the global executor's pool, Network.framework's queues,
/// a signal: shutdown, a cancellation, a server's accept tasks starting) or a full ring takes
/// the `remote` list's lock. Nothing per request or per connection does.
///
/// Waking: the loop stores `sleeping` and then looks at `remotePending` and every ring before
/// it blocks; a producer publishes its job (a ring's tail, or `remotePending`) and then reads
/// `sleeping`, and the one that finds it set clears it and wakes the loop. With sequentially
/// consistent ordering one side always sees the other, so no job is left behind a blocked
/// wait. `sleeping` is the loop's own flag: producers only read it while the loop is awake.
final class LoopRunQueue: @unchecked Sendable {
    // @unchecked: `local`, `running` and `closedLocally` are touched only by the loop thread
    // (`index`); `remote` and `remoteClosed` are under `remote`'s lock; the rest is atomic or
    // owned by ``InboundRings``.
    let index: Int
    private var local: [UnownedJob] = []
    private var running: [UnownedJob] = []
    /// One ring per producer slot, made on a producer's first hand-off to this loop.
    private let rings = InboundRings<UnownedJob>(producers: HandoffProducer.capacity, ringCapacity: 512)
    private let remote = Mutex<[UnownedJob]>([])
    private let remotePending = Atomic<Bool>(false)
    private let sleeping = Atomic<Bool>(false)
    /// Set by ``close()``, once: producers check it before and after they push to a ring.
    private let closed = Atomic<Bool>(false)
    /// Set by ``close()``: on the loop thread (confined) and under `remote`'s lock.
    private var closedLocally = false
    private var remoteClosed = false

    init(index: Int) {
        self.index = index
        local.reserveCapacity(256)
        running.reserveCapacity(256)
    }

    /// True on the loop's thread (registered as ``WorkerThread`` `index`).
    @inline(__always)
    var isLoopThread: Bool { WorkerThread.current == index }

    /// What ``enqueue(_:)`` did with a job.
    enum Enqueued {
        /// Queued; the loop will run it without help.
        case queued
        /// Queued; the caller must wake the loop.
        case wake
        /// The loop has ended (``close()``): the caller must run the job elsewhere. Only a loop
        /// that ends (a QUIC engine, #0191) returns this; the socket loops never end.
        case closed
    }

    /// Queues `job`.
    @inline(__always)
    func enqueue(_ job: UnownedJob) -> Enqueued {
        if isLoopThread {
            if closedLocally { return .closed }
            local.append(job)
            return .queued
        }
        if let producer = HandoffProducer.current, producer != index {
            return enqueue(job, from: producer)
        }
        return enqueueRemote(job)
    }

    /// Another thread's job, on that producer's ring (#0209).
    @inline(__always)
    private func enqueue(_ job: UnownedJob, from producer: Int) -> Enqueued {
        if closed.load(ordering: .sequentiallyConsistent) { return .closed }
        let ring = rings.ring(for: producer)
        guard ring.push(job) == nil else { return enqueueRemote(job) }   // full: the locked list
        if closed.load(ordering: .sequentiallyConsistent) {
            // The loop ended while this job went in: its last drain may have missed the ring.
            // Whichever side drains first runs what is left on the global executor.
            ring.drainAfterStop { globalConcurrentExecutor.enqueue(ExecutorJob($0)) }
            return .queued
        }
        return wakeNeeded() ? .wake : .queued
    }

    private func enqueueRemote(_ job: UnownedJob) -> Enqueued {
        let accepted = remote.withLock { state -> Bool in
            if remoteClosed { return false }
            state.append(job)
            return true
        }
        guard accepted else { return .closed }
        remotePending.store(true, ordering: .sequentiallyConsistent)
        return wakeNeeded() ? .wake : .queued
    }

    /// A producer, after it published work the loop polls for (a job, or a QUIC engine's
    /// forwarded datagram): true when the loop was about to block and the caller must wake it.
    /// Reads the loop's flag; only the producer that finds it set writes it.
    @inline(__always)
    func wakeNeeded() -> Bool {
        sleeping.load(ordering: .sequentiallyConsistent) && sleeping.exchange(false, ordering: .sequentiallyConsistent)
    }

    /// Loop thread, when the loop ends for good: refuses every later job and returns the ones
    /// still queued, for the caller to run elsewhere.
    func close() -> [UnownedJob] {
        closedLocally = true
        closed.store(true, ordering: .sequentiallyConsistent)
        var jobs = local
        local.removeAll()
        remote.withLock { remote in
            remoteClosed = true
            jobs.append(contentsOf: remote)
            remote.removeAll()
        }
        rings.drainAfterStop { jobs.append($0) }
        return jobs
    }

    /// Loop thread, before it waits for events: whether it may block. False when jobs are
    /// queued, or `otherWork` (checked after the loop announced it would sleep) finds work
    /// that producers publish with ``wakeNeeded()`` (the wait then only collects events that
    /// are already ready).
    func prepareToBlock(otherWork: () -> Bool = { false }) -> Bool {
        guard local.isEmpty else { return false }
        sleeping.store(true, ordering: .sequentiallyConsistent)
        guard !remotePending.load(ordering: .sequentiallyConsistent), !rings.hasItems, !otherWork() else {
            sleeping.store(false, ordering: .relaxed)
            return false
        }
        return true
    }

    /// Loop thread, after a blocking wait returned.
    func didWake() {
        sleeping.store(false, ordering: .relaxed)
    }

    /// Loop thread: whether jobs the loop's own thread enqueued are waiting (not counting
    /// jobs from other threads).
    @inline(__always)
    var hasLocalJobs: Bool { !local.isEmpty }

    /// Loop thread: runs what is queued now. Jobs these enqueue run in the next round, after
    /// another look for events.
    func runJobs(on executor: UnownedTaskExecutor) {
        swap(&local, &running)
        rings.popAll { running.append($0) }
        if remotePending.load(ordering: .relaxed),
           remotePending.exchange(false, ordering: .acquiringAndReleasing) {
            remote.withLock { jobs in
                running.append(contentsOf: jobs)
                jobs.removeAll(keepingCapacity: true)
            }
        }
        guard !running.isEmpty else { return }
        for job in running { job.runSynchronously(on: executor) }
        running.removeAll(keepingCapacity: true)
    }
}

/// The process-wide loops, one per core (at most ``WorkerThread/capacity``): connection tasks
/// run on them (see "Task executor" on ``BSDEventLoop``), so they are the server's worker
/// threads, like nginx's workers. Created on first use; they live as long as the process.
private let loops: [BSDEventLoop] = {
    #if !canImport(Darwin)
    signal(SIGPIPE, SIG_IGN)
    #endif
    return (0..<WorkerIndices.loopCount).map { BSDEventLoop(index: $0) }
}()

/// Round-robin position of each thread that picks loops from outside them (#0209): a thread's
/// own counter (thread-specific data, no lock or atomic shared with other threads), starting
/// at a point derived from the thread so threads do not all start at loop 0.
private enum LoopPicker {
    static let key: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, nil) == 0, "pthread_key_create failed")
        return key
    }()

    /// The next loop index for the calling thread, below `count`.
    static func next(count: Int) -> Int {
        var position = Int(bitPattern: pthread_getspecific(key))
        if position == 0 {
            // First pick on this thread: start from a hash of the thread's stack address.
            var hasher = Hasher()
            hasher.combine(withUnsafePointer(to: &position) { Int(bitPattern: $0) })
            position = Int(truncatingIfNeeded: UInt(bitPattern: hasher.finalize()) >> 2) | 1
        }
        let next = position &+ 1 == 0 ? 1 : position &+ 1
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: next))
        return Int(UInt(bitPattern: position) % UInt(count))
    }
}

/// Who owns which ``WorkerThread`` index: the socket loops take `0..<loopCount`; QUIC engine
/// threads (#0191), which come and go with their listeners, borrow one of the rest while they
/// run, so per-worker caches (static files, proxy pools, HTTP/3 limits) work on them too.
/// Taken and returned only when an engine starts and ends, never per connection.
enum WorkerIndices {
    /// The number of socket loops: one per core, at most ``WorkerThread/capacity``. Two on
    /// macOS with the `SharedKqueueLoops` trait (#0211), which only resume continuations there.
    #if canImport(Darwin) && SharedKqueueLoops
    static let loopCount = 2
    /// Whether connection tasks run on the loops (false with the `SharedKqueueLoops` trait).
    static let loopsRunConnections = false
    #else
    static let loopCount = max(1, min(ProcessInfo.processInfo.activeProcessorCount, WorkerThread.capacity))
    /// Whether connection tasks run on the loops (false with the `SharedKqueueLoops` trait).
    static let loopsRunConnections = true
    #endif

    private static let borrowed = Mutex<[Bool]>(Array(repeating: false, count: WorkerThread.capacity))

    /// A free index above the loops', or `nil` when all are taken (the caller then runs
    /// without one: correct, but every hand-off to its thread takes the remote path).
    static func borrow() -> Int? {
        borrowed.withLock { taken in
            for index in loopCount..<WorkerThread.capacity where !taken[index] {
                taken[index] = true
                return index
            }
            return nil
        }
    }

    /// Returns an index from ``borrow()``. Call it on the borrowing thread as it ends: the
    /// lock orders that thread's last use of per-worker state before the next owner's first.
    static func giveBack(_ index: Int) {
        borrowed.withLock { $0[index] = false }
    }
}

extension BSDEventLoop {
    /// The owner of a new socket: the calling loop when called on a loop thread (an outbound
    /// connection a connection task opens stays on its loop, so its events resume that task
    /// without a cross-thread enqueue), otherwise the next loop in the calling thread's own
    /// round-robin (#0209: no counter shared between threads).
    static func next() -> BSDEventLoop {
        if let worker = WorkerThread.current, worker < loops.count { return loops[worker] }
        return loops[LoopPicker.next(count: loops.count)]
    }

    /// Every loop, by index (a per-loop listener has one acceptor on each, #0206).
    static var all: [BSDEventLoop] { loops }

    /// The number of loops.
    static var count: Int { loops.count }
}

#if canImport(Darwin)
/// A kqueue and the thread that waits on it (#0113), and that thread's `TaskExecutor` (#0192).
///
/// Waits are **one-shot** (`EV_ONESHOT`): a transport arms one when a non-blocking `read`,
/// `write`, `accept` or `connect` reports `EAGAIN`, and the event resumes the task that is
/// waiting, which then retries the system call. Nothing is read or written by the loop itself,
/// so the loop never buffers bytes and demand stays with the caller.
///
/// Ownership: arming retains the target and stores it as the event's `udata`. Exactly one of
/// two things releases it: the loop, when the event fires (a fired one-shot event is removed
/// from the kqueue), or ``disarm(fd:filter:target:)``, when `EV_DELETE` removes a wait that has
/// not fired. A target therefore cannot be freed while the kernel can still return it.
///
/// ## Task executor (#0192, the macOS port of #0173)
///
/// The loop is also a `TaskExecutor`, with the same contract as the epoll loop: a connection's
/// task runs with a preference for its socket's loop (``BSDSocketTransport/preferredTaskExecutor``),
/// so a readiness event resumes it on this thread right after the batch of events, instead of
/// on a thread of the global pool. One loop per core. Jobs from other threads wake the loop
/// with an `EVFILT_USER` event.
///
/// The loop threads live as long as the process. This is the one place in the package that
/// creates threads; it needs no `DispatchQueue`.
final class BSDEventLoop: TaskExecutor, Sendable {
    let kq: Int32
    private let runQueue: LoopRunQueue
    /// How busy this loop has been lately (#0211): thread-confined to the loop.
    private let load = LoopLoad()

    /// The `EVFILT_USER` identifier that wakes the loop (its `udata` is nil).
    private static let wakeIdent: UInt = 1

    fileprivate init(index: Int) {
        kq = kqueue()
        precondition(kq >= 0, "kqueue() failed: errno \(errno)")
        runQueue = LoopRunQueue(index: index)
        var wake = kevent(ident: Self.wakeIdent, filter: Int16(EVFILT_USER), flags: UInt16(EV_ADD | EV_CLEAR),
                          fflags: 0, data: 0, udata: nil)
        precondition(kevent(kq, &wake, 1, nil, 0, nil) == 0, "kevent(EVFILT_USER) failed: errno \(errno)")
        let kq = self.kq
        let thread = Thread { [self] in   // the loops live as long as the process
            var events = [Darwin.kevent](repeating: Darwin.kevent(), count: 128)
            let runQueue = self.runQueue
            let load = self.load
            let executor = self.asUnownedTaskExecutor()
            let timers = LoopTimers()   // this loop's timeouts (#0187)
            WorkerThread.register(index)
            timers.install()
            while true {
                // Block only when no job is queued (and at most until a timer may be due);
                // otherwise just collect ready events.
                let block = runQueue.prepareToBlock()
                let timeout = block ? timers.timeout() : 0
                let blockedAt = block ? Libc.uptimeNanoseconds() : 0
                let count = events.withUnsafeMutableBufferPointer { buffer in
                    waitForEvents(kq, buffer.baseAddress, Int32(buffer.count), timeout: timeout)
                }
                if block {
                    runQueue.didWake()
                    load.idled(from: blockedAt, to: Libc.uptimeNanoseconds())
                }
                if count < 0 {
                    if errno == EINTR { continue }
                    fatalError("kevent() failed: errno \(errno)")
                }
                for i in 0..<Int(count) {
                    guard let udata = events[i].udata else { continue }   // the wake-up
                    let target = Unmanaged<KQueueTarget>.fromOpaque(udata).takeRetainedValue()
                    target.eventFired(filter: events[i].filter)
                }
                timers.fireDue()
                runQueue.runJobs(on: executor)
            }
        }
        thread.name = "sws.bsd.loop.\(index)"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 256 * 1024
        thread.start()
    }

    /// Arms a one-shot wait for `filter` (``EventFilter/read`` or ``EventFilter/write``) on
    /// `fd`, retaining `target` until it fires or is disarmed. Returns 0, or the `errno` when
    /// arming failed (the target is then not retained).
    func arm(fd: Int32, filter: Int16, target: KQueueTarget) -> Int32 {
        let udata = Unmanaged.passRetained(target).toOpaque()
        var change = kevent(
            ident: UInt(fd), filter: filter, flags: UInt16(EV_ADD | EV_ONESHOT),
            fflags: 0, data: 0, udata: udata)
        while kevent(kq, &change, 1, nil, 0, nil) < 0 {
            let code = errno
            if code == EINTR { continue }
            Unmanaged<KQueueTarget>.fromOpaque(udata).release()
            return code
        }
        return 0
    }

    /// Removes an armed wait that has not fired and releases its target. Returns false when
    /// the wait already fired (the loop releases the target when it delivers the event).
    @discardableResult
    func disarm(fd: Int32, filter: Int16, target: KQueueTarget) -> Bool {
        var change = kevent(ident: UInt(fd), filter: filter, flags: UInt16(EV_DELETE), fflags: 0, data: 0, udata: nil)
        while kevent(kq, &change, 1, nil, 0, nil) < 0 {
            if errno == EINTR { continue }
            return false
        }
        Unmanaged.passUnretained(target).release()
        return true
    }

    /// Called just before `fd` is closed. kqueue drops a closed descriptor's events itself.
    func unregister(fd: Int32, target: KQueueTarget) {}

    /// Loop thread only: whether this loop has room to take the next connection itself
    /// (#0211). A loop's acceptor keeps the accept turn while its loop was busy (not blocked
    /// in `kevent`) less than ``LoopLoad/keepThreshold`` of the recent window, and passes it on
    /// otherwise. So connections pack onto as few loops as the load needs: on macOS every
    /// block and wake-up of a lightly loaded loop costs several microseconds of CPU, and a
    /// connection spread over twelve mostly idle loops paid it on almost every event.
    func hasRoomForConnection() -> Bool {
        load.busyFraction(now: Libc.uptimeNanoseconds()) < LoopLoad.keepThreshold
    }

    // MARK: TaskExecutor

    func enqueue(_ job: consuming ExecutorJob) {
        guard runQueue.enqueue(UnownedJob(job)) == .wake else { return }
        var trigger = kevent(ident: Self.wakeIdent, filter: Int16(EVFILT_USER), flags: 0,
                             fflags: UInt32(NOTE_TRIGGER), data: 0, udata: nil)
        while kevent(kq, &trigger, 1, nil, 0, nil) < 0 && errno == EINTR {}
    }
}

/// The share of recent wall time a kqueue loop spent not blocked in `kevent` (#0211).
/// Thread-confined to its loop: written by the loop when a blocking wait returns, read by
/// that loop's acceptor (a task on the same thread), so it needs no lock or atomic.
///
/// Measured over windows of ``window`` ns. Within a window, once ``minimum`` ns have passed,
/// the current window's share counts too (the higher of the two), so a loop that a burst of
/// connections has just made busy passes the turn on within ``minimum`` instead of at the
/// end of the window. Tuned on an M4 Pro (`issues/0211.md`): without the early reading, all
/// 16 connections of a burst landed on one loop (HTTP/2 with 8 streams each: 182k req/s,
/// against 369k spread over every loop and 272k before #0192); a 500 µs reading gives about
/// 300k, and a shorter one spreads light bursts (64 single-stream connections) too widely.
final class LoopLoad: @unchecked Sendable {
    // @unchecked: touched only by the loop thread.
    /// The length of a measuring window.
    static let window: UInt64 = 1_000_000
    /// How much of a window must pass before its own share counts.
    static let minimum: UInt64 = 500_000
    /// Busy share below which a loop keeps taking new connections.
    static let keepThreshold = 0.75

    private var windowStart: UInt64
    /// Time blocked in the current window.
    private var idle: UInt64 = 0
    /// The busy share of the last complete window.
    private var busy = 0.0
    /// Over about how long ``averageBusyFraction(now:)`` averages the window shares (0: no
    /// average), and the average (#0222).
    let averageTime: UInt64
    private var average = 0.0

    init(now: UInt64 = Libc.uptimeNanoseconds(), averageTime: UInt64 = 0) {
        windowStart = now
        self.averageTime = averageTime
    }

    /// The loop was blocked from `start` to `end`.
    @inline(__always)
    func idled(from start: UInt64, to end: UInt64) {
        idle &+= end &- max(start, windowStart)
    }

    /// The loop's recent busy share, between 0 and 1. Starts a new window when the current
    /// one is complete.
    func busyFraction(now: UInt64) -> Double {
        let elapsed = now &- windowStart
        guard elapsed >= Self.minimum else { return busy }
        let current = idle >= elapsed ? 0 : Double(elapsed - idle) / Double(elapsed)
        guard elapsed >= Self.window else { return max(busy, current) }
        busy = current
        if averageTime > 0 {
            let weight = min(1, Double(elapsed) / Double(averageTime))
            average += weight * (current - average)
        }
        windowStart = now
        idle = 0
        return busy
    }

    /// The busy share averaged over about ``averageTime`` (#0222): each complete window weighs
    /// by its length, so a short burst of work (a QUIC handshake is a few hundred µs) moves it
    /// only a little. Completes the current window when it is due, like ``busyFraction(now:)``.
    func averageBusyFraction(now: UInt64) -> Double {
        _ = busyFraction(now: now)
        return average
    }
}

/// `kevent(2)` used only to wait (no changes): until an event arrives or `timeout` (ns) passes;
/// with no timeout, until an event arrives; with 0, only for events that are already pending.
private func waitForEvents(_ kq: Int32, _ list: UnsafeMutablePointer<Darwin.kevent>?, _ count: Int32, timeout: UInt64?) -> Int32 {
    guard let timeout else { return kevent(kq, nil, 0, list, count, nil) }
    var limit = timespec(tv_sec: Int(timeout / 1_000_000_000), tv_nsec: Int(timeout % 1_000_000_000))
    return kevent(kq, nil, 0, list, count, &limit)
}
#else
/// epoll flags as `UInt32` (Glibc imports them as an enum, Musl as integers).
private enum Epoll {
    #if canImport(Glibc)
    static let in_ = EPOLLIN.rawValue, out = EPOLLOUT.rawValue, rdhup = EPOLLRDHUP.rawValue
    static let hup = EPOLLHUP.rawValue, err = EPOLLERR.rawValue, et = EPOLLET.rawValue
    static let exclusive = UInt32(1) << 28   // EPOLLEXCLUSIVE (Linux 4.5)
    #else
    static let in_ = UInt32(truncatingIfNeeded: EPOLLIN), out = UInt32(truncatingIfNeeded: EPOLLOUT)
    static let rdhup = UInt32(truncatingIfNeeded: EPOLLRDHUP), hup = UInt32(truncatingIfNeeded: EPOLLHUP)
    static let err = UInt32(truncatingIfNeeded: EPOLLERR), et = UInt32(truncatingIfNeeded: EPOLLET)
    static let exclusive = UInt32(1) << 28   // EPOLLEXCLUSIVE (Linux 4.5)
    #endif
}

/// An epoll instance and the thread that waits on it: the Linux backend of the BSD socket
/// transport (#0155), with the same contract as the kqueue loop on Apple platforms.
///
/// Each descriptor is registered **once**, edge-triggered (`EPOLLET`) for both directions, on
/// its first wait; later waits make no system call. A readiness edge wakes the waiting task, or,
/// when none waits, is remembered by the target (``SocketCore``) and consumed by the next wait,
/// so no edge is lost between `EAGAIN` and parking. Waiters always retry their system call, so
/// a stale edge costs one extra `EAGAIN`.
///
/// Ownership: registering retains the target (`epoll_event.data.ptr`). ``unregister(fd:target:)``
/// removes the descriptor before it is closed and queues the release for the loop thread, which
/// performs it after the batch it is processing, so an event fetched before the removal can
/// never reach a freed target. On the loop thread itself (the usual case: the connection's task
/// runs there) the release is queued without a lock or a wake-up (#0192); from another thread
/// it takes a lock and an `eventfd` wakes the loop.
///
/// `SIGPIPE` is ignored process-wide when the loops start: Linux has no `SO_NOSIGPIPE`, and
/// `write(2)`/`sendfile(2)` on a reset connection would otherwise kill the server.
///
/// ## Task executor (#0173)
///
/// The loop is also a `TaskExecutor`. A connection's task runs with a preference for its
/// socket's loop (``BSDSocketTransport/preferredTaskExecutor``), so when a readiness edge
/// resumes it, the job lands in this loop's run queue (``LoopRunQueue``, thread-confined for
/// jobs from the loop's own thread) and runs on the loop thread right after the batch of
/// events, instead of being handed to a libdispatch worker. Each request then stays on one
/// thread from `epoll_wait` to `write`: no worker wake-up (a futex and a context switch per
/// request) and no cross-core cache misses. There is one loop per core, like nginx's workers.
/// Jobs enqueued from other threads (an accept task starting, shutdown) wake the loop with the
/// eventfd.
final class BSDEventLoop: TaskExecutor, Sendable {
    let epfd: Int32
    private let wakeFD: Int32
    private let runQueue: LoopRunQueue
    /// Releases queued from other threads, and a hint that there are some.
    private let pendingReleases = Mutex<[Unmanaged<KQueueTarget>]>([])
    private let releasesPending = Atomic<Bool>(false)
    /// Releases queued on the loop thread (thread-confined).
    private let localReleases = LocalReleases()

    private final class LocalReleases: @unchecked Sendable {
        // @unchecked: touched only by the loop thread.
        var list: [Unmanaged<KQueueTarget>] = []
    }

    fileprivate init(index: Int) {
        epfd = epoll_create1(Int32(EPOLL_CLOEXEC))
        precondition(epfd >= 0, "epoll_create1() failed: errno \(errno)")
        wakeFD = eventfd(0, Int32(EFD_CLOEXEC | EFD_NONBLOCK))
        precondition(wakeFD >= 0, "eventfd() failed: errno \(errno)")
        runQueue = LoopRunQueue(index: index)
        var wake = epoll_event()
        wake.events = Epoll.in_
        wake.data.ptr = nil
        precondition(epoll_ctl(epfd, EPOLL_CTL_ADD, wakeFD, &wake) == 0, "epoll_ctl(eventfd) failed: errno \(errno)")
        let epfd = self.epfd, wakeFD = self.wakeFD
        let thread = Thread { [self] in   // the loops live as long as the process
            var events = [epoll_event](repeating: epoll_event(), count: 128)
            let readMask = Epoll.in_ | Epoll.rdhup | Epoll.hup | Epoll.err
            let writeMask = Epoll.out | Epoll.hup | Epoll.err
            let runQueue = self.runQueue
            let localReleases = self.localReleases
            let executor = self.asUnownedTaskExecutor()
            var releases: [Unmanaged<KQueueTarget>] = []
            let timers = LoopTimers()   // this loop's timeouts (#0187)
            WorkerThread.register(index)
            timers.install()
            while true {
                // Block only when no job is queued (and at most until a timer may be due);
                // otherwise just collect ready events.
                let block = runQueue.prepareToBlock()
                var timeout: Int32 = 0
                if block {
                    // Milliseconds, rounded up so a wake is never early.
                    timeout = timers.timeout().map { Int32(min(($0 + 999_999) / 1_000_000, 1 << 30)) } ?? -1
                }
                let count = events.withUnsafeMutableBufferPointer { buffer in
                    epoll_wait(epfd, buffer.baseAddress!, Int32(buffer.count), timeout)
                }
                if block { runQueue.didWake() }
                if count < 0 {
                    if errno == EINTR { continue }
                    fatalError("epoll_wait() failed: errno \(errno)")
                }
                for i in 0..<Int(count) {
                    guard let ptr = events[i].data.ptr else {
                        var value: UInt64 = 0
                        _ = read(wakeFD, &value, 8)
                        continue
                    }
                    let target = Unmanaged<KQueueTarget>.fromOpaque(ptr).takeUnretainedValue()
                    let fired = events[i].events
                    if fired & readMask != 0 { target.eventFired(filter: EventFilter.read) }
                    if fired & writeMask != 0 { target.eventFired(filter: EventFilter.write) }
                }
                // Releases queued before this point belong to descriptors removed before the
                // next `epoll_wait`, so no later batch can name them.
                swap(&releases, &localReleases.list)
                if self.releasesPending.load(ordering: .relaxed),
                   self.releasesPending.exchange(false, ordering: .acquiringAndReleasing) {
                    self.pendingReleases.withLock { list in
                        releases.append(contentsOf: list)
                        list.removeAll(keepingCapacity: true)
                    }
                }
                for target in releases { target.release() }
                releases.removeAll(keepingCapacity: true)
                timers.fireDue()
                // Run what the events and timers resumed (and what other threads queued).
                runQueue.runJobs(on: executor)
            }
        }
        thread.name = "sws.epoll.loop.\(index)"
        thread.stackSize = 256 * 1024
        thread.start()
    }

    /// Makes sure `fd` is registered, so a readiness edge in `filter`'s direction will call
    /// `target.eventFired(filter:)`. Returns 0, or the `errno` when registering failed.
    func arm(fd: Int32, filter: Int16, target: KQueueTarget) -> Int32 {
        guard target.epollRegistered.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged else {
            return 0
        }
        var event = epoll_event()
        // An exclusive registration (a listening socket every loop's acceptor waits on, #0209)
        // takes only the flags `EPOLLEXCLUSIVE` allows.
        event.events = target.wakesExclusively ? Epoll.in_ | Epoll.et | Epoll.exclusive
                                               : Epoll.in_ | Epoll.out | Epoll.rdhup | Epoll.et
        event.data.ptr = Unmanaged.passRetained(target).toOpaque()
        while epoll_ctl(epfd, EPOLL_CTL_ADD, fd, &event) != 0 {
            let code = errno
            if code == EINTR { continue }
            Unmanaged.passUnretained(target).release()
            target.epollRegistered.store(false, ordering: .releasing)
            return code
        }
        return 0
    }

    /// Nothing to remove: registrations are per descriptor and end in ``unregister(fd:target:)``.
    /// Returns true (the caller has nothing more to release).
    @discardableResult
    func disarm(fd: Int32, filter: Int16, target: KQueueTarget) -> Bool { true }

    /// Removes `fd` from the epoll instance before it is closed and releases the registration's
    /// retain on the loop thread.
    func unregister(fd: Int32, target: KQueueTarget) {
        guard target.epollRegistered.exchange(false, ordering: .acquiringAndReleasing) else { return }
        _ = epoll_ctl(epfd, EPOLL_CTL_DEL, fd, nil)
        if runQueue.isLoopThread {
            // Released after the next batch of events; this thread is the only one that
            // fetches them.
            localReleases.list.append(Unmanaged.passUnretained(target))
            return
        }
        pendingReleases.withLock { $0.append(Unmanaged.passUnretained(target)) }
        releasesPending.store(true, ordering: .releasing)
        var one: UInt64 = 1
        _ = write(wakeFD, &one, 8)
    }

    // MARK: TaskExecutor

    func enqueue(_ job: consuming ExecutorJob) {
        guard runQueue.enqueue(UnownedJob(job)) == .wake else { return }
        var one: UInt64 = 1
        _ = write(wakeFD, &one, 8)
    }
}
#endif

// MARK: - Socket helpers

enum BSDSocket {
    /// Sets a socket option, returning `errno` on failure.
    @discardableResult
    static func setOption(_ fd: Int32, _ level: Int32, _ name: Int32, _ value: Int32) -> Int32 {
        var value = value
        return setsockopt(fd, level, name, &value, socklen_t(MemoryLayout<Int32>.size)) == 0 ? 0 : errno
    }

    static func setNonBlocking(_ fd: Int32) -> Int32 {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0 else { return errno }
        if flags & O_NONBLOCK != 0 { return 0 }
        return fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 ? 0 : errno
    }

    /// Per-connection options: no `SIGPIPE`, `TCP_NODELAY` and keep-alive per `configuration`.
    static func configureConnection(_ fd: Int32, _ configuration: TCPConfiguration) {
        #if canImport(Darwin)
        setOption(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)   // Linux: SIGPIPE is ignored instead
        #endif
        if configuration.noDelay { setOption(fd, Int32(IPPROTO_TCP), TCP_NODELAY, 1) }
        if let keepAlive = configuration.keepAlive {
            setOption(fd, SOL_SOCKET, SO_KEEPALIVE, 1)
            #if canImport(Darwin)
            setOption(fd, Int32(IPPROTO_TCP), TCP_KEEPALIVE, Int32(keepAlive.idle))
            #else
            setOption(fd, Int32(IPPROTO_TCP), TCP_KEEPIDLE, Int32(keepAlive.idle))
            #endif
            setOption(fd, Int32(IPPROTO_TCP), TCP_KEEPINTVL, Int32(keepAlive.interval))
            setOption(fd, Int32(IPPROTO_TCP), TCP_KEEPCNT, Int32(keepAlive.count))
        }
    }

    /// A numeric IPv4 or IPv6 socket address, or `nil` when `host` is not numeric. This
    /// transport does not resolve names.
    static func address(host: String, port: UInt16) -> sockaddr_storage? {
        var storage = sockaddr_storage()
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            withUnsafeMutableBytes(of: &storage) { raw in
                let sin = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self)
                #if canImport(Darwin)
                sin.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif
                sin.pointee.sin_family = sa_family_t(AF_INET)
                sin.pointee.sin_port = port.bigEndian
                sin.pointee.sin_addr = v4
            }
            return storage
        }
        var v6 = in6_addr()
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        if inet_pton(AF_INET6, bare, &v6) == 1 {
            withUnsafeMutableBytes(of: &storage) { raw in
                let sin6 = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in6.self)
                #if canImport(Darwin)
                sin6.pointee.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                #endif
                sin6.pointee.sin6_family = sa_family_t(AF_INET6)
                sin6.pointee.sin6_port = port.bigEndian
                sin6.pointee.sin6_addr = v6
            }
            return storage
        }
        return nil
    }

    static func length(of storage: sockaddr_storage) -> socklen_t {
        socklen_t(storage.ss_family == sa_family_t(AF_INET6)
                  ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
    }

    /// The numeric host and port of an IPv4 or IPv6 socket address. IPv4 hosts fit in a small
    /// (inline) `String`, so this does not allocate for them.
    static func transportAddress(_ storage: sockaddr_storage) -> TransportAddress? {
        withUnsafeBytes(of: storage) { raw -> TransportAddress? in
            var text = (Int64(0), Int64(0), Int64(0), Int64(0), Int64(0), Int64(0), Int64(0), Int64(0))
            return withUnsafeMutableBytes(of: &text) { out -> TransportAddress? in
                let chars = out.baseAddress!.assumingMemoryBound(to: CChar.self)
                switch Int32(storage.ss_family) {
                case AF_INET:
                    let sin = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self)
                    var address = sin.pointee.sin_addr
                    guard inet_ntop(AF_INET, &address, chars, socklen_t(out.count)) != nil else { return nil }
                    return TransportAddress(host: String(cString: chars), port: UInt16(bigEndian: sin.pointee.sin_port))
                case AF_INET6:
                    let sin6 = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in6.self)
                    var address = sin6.pointee.sin6_addr
                    guard inet_ntop(AF_INET6, &address, chars, socklen_t(out.count)) != nil else { return nil }
                    return TransportAddress(host: String(cString: chars), port: UInt16(bigEndian: sin6.pointee.sin6_port))
                default:
                    return nil
                }
            }
        }
    }

    static func localAddress(_ fd: Int32) -> TransportAddress? {
        var storage = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let result = withUnsafeMutablePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return result == 0 ? transportAddress(storage) : nil
    }
}

extension TransportError {
    /// Maps a socket `errno` to the transport vocabulary (the same mapping as for NW's POSIX
    /// errors).
    init(errno code: Int32) {
        switch code {
        case ECONNRESET, EPIPE, ECONNABORTED, ENOTCONN, ENETRESET:
            self = .connectionReset
        case ETIMEDOUT:
            self = .timedOut
        case ECANCELED, EBADF:
            self = .closed
        default:
            self = .failed(code: code)
        }
    }
}
