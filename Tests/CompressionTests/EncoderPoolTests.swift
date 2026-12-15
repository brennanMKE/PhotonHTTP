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

/// #0194: a worker thread reuses encoders from its own row, without the shared list.
@Suite(.timeLimit(.minutes(1))) struct EncoderPoolTests {
    @Test func workerThreadReusesItsOwnEncoders() async throws {
        let pool = EncoderPool(coding: .gzip, level: 6, capacity: 16)
        #expect(pool.workerCapacity == 4)
        let (reused, kept, sharedIdle) = await withTaskExecutorPreference(CompressionTestWorker.shared) { () -> (Bool, Int?, Int) in
            precondition(WorkerThread.current == CompressionTestWorker.index)
            let first = pool.take()!
            pool.recycle(first)
            let second = pool.take()!
            let reused = first === second
            // More returned than a row keeps: the extras are freed.
            let many = (0..<6).map { _ in pool.take()! }
            for encoder in many { pool.recycle(encoder) }
            pool.recycle(second)
            return (reused, pool.workerIdleCount, pool.idleCount)
        }
        #expect(reused)
        #expect(kept == 4)
        #expect(sharedIdle == 0)
        // Off a worker thread, the shared list is used.
        #expect(pool.workerIdleCount == nil)
        let encoder = pool.take()!
        pool.recycle(encoder)
        #expect(pool.idleCount == 1)
        #expect(pool.take() === encoder)
    }
}
