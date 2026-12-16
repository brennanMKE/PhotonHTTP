#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// A fixed set of plain threads that are allowed to block, as a `TaskExecutor` (#0205,
/// docs/BLOCKING-WORK.md). Work reaches it only through ``runBlocking(on:_:)`` (and the
/// handler API ``blocking(on:_:)``), never through `withTaskExecutorPreference`.
///
/// Event loop threads (one per core, #0173, #0192) and the cooperative pool's threads must
/// never block: a blocked loop stalls every connection on it. Blocking calls (a cache miss's
/// `open`/`fstat`/read, a large `pread`, a C library, handler code) run here instead while the
/// calling task is suspended, and the caller resumes on its own executor.
///
/// ## Shared queue
///
/// The job queue is one `pthread_mutex_t`-guarded array shared by every connection. That is a
/// shared lock (docs/PRIORITY.md rule 5), so Photon calls the pool only where work can block,
/// never per request: cache hits, page-cache `sendfile` and small reads stay inline, which keeps
/// the queue O(misses). The contention benchmark is in issues/0205.md.
///
/// A pool lives for the whole process: each worker thread retains it.
public final class BlockingPool: TaskExecutor, @unchecked Sendable {
    // @unchecked: `jobs`, `head` and `enqueued` are guarded by `mutex`; the rest is immutable.
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    private var jobs: [UnownedJob] = []
    private var head = 0
    private var enqueued = 0

    /// Number of worker threads.
    public let threadCount: Int

    /// The default thread count of ``shared``: 4. Measured in #0205 on a 12-core Mac: a storm
    /// of cache misses (`404`s, every request through the pool) gained nothing past 2 to 4
    /// threads, because the misses are fast. More threads help only when calls really block
    /// (a cold disk, a network file system); raise it there with ``configureShared(threads:)``
    /// or `PHOTON_BLOCKING_THREADS`. Idle threads cost only their stacks.
    public static let defaultThreadCount = 4

    /// The process-wide pool that ``runBlocking(on:_:)`` and ``blocking(on:_:)`` use by
    /// default. Its size is fixed by its first use: ``configureShared(threads:)`` before that,
    /// else ``defaultThreadCount``.
    public static var shared: BlockingPool { sharedPool }

    private static let sharedPool = BlockingPool(threads: sharedRequest.withLock { request in
        request.started = true
        return request.threads ?? defaultThreadCount
    })

    // Taken at startup only: by `configureShared` and once when `shared` is first used.
    private static let sharedRequest = Mutex<(threads: Int?, started: Bool)>((nil, false))

    /// Sets the thread count of ``shared``. Call it at startup, before anything uses the pool.
    /// Returns false (and changes nothing) once the shared pool has started.
    @discardableResult
    public static func configureShared(threads: Int) -> Bool {
        precondition(threads > 0, "BlockingPool needs at least one thread")
        return sharedRequest.withLock { request in
            guard !request.started else { return false }
            request.threads = threads
            return true
        }
    }

    /// Starts `threads` worker threads, which run for the rest of the process.
    public init(threads: Int) {
        precondition(threads > 0, "BlockingPool needs at least one thread")
        threadCount = threads
        pthread_mutex_init(mutex, nil)
        pthread_cond_init(condition, nil)
        for _ in 0..<threads { startWorker() }
    }

    public func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        pthread_mutex_lock(mutex)
        jobs.append(job)
        enqueued &+= 1
        pthread_cond_signal(condition)
        pthread_mutex_unlock(mutex)
    }

    /// Jobs enqueued so far (tests and diagnostics: proves a cache hit made no hop). A job is
    /// one run of a task on the pool; a ``runBlocking(on:_:)`` call is at least one.
    package var enqueuedJobs: Int {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return enqueued
    }

    /// The pool whose worker is the calling thread, or `nil` (tests: thread identity through
    /// thread-specific data, not names, which Linux threads inherit from their creator).
    package static var current: BlockingPool? {
        guard let value = pthread_getspecific(threadKey) else { return nil }
        return Unmanaged<BlockingPool>.fromOpaque(value).takeUnretainedValue()
    }

    private static let threadKey: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, nil) == 0, "pthread_key_create failed")
        return key
    }()

    private func startWorker() {
        // Each worker retains the pool, so it is never deallocated.
        let context = Unmanaged.passRetained(self).toOpaque()
        #if canImport(Darwin) || canImport(Musl)
        var thread: pthread_t?   // a pointer type here (#0182); an integer on glibc
        #else
        var thread = pthread_t()
        #endif
        let result = pthread_create(&thread, nil, { context in
            #if canImport(Darwin)
            let pool = Unmanaged<BlockingPool>.fromOpaque(context).takeUnretainedValue()
            #else
            let pool = Unmanaged<BlockingPool>.fromOpaque(context!).takeUnretainedValue()
            #endif
            pool.runWorker()
        }, context)
        precondition(result == 0, "BlockingPool could not start a thread (\(result))")
        #if canImport(Darwin) || canImport(Musl)
        pthread_detach(thread!)
        #else
        pthread_detach(thread)
        #endif
    }

    private func runWorker() -> Never {
        pthread_setspecific(Self.threadKey, Unmanaged.passUnretained(self).toOpaque())
        HandoffProducer.registerThread()   // resumes go back to each loop on a ring of this thread's own (#0209)
        let executor = asUnownedTaskExecutor()
        while true {
            nextJob().runSynchronously(on: executor)
        }
    }

    private func nextJob() -> UnownedJob {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        while head == jobs.count { pthread_cond_wait(condition, mutex) }
        let job = jobs[head]
        head &+= 1
        if head == jobs.count {
            jobs.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 1024, head &* 2 >= jobs.count {
            jobs.removeFirst(head)
            head = 0
        }
        return job
    }
}

/// Runs blocking `work` on `executor` (by default ``BlockingPool/shared``) while the calling
/// task waits, then resumes the caller on its own executor (#0205, docs/BLOCKING-WORK.md).
///
/// `work` runs in a child task that prefers `executor`; the caller's own preference never
/// changes, so a connection task comes back to its event loop. Keep the signature's parts:
/// `work` is synchronous (an async closure could continue elsewhere), `@Sendable` (it cannot
/// inherit the caller's actor isolation) and returns a `Sendable` value.
///
/// Use it only where a call can actually block (a cache miss, a large read), never on every
/// request: each call is a thread hand-off through the pool's shared queue. `work` must not
/// touch per-loop state (the loop's run queue, its timer wheel) and must not wait for other
/// work on the same pool. Cancellation sets `Task.isCancelled` inside `work` but cannot
/// interrupt a blocking system call.
package func runBlocking<T: Sendable, E: Error>(
    on executor: any TaskExecutor = BlockingPool.shared,
    _ work: @escaping @Sendable () throws(E) -> T
) async throws(E) -> T {
    let result = await withTaskGroup(of: Result<T, E>.self) { group in
        group.addTask(executorPreference: executor) { Result(catching: work) }
        return await group.next()!
    }
    return try result.get()
}

/// Runs blocking code from a handler: the only supported way for handler code to block (#0205).
///
/// Handlers run on the server's event loops (one thread per core), and a blocking call there
/// stalls every connection on that loop. Wrap a synchronous file read, a C library call or any
/// other blocking API in `blocking { }`: it runs on a bounded pool of threads set aside for
/// blocking work (``BlockingPool``), and the handler continues on its own loop afterwards.
///
/// ```swift
/// let report = try await blocking { try Report.render(from: path) }
/// ```
///
/// - `work` is synchronous and `@Sendable`; create and use non-`Sendable` objects entirely
///   inside it and return a `Sendable` value. Its error is rethrown with its type intact.
/// - Do not call it for work that cannot block (it costs a thread hand-off), and never wait
///   inside `work` for something that needs the same pool.
/// - Pass a pool of its own as `on:` for a library that can block for a long time, so it cannot
///   hold every thread of the shared pool.
/// - Cancelling the request sets `Task.isCancelled` inside `work`; check it between steps of a
///   long job. Task-local values are readable inside `work`.
public func blocking<T: Sendable, E: Error>(
    on pool: BlockingPool = .shared,
    _ work: @escaping @Sendable () throws(E) -> T
) async throws(E) -> T {
    try await runBlocking(on: pool, work)
}
