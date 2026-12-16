# Blocking work

How to run code that blocks a thread (file syscalls, C/C++ libraries, synchronous Objective-C APIs) without stalling an event loop.

Relevant issues: #0173, #0187, #0192, #0205.

## Rules

1. Never block on an event loop thread. Run blocking code through `runBlocking`. On Linux the ngtcp2 QUIC engine thread is an event loop too (#0191): HTTP/3 handlers run on it, and a handler that blocks stalls every QUIC connection of that engine, its packets, acknowledgements and timers included.
2. Never use `withTaskExecutorPreference` to offload blocking work. See [Why not the scoped form](#why-not-the-scoped-form).
3. Build the `blocking { }` handler API on `runBlocking`. Do not expose the scoped form to handlers.
4. Do not use `DispatchQueue` for this. `AGENTS.md` rules it out.
5. Use `runBlocking` only where a call can actually block, such as a cache miss. Never call it on every request: each call costs a thread handoff and takes the pool's shared lock.
6. The pool's queue is shared by all connections, so rule 5 of `docs/PRIORITY.md` applies. Get the owner's approval and run a contention benchmark before merging.

## In Photon (#0205)

| Piece | Where |
|---|---|
| `BlockingPool` (a `TaskExecutor` over plain pthreads, one `pthread_mutex_t` + condition queue) | `Sources/HTTPCore/BlockingPool.swift` |
| `runBlocking(on:_:)` (package) | same file |
| `blocking(on:_:)`, the public handler API built on `runBlocking` | same file; documented in [the guide](guide/dynamic-sites.md#blocking-calls-in-handlers) |
| StaticFiles: a miss, a revalidation, and every lookup with the cache off (`realpath`, `stat`, `open`, `fstat`, small-file and sidecar reads, precompression) | `StaticFiles.respondOffloadingMisses(to:)`, used by `handle`; a hit (front table or shard) answers inline with no hop, and so does a `404` the thread found less than a revalidation interval ago (a negative front entry, #0207) |
| `pread` of a piece (at least `FileRegion.blockingReadSize`, 128 KiB) of a `FileRegion` longer than `FileRegion.inlineReadLimit` (256 KiB) **that is not in the page cache** (#0207) | `FileRegion.read(at:count:into:)`, used by `sendFileByReading` (TLS, HTTP/3 and other transports without `sendfile`), HTTP/2 `sendFile` and Compression's file writer. Linux tries `preadv2(..., RWF_NOWAIT)` inline first and goes to the pool only on `EAGAIN`. Apple platforms have no `RWF_NOWAIT` (and `mincore` needs an `mmap`/`munmap` per check, which take the process-wide VM map lock), so each thread remembers the ranges it read through the pool in the last 30 s (`RecentReads`, a per-`ThreadIndex` row) and reads those inline |
| Stays inline | cache hits, remembered 404s, page-cache `sendfile` on the BSD transport, regions up to 256 KiB, page-cache hits of longer regions |

Thread identity in tests uses `WorkerThread.current` (the loops) and `BlockingPool.current` (thread-specific data). Tests: `Tests/NetworkTransportTests/BlockingPoolTests.swift` (the required table below, on a real event loop) and `Tests/StaticFilesTests/BlockingMissTests.swift`.

Photon does not enable `NonisolatedNonsendingByDefault`, so the suite has not been run with it.

## Use this

```swift
/// Runs blocking work on `executor` while the calling task waits.
/// The caller resumes on its own executor.
func runBlocking<T: Sendable, E: Error>(
    on executor: any TaskExecutor = BlockingPool.shared,
    _ work: @escaping @Sendable () throws(E) -> T
) async throws(E) -> T {
    let result = await withTaskGroup(of: Result<T, E>.self) { group in
        group.addTask(executorPreference: executor) { Result(catching: work) }
        return await group.next()!
    }
    return try result.get()
}
```

The work runs in a child task that prefers the pool. The parent's preference never changes, so it resumes on its own loop.

```swift
let file = try await runBlocking { try CachedFile.open(path) }
```

Keep these parts of the signature:

- `work` is **synchronous**. An async closure could suspend and continue on another executor.
- `work` is **`@Sendable`**. This prevents it from inheriting the caller's actor isolation.
- `T` is **`Sendable`**. Create and use non-Sendable C or Objective-C objects entirely inside the closure, then return a Sendable value.

## The pool

Reference implementation. Adapt it to Photon's existing lock and thread helpers if it has them.

```swift
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A fixed set of threads that are allowed to block. Lives for the whole process.
final class BlockingPool: TaskExecutor, @unchecked Sendable {
    static let shared = BlockingPool(threads: 4)

    // `jobs` and `head` are protected by `mutex`.
    private let mutex = UnsafeMutablePointer<pthread_mutex_t>.allocate(capacity: 1)
    private let condition = UnsafeMutablePointer<pthread_cond_t>.allocate(capacity: 1)
    private var jobs: [UnownedJob] = []
    private var head = 0

    init(threads: Int) {
        precondition(threads > 0)
        pthread_mutex_init(mutex, nil)
        pthread_cond_init(condition, nil)
        for _ in 0..<threads { startWorker() }
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        pthread_mutex_lock(mutex)
        jobs.append(job)
        pthread_cond_signal(condition)
        pthread_mutex_unlock(mutex)
    }

    private func startWorker() {
        // Each worker retains the pool, so it is never deallocated.
        let context = Unmanaged.passRetained(self).toOpaque()
        #if canImport(Darwin)
        var thread: pthread_t?
        let status = pthread_create(&thread, nil, { context in
            Unmanaged<BlockingPool>.fromOpaque(context).takeUnretainedValue().runWorker()
        }, context)
        if let thread { pthread_detach(thread) }
        #else
        var thread = pthread_t()
        let status = pthread_create(&thread, nil, { context in
            Unmanaged<BlockingPool>.fromOpaque(context!).takeUnretainedValue().runWorker()
        }, context)
        if status == 0 { pthread_detach(thread) }
        #endif
        precondition(status == 0, "pthread_create failed: \(status)")
    }

    private func runWorker() -> Never {
        while true {
            nextJob().runSynchronously(on: asUnownedTaskExecutor())
        }
    }

    private func nextJob() -> UnownedJob {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        while head == jobs.count { pthread_cond_wait(condition, mutex) }
        let job = jobs[head]
        head += 1
        if head == jobs.count {
            jobs.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 1024, head * 2 >= jobs.count {
            jobs.removeFirst(head)
            head = 0
        }
        return job
    }
}
```

**Size:** Photon's default is four threads (`BlockingPool.defaultThreadCount`), set with `BlockingPool.configureShared(threads:)` before first use or `PHOTON_BLOCKING_THREADS` for `photon` and `sws-bench serve`. Measured in #0205 on a 12-core M4 Pro: a storm of `404` misses, every request through the pool, saturated the load client with 2 to 4 threads; more threads gained nothing measurable (the machine was shared, load average 8 to 50, so only large differences count). More threads help only when calls really block, such as a cold disk or a network file system. With N threads, N slow calls make all other blocking work wait. Choose the size from a benchmark. If one library can block for a long time, give it its own pool and pass it as `on:`.

**Deadlock:** never wait synchronously inside `work` for something that needs the same pool. Once every thread is waiting, nothing can finish.

**Availability:** `TaskExecutor` requires macOS 15 or iOS 18 on Apple platforms.

## Why not the scoped form

```swift
// Do not do this.
let file = try await withTaskExecutorPreference(BlockingPool.shared) {
    try CachedFile.open(path)
}
```

It works from nonisolated code but fails from actors, with no compiler warning:

| Caller | Scoped form | `runBlocking` |
|---|---|---|
| Nonisolated, on its loop | Runs on pool, returns to loop | Same |
| Default actor, closure does not use `self` | Runs on pool, but **the code after it can stay on the pool thread** | Runs on pool, returns to loop |
| Actor, closure uses `self` | **Never leaves the caller's thread, and blocks it** | Runs on pool, returns to the caller's executor |
| `@MainActor` | **Never leaves the main actor, and blocks it** | Runs on pool, returns to the main actor |

There are two causes:

- The closure can inherit the caller's actor isolation, and isolation takes precedence over a task executor preference. Adding a reference to `self` is enough to change where it runs.
- Ending the scope restores the preference but does not itself move the task. The task moves only at its next executor switch.

The second case is a data race in Photon. The `LoopRunQueue` local list and the timer wheel (#0187) have no lock because only their loop's thread touches them.

**How this was tested:** Swift 6.1.3 on Linux x86_64, debug and `-O` builds, one-thread loop executor, four-thread pool. The nonisolated cases ran 20,000 times each and the actor cases only a few times. This was a standalone program, not Photon. macOS was not tested.

## Behavior to know about

- **Cancellation:** `Task.isCancelled` works inside `work`, but cancellation cannot interrupt a blocking syscall. The caller waits until `work` returns. For long jobs, check `Task.isCancelled` between steps.
- **Task-locals:** available inside `work`.
- **Cost:** about 30 to 36 µs per round trip on a two-core test VM. The scoped form took 27 to 33 µs, so it has no meaningful speed advantage. Measure again on real hardware.

## Required tests (#0205)

Identify threads by `pthread_self()` or thread-specific data, not by name. On Linux, new threads inherit their creator's name, so names can give false results.

Run each test in debug and release builds, and repeat it enough times to catch intermittent failures.

| Test | Assert |
|---|---|
| Nonisolated connection task | `work` runs on a pool thread. The next line runs on the original loop thread. |
| `work` throws | The error arrives with its type intact, and the next line runs on the loop thread. |
| Default actor, closure captures `self` | `work` runs on a pool thread. The next line runs on the loop thread. |
| `@MainActor` caller | `work` does not run on the main thread. |
| Loop stays responsive | While `work` blocks, another task on the same loop makes progress. |
| Pool saturated | With more blocking calls than threads, all of them finish and the loop stays responsive. |
| Cancellation | Cancelling the caller makes `Task.isCancelled` true inside `work`. |
| Task-locals | A value set by the caller is readable inside `work`. |

Follow the approach in `connectionTaskStaysOnItsEventLoop` for the loop thread checks.

If Photon enables the `NonisolatedNonsendingByDefault` upcoming feature (Swift 6.2 or later), run the whole suite with it on. It changes where nonisolated async functions run, and this design has not been tested with it.

## Review checklist

- [ ] No blocking call is reachable from a loop thread except through `runBlocking`.
- [ ] No `withTaskExecutorPreference` is used for offloading.
- [ ] `runBlocking` is not called on the per-request fast path.
- [ ] `work` does not touch per-loop state (`LoopRunQueue` local list, timer wheel).
- [ ] The required tests pass in debug and release builds.
- [ ] The contention benchmark is attached and the owner has approved the shared queue.
