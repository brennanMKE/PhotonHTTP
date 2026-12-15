import Foundation
@testable import HTTPCore
import Synchronization
import Testing

/// Runs `body` on a new thread (a thread of its own, so a shard of its own) and returns its result.
func onNewThread<R: Sendable>(_ body: @escaping @Sendable () -> R) async -> R {
    await withCheckedContinuation { continuation in
        let thread = Thread { continuation.resume(returning: body()) }
        thread.start()
    }
}

/// Per-shard state (#0190): `ShardIndex`, `PerShard` and the per-shard `ShutdownSignal`.
@Suite struct ShardsTests {
    @Test func aThreadKeepsItsShardAndThreadsGetTheirOwn() async {
        let first = await onNewThread { (ShardIndex.current, ShardIndex.current) }
        #expect(first.0 == first.1)
        #expect((WorkerThread.capacity..<ShardIndex.count).contains(first.0))
        var seen = Set<Int>()
        for _ in 0..<8 { seen.insert(await onNewThread { ShardIndex.current }) }
        #expect(seen.count == 8)
    }

    @Test func aWorkerThreadIsItsOwnShard() async {
        let index = await onNewThread { () -> Int in
            WorkerThread.register(WorkerThread.capacity - 1)
            return ShardIndex.current
        }
        #expect(index == WorkerThread.capacity - 1)
    }

    /// Opened on one thread and closed on another: the shards' counts go negative and positive,
    /// and only their sum is the open count.
    @Test func countsAddedOnOneShardAndRemovedOnAnotherSumToTheTruth() async {
        let counts = PerShard { 0 }
        await onNewThread { for _ in 0..<5 { counts.withCurrent { $0 += 1 } } }
        await onNewThread { for _ in 0..<3 { counts.withCurrent { $0 -= 1 } } }
        #expect(counts.reduce(0) { $0 += $1 } == 2)
        var nonZero = 0
        counts.forEach { if $0 != 0 { nonZero += 1 } }
        #expect(nonZero == 2)
        counts.forEach { $0 = 0 }
        #expect(counts.reduce(0) { $0 += $1 } == 0)
    }

    @Test func concurrentAddsFromManyTasksAreAllCounted() async {
        let counts = PerShard { 0 }
        await withTaskGroup { group in
            for _ in 0..<64 {
                group.addTask { for _ in 0..<1_000 { counts.withCurrent { $0 += 1 } } }
            }
        }
        #expect(counts.reduce(0) { $0 += $1 } == 64_000)
    }

    @Test(.timeLimit(.minutes(1)))
    func perShardSignalWakesEveryWaiter() async {
        let signal = ShutdownSignal(perShard: true)
        let woken = Atomic<Int>(0)
        await withTaskGroup { group in
            for _ in 0..<200 {
                group.addTask {
                    await signal.wait()
                    if signal.isTriggered { woken.add(1, ordering: .relaxed) }
                }
            }
            // Waiters on threads of their own register on shards of their own.
            for _ in 0..<4 {
                group.addTask {
                    await onNewThread { _ = ShardIndex.current }
                    await signal.wait()
                    if signal.isTriggered { woken.add(1, ordering: .relaxed) }
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
            signal.trigger()
            signal.trigger()   // idempotent
        }
        #expect(woken.load(ordering: .relaxed) == 204)
        await signal.wait()   // after the trigger: returns at once
        #expect(signal.isTriggered)
    }

    @Test(.timeLimit(.minutes(1)))
    func perShardSignalWaitEndsWhenItsTaskIsCancelled() async {
        let signal = ShutdownSignal(perShard: true)
        let task = Task { await signal.wait() }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        await task.value
        #expect(!signal.isTriggered)
        // The cancelled waiter left its shard: triggering later resumes nothing twice.
        signal.trigger()
        #expect(signal.isTriggered)
    }
}
