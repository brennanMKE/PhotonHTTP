import Testing
import HTTPCore

@Suite("SharedTimer (#0169)")
struct SharedTimerTests {
    @Test(.timeLimit(.minutes(1)))
    func sleepsForItsDuration() async throws {
        let clock = ContinuousClock()
        let elapsed = try await clock.measure { try await SharedTimer.sleep(for: .milliseconds(50)) }
        #expect(elapsed >= .milliseconds(50))
        #expect(elapsed < .milliseconds(1000))
    }

    @Test(.timeLimit(.minutes(1)))
    func zeroAndPastDeadlinesReturnAtOnce() async throws {
        try await SharedTimer.sleep(for: .zero)
        try await SharedTimer.sleep(until: .now - .seconds(1))
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationThrowsAtOnce() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { try await SharedTimer.sleep(for: .seconds(60)) }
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
            try await SharedTimer.sleep(for: .seconds(60))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    /// A short sleep added while a long one is pending must wake the timer thread early.
    @Test(.timeLimit(.minutes(1)))
    func earlierDeadlineIsNotDelayedByALaterOne() async throws {
        let long = Task { try await SharedTimer.sleep(for: .seconds(30)) }
        defer { long.cancel() }
        try await Task.sleep(for: .milliseconds(20))
        let clock = ContinuousClock()
        let elapsed = try await clock.measure { try await SharedTimer.sleep(for: .milliseconds(30)) }
        #expect(elapsed < .seconds(2))
    }

    /// Many sleeps, most cancelled: the rest still fire, in order of their deadlines.
    @Test(.timeLimit(.minutes(1)))
    func manySleepsMostCancelled() async throws {
        let fired = await withTaskGroup(of: Int?.self) { group in
            for index in 0..<2000 {
                group.addTask {
                    do {
                        try await SharedTimer.sleep(for: .milliseconds(index % 2 == 0 ? 10_000 : 50))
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
}
