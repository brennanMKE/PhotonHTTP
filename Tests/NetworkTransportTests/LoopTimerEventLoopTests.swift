import Testing
import HTTPCore
@testable import NetworkTransport

/// ``LoopTimer`` on the real kqueue/epoll loops (#0187): a connection task's sleep goes into
/// its loop's wheel and fires from the loop's wait timeout, on that loop's thread.
@Suite("LoopTimer on BSD event loops (#0187)")
struct LoopTimerEventLoopTests {
    @Test(.timeLimit(.minutes(1)))
    func sleepFiresOnItsLoop() async throws {
        let loop = BSDEventLoop.next()
        let (elapsed, before, after) = try await Task(executorPreference: loop) {
            let before = WorkerThread.current
            let clock = ContinuousClock()
            let elapsed = try await clock.measure { try await LoopTimer.sleep(for: .milliseconds(40)) }
            return (elapsed, before, WorkerThread.current)
        }.value
        #expect(before != nil)
        #expect(after == before)   // resumed on the same loop
        #expect(elapsed >= .milliseconds(40))
        #expect(elapsed < .milliseconds(1000))
    }

    /// An idle loop (blocked in kevent/epoll_wait) must still wake for its timers.
    @Test(.timeLimit(.minutes(1)))
    func idleLoopsWakeForTimers() async throws {
        let clock = ContinuousClock()
        let elapsed = try await clock.measure {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<BSDEventLoop.count {
                    let loop = BSDEventLoop.next()
                    group.addTask(executorPreference: loop) {
                        for _ in 0..<5 { try await LoopTimer.sleep(for: .milliseconds(15)) }
                    }
                }
                try await group.waitForAll()
            }
        }
        #expect(elapsed >= .milliseconds(75))
        #expect(elapsed < .seconds(3))
    }

    /// Sleeps cancelled from off the loop resume at once and their entries leave the wheel.
    @Test(.timeLimit(.minutes(1)))
    func cancelledSleepsLeaveTheWheel() async throws {
        let loop = BSDEventLoop.next()
        let pending = { @Sendable in
            await Task(executorPreference: loop) { LoopTimers.current?.count ?? -1 }.value
        }
        let before = await pending()
        let tasks = (0..<1000).map { _ in
            Task(executorPreference: loop) { try await LoopTimer.sleep(for: .seconds(60)) }
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while await pending() < before + 1000 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await pending() >= 1000)
        let clock = ContinuousClock()
        let start = clock.now
        for task in tasks { task.cancel() }
        for task in tasks {
            await #expect(throws: CancellationError.self) { try await task.value }
        }
        #expect(start.duration(to: clock.now) < .seconds(5))
        // Other suites' connections may have sleeps on this loop too; ours are gone.
        #expect(await pending() < 500)
    }
}
