import Synchronization

/// One timer for every HTTP/1 connection's watchdog (#0169).
///
/// Each connection's supervisor waits in ``HTTP1Watchdog/runTimer(tick:)``, which registers
/// the watchdog here. A single sweeper task sleeps until the earliest published deadline (and
/// at least every watchdog's `tick`), looks at each registered watchdog, and resumes the ones
/// whose deadline passed or whose connection is done. A cancelled timer resumes itself at once
/// and removes its watchdog, so nothing outlives a closed connection.
///
/// The sweeper runs only while watchdogs are registered, and its sleeps are never cancelled
/// (a cancelled `Task.sleep` keeps its allocations until its deadline: the #0169 growth).
final class HTTP1TimerSweeper: Sendable {
    static let shared = HTTP1TimerSweeper()

    /// The shortest sleep between looks: coalesces wakes when many deadlines are close
    /// together, so a sweep's cost is bounded at high connection rates. Deadlines fire at
    /// most this late.
    static let granularity = HTTP1Ticks.ticks(.milliseconds(2))
    /// The longest sleep between looks.
    static let ceiling = HTTP1Ticks.ticks(.seconds(1))

    private struct State: ~Copyable {
        var slots: [HTTP1Watchdog?] = []
        var free: [Int] = []
        var count = 0
        var running = false
    }

    private let state = Mutex(State())

    /// Registers a watchdog whose timer now waits; starts the sweeper when it is idle.
    func add(_ watchdog: HTTP1Watchdog) {
        let start = state.withLock { state -> Bool in
            let slot: Int
            if let free = state.free.popLast() {
                slot = free
                state.slots[slot] = watchdog
            } else {
                slot = state.slots.count
                state.slots.append(watchdog)
            }
            state.count += 1
            // Lock order: sweeper, then watchdog. A timer cancelled before this point is
            // dropped at the next look instead.
            watchdog.waiter.withLock { waiter in
                if waiter.continuation != nil { waiter.slot = slot }
            }
            if state.running { return false }
            state.running = true
            return true
        }
        if start {
            // A process-wide service, not connection work: it ends when nothing is registered.
            Task.detached { await self.run() }
        }
    }

    /// Drops a watchdog whose timer was cancelled (its connection ended), so a closed
    /// connection is not held until the next look.
    func remove(_ watchdog: HTTP1Watchdog, slot: Int) {
        state.withLock { state in
            guard slot < state.slots.count, state.slots[slot] === watchdog else { return }
            state.slots[slot] = nil
            state.free.append(slot)
            state.count -= 1
        }
    }

    private func run() async {
        var ready: [(UnsafeContinuation<UInt64?, Never>, UInt64?)] = []
        while true {
            let now = HTTP1Ticks.now()
            let wake = state.withLock { state -> UInt64? in
                var wake = now &+ Self.ceiling
                for index in state.slots.indices {
                    guard let watchdog = state.slots[index] else { continue }
                    if let next = watchdog.look(now: now, ready: &ready) {
                        wake = Swift.min(wake, next)
                    } else {
                        state.slots[index] = nil
                        state.free.append(index)
                        state.count -= 1
                    }
                }
                if state.count == 0 {
                    state.slots.removeAll(keepingCapacity: true)
                    state.free.removeAll(keepingCapacity: true)
                    state.running = false
                    return nil
                }
                return wake
            }
            for (continuation, word) in ready { continuation.resume(returning: word) }
            ready.removeAll(keepingCapacity: true)
            guard let wake else { return }
            let delay = Swift.max(wake &- Swift.min(wake, HTTP1Ticks.now()), Self.granularity)
            try? await Task.sleep(for: HTTP1Ticks.duration(delay))
        }
    }
}
