import Foundation
import HTTPCore
import Testing
@testable import Compression

/// Runs jobs on one dedicated thread registered as a ``WorkerThread``, like an epoll loop.
final class CompressionTestWorker: TaskExecutor, @unchecked Sendable {
    // @unchecked: `jobs` is guarded by `condition`.
    static let index = WorkerThread.capacity - 2
    static let shared = CompressionTestWorker()

    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []

    private init() {
        let thread = Thread { [self] in
            WorkerThread.register(Self.index)
            let executor = asUnownedTaskExecutor()
            while true {
                condition.lock()
                while jobs.isEmpty { condition.wait() }
                let batch = jobs
                jobs.removeAll()
                condition.unlock()
                for job in batch { job.runSynchronously(on: executor) }
            }
        }
        thread.start()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }
}

/// #0194, #0207: every thread reuses encoders from its own row; there is no shared list.
@Suite(.timeLimit(.minutes(1))) struct EncoderPoolTests {
    @Test func workerThreadReusesItsOwnEncoders() async throws {
        let pool = EncoderPool(coding: .gzip, level: 6, capacity: 16)
        #expect(pool.workerCapacity == 4)
        let (reused, kept) = await withTaskExecutorPreference(CompressionTestWorker.shared) { () -> (Bool, Int?) in
            precondition(WorkerThread.current == CompressionTestWorker.index)
            let first = pool.take()!
            pool.recycle(first)
            let second = pool.take()!
            let reused = first === second
            // More returned than a row keeps: the extras are freed.
            let many = (0..<6).map { _ in pool.take()! }
            for encoder in many { pool.recycle(encoder) }
            pool.recycle(second)
            return (reused, pool.threadIdleCount)
        }
        #expect(reused)
        #expect(kept == 4)
    }

    /// #0207: a thread that is not a worker (Network.framework's queues, the global pool) has
    /// its own row too, and does not see the worker's encoders.
    @Test func otherThreadsUseTheirOwnRows() async throws {
        let pool = EncoderPool(coding: .gzip, level: 6, capacity: 16)
        let workerEncoder = await withTaskExecutorPreference(CompressionTestWorker.shared) { () -> ObjectIdentifier in
            let encoder = pool.take()!
            pool.recycle(encoder)
            return ObjectIdentifier(encoder)
        }
        let result = await Self.onOwnThread { () -> (Int?, Bool, Bool, Int?) in
            let before = pool.threadIdleCount
            let encoder = pool.take()!
            let fromWorker = ObjectIdentifier(encoder) == workerEncoder
            pool.recycle(encoder)
            let again = pool.take()!
            return (before, fromWorker, again === encoder, pool.threadIdleCount)
        }
        #expect(result.0 == 0)
        #expect(!result.1)
        #expect(result.2)
        #expect(result.3 == 0)
    }

    /// Runs `body` on a new thread of its own (not a worker) and returns its result.
    static func onOwnThread<R: Sendable>(_ body: @escaping @Sendable () -> R) async -> R {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                precondition(WorkerThread.current == nil && ThreadIndex.current != nil)
                continuation.resume(returning: body())
            }
            thread.start()
        }
    }
}
