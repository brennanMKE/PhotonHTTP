import Foundation
import Testing
@testable import HTTPCore

/// A minimal event loop for tests: one thread, a `TaskExecutor`, and a ``LoopTimers`` checked
/// in its wait timeout, the way the kqueue and epoll loops do it.
private final class TestLoop: TaskExecutor, @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []
    private var stopped = false
    /// The loop's wheel (touched only on its thread).
    let timers = LoopTimers()

    init() {
        let thread = Thread { [self] in self.run() }   // exits after stop()
        thread.name = "LoopTimerTests.loop"
        thread.start()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        condition.lock()
        jobs.append(UnownedJob(job))
        condition.signal()
        condition.unlock()
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.signal()
        condition.unlock()
    }

    private func run() {
        timers.install()
        let executor = asUnownedTaskExecutor()
        while true {
            condition.lock()
            if jobs.isEmpty && !stopped {
                if let timeout = timers.timeout() {
                    if timeout > 0 { condition.wait(until: Date(timeIntervalSinceNow: Double(timeout) / 1e9)) }
                } else {
                    condition.wait()
                }
            }
            let batch = jobs
            jobs.removeAll()
            let done = stopped
            condition.unlock()
            if done { return }
            timers.fireDue()
            for job in batch { job.runSynchronously(on: executor) }
        }
    }

    /// Runs `body` on the loop.
    func run<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task(executorPreference: self) { try await body() }.value
    }
}

@Suite("LoopTimer (#0169, #0187)")
struct LoopTimerTests {
    // MARK: Off a loop (timer shards)

    @Test(.timeLimit(.minutes(1)))
    func sleepsForItsDurationOffALoop() async throws {
        let clock = ContinuousClock()
        let elapsed = try await clock.measure { try await LoopTimer.sleep(for: .milliseconds(50)) }
        #expect(elapsed >= .milliseconds(50))
        #expect(elapsed < .milliseconds(1000))
    }

    @Test(.timeLimit(.minutes(1)))
    func zeroAndPastDeadlinesReturnAtOnce() async throws {
        try await LoopTimer.sleep(for: .zero)
        try await LoopTimer.sleep(until: .now - .seconds(1))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationThrowsAtOnce() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { try await LoopTimer.sleep(for: .seconds(60)) }
        try await Task.sleep(for: .milliseconds(20))
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(start.duration(to: clock.now) < .seconds(5))
    }

    @Test(.timeLimit(.minutes(1)))
    func alreadyCancelledTaskThrows() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await LoopTimer.sleep(for: .seconds(60))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// A short sleep added while a long one is pending must wake the shard's thread early.
    @Test(.timeLimit(.minutes(1)))
    func earlierDeadlineIsNotDelayedByALaterOne() async throws {
        let shard = TimerShard()
        let long = Task { try await shard.sleep(for: .seconds(30)) }
        defer { long.cancel() }
        try await Task.sleep(for: .milliseconds(20))
        let clock = ContinuousClock()
        let elapsed = try await clock.measure { try await shard.sleep(for: .milliseconds(30)) }
        #expect(elapsed < .seconds(2))
    }

    /// Many sleeps, most cancelled: the rest still fire.
    @Test(.timeLimit(.minutes(1)))
    func manySleepsMostCancelled() async throws {
        let fired = await withTaskGroup(of: Int?.self) { group in
            for index in 0..<2000 {
                group.addTask {
                    do {
                        try await LoopTimer.sleep(for: .milliseconds(index % 2 == 0 ? 10_000 : 50))
                        return index
                    } catch {
                        return nil
                    }
                }
            }
            var fired = 0
            for await result in group {
                if result != nil { fired += 1 }
                if fired == 1000 { group.cancelAll() }
            }
            return fired
        }
        #expect(fired == 1000)
    }

    /// Cancelled sleeps leave nothing in their shard, and its thread exits once it is idle.
    @Test(.timeLimit(.minutes(1)))
    func shardFreesCancelledSleepsAndItsThread() async throws {
        let shard = TimerShard(idleExit: .milliseconds(100))
        #expect(!shard.isRunning)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<500 { group.addTask { try? await shard.sleep(for: .seconds(60)) } }
            while shard.count < 500 { await Task.yield() }
            #expect(shard.isRunning)
            group.cancelAll()
        }
        #expect(shard.count == 0)
        try await shard.sleep(for: .milliseconds(10))
        let deadline = ContinuousClock.now + .seconds(5)
        while shard.isRunning && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!shard.isRunning)
    }

    // MARK: On a loop (the loop's own wheel)

    @Test(.timeLimit(.minutes(1)))
    func sleepsFireOnTheLoopThread() async throws {
        let loop = TestLoop()
        defer { loop.stop() }
        let (elapsed, onLoop, pending) = try await loop.run {
            let clock = ContinuousClock()
            let elapsed = try await clock.measure { try await LoopTimer.sleep(for: .milliseconds(50)) }
            return (elapsed, LoopTimers.current === loop.timers, LoopTimers.current?.count)
        }
        #expect(elapsed >= .milliseconds(50))
        #expect(elapsed < .milliseconds(1000))
        #expect(onLoop)
        #expect(pending == 0)
    }

    /// Sleeps cancelled from another thread resume at once and leave nothing in the wheel.
    @Test(.timeLimit(.minutes(1)))
    func cancelledLoopSleepsFreeTheirEntries() async throws {
        let loop = TestLoop()
        defer { loop.stop() }
        let tasks = (0..<500).map { _ in
            Task(executorPreference: loop) { try await LoopTimer.sleep(for: .seconds(60)) }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while try await loop.run({ LoopTimers.current!.count }) < 500 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try await loop.run { LoopTimers.current!.count } == 500)
        let clock = ContinuousClock()
        let start = clock.now
        for task in tasks { task.cancel() }
        for task in tasks {
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        #expect(start.duration(to: clock.now) < .seconds(5))
        #expect(try await loop.run { LoopTimers.current!.count } == 0)
    }

    /// Short and long deadlines (beyond one turn of the wheel) mixed on one loop.
    @Test(.timeLimit(.minutes(1)))
    func mixedDeadlinesOnALoop() async throws {
        let loop = TestLoop()
        defer { loop.stop() }
        let order = try await loop.run {
            try await withThrowingTaskGroup(of: Int.self) { group in
                for (index, ms) in [120, 10, 60, 2_300, 30].enumerated() {
                    group.addTask {
                        try await LoopTimer.sleep(for: .milliseconds(ms))
                        return index
                    }
                }
                var order: [Int] = []
                for try await index in group { order.append(index) }
                return order
            }
        }
        #expect(order == [1, 4, 2, 0, 3])
    }

    // MARK: The wheel itself

    @Test
    func wheelExpiresInDeadlineOrderAcrossTurns() {
        let wheel = TimerWheel()
        let tick = UInt64(1) << TimerWheel.tickShift
        let start: UInt64 = 1_000_000_000_000
        let deadlines: [UInt64] = [5 * tick, 1, 3_000 * tick, 1_024 * tick, 700 * tick]
        let nodes = deadlines.map { TimerNode(deadline: start + $0) }
        for node in nodes { wheel.insert(node, now: start) }
        let cancelled = TimerNode(deadline: start + 2 * tick)
        wheel.insert(cancelled, now: start)
        wheel.remove(cancelled)
        #expect(wheel.count == 5)
        var fired: [UInt64] = []
        var due: [TimerNode] = []
        var now = start
        while wheel.count > 0 {
            #expect(wheel.nextCheck > now)
            now = wheel.nextCheck   // the loop sleeps until here
            wheel.expire(now: now, into: &due)
            for node in due {
                #expect(node.deadline <= now)
                #expect(now - node.deadline <= tick)   // at most one tick late
                fired.append(node.deadline - start)
            }
            due.removeAll()
        }
        #expect(fired == deadlines.sorted())
        #expect(wheel.nextCheck == .max)
    }
}
