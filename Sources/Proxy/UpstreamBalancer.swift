// Round-robin upstream selection with passive and active health (#0122).
import HTTPCore
import Synchronization

/// Picks a mount's upstream for each attempt and tracks upstream health. One per mount.
///
/// No lock per request (#0194): health is a few atomics per upstream, read with plain loads
/// and written only when it changes (a failure, the first success after failures, an active
/// check that flips). The round-robin position is per thread (``ThreadIndex``: the event
/// loops by their worker index, Network.framework's queues and other threads by their own,
/// #0207), touched only by that thread, each starting at a different upstream. A thread
/// without an index starts from the clock. No position is shared.
final class UpstreamBalancer: @unchecked Sendable {
    // @unchecked: `health` is only accessed through its atomics; `rotation[i * stride]` only
    // by the thread holding ThreadIndex `i`.

    /// Words per upstream and per worker row (128 bytes: one row per cache line pair).
    static let stride = 16
    /// `health` word offsets.
    private static let failures = 0, downUntil = 1, activeDown = 2
    /// `downUntil` when the upstream is not passively down.
    private static let notDown = Int64.min

    let count: Int
    let policy: UpstreamHealthPolicy
    /// The instant `downUntil` counts nanoseconds from.
    private let epoch = ContinuousClock.now
    private let health: UnsafeMutablePointer<Atomic<Int64>>
    private let rotation: UnsafeMutablePointer<Int>

    init(count: Int, policy: UpstreamHealthPolicy) {
        self.count = count
        self.policy = policy
        let words = max(1, count) * Self.stride
        health = UnsafeMutableRawPointer.allocate(byteCount: words * MemoryLayout<Atomic<Int64>>.stride, alignment: 128)
            .bindMemory(to: Atomic<Int64>.self, capacity: words)
        for i in 0..<words {
            (health + i).initialize(to: Atomic(i % Self.stride == Self.downUntil ? Self.notDown : 0))
        }
        let rows = ThreadIndex.capacity * Self.stride
        rotation = UnsafeMutableRawPointer.allocate(byteCount: rows * MemoryLayout<Int>.stride, alignment: 128)
            .bindMemory(to: Int.self, capacity: rows)
        for thread in 0..<ThreadIndex.capacity {
            for word in 0..<Self.stride { (rotation + thread * Self.stride + word).initialize(to: thread) }
        }
    }

    deinit {
        health.deinitialize(count: max(1, count) * Self.stride)
        health.deallocate()
        rotation.deinitialize(count: ThreadIndex.capacity * Self.stride)
        rotation.deallocate()
    }

    @inline(__always)
    private func word(_ index: Int, _ offset: Int) -> UnsafeMutablePointer<Atomic<Int64>> {
        health + (index &* Self.stride &+ offset)
    }

    private func nanoseconds(_ instant: ContinuousClock.Instant) -> Int64 {
        let (seconds, attoseconds) = (instant - epoch).components
        return seconds &* 1_000_000_000 &+ attoseconds / 1_000_000_000
    }

    /// Indices to try for one request, in order: the healthy upstreams in round-robin order
    /// from the next start position. When none is healthy, every upstream in that order (a
    /// down upstream is better than certain failure).
    func order(now: ContinuousClock.Instant = .now) -> [Int] {
        guard count > 1 else { return count == 1 ? [0] : [] }
        let start: Int
        let time = nanoseconds(now)
        if let thread = ThreadIndex.current {
            let position = rotation + thread &* Self.stride
            start = position.pointee % count
            position.pointee = (start + 1) % count
        } else {
            start = Int(truncatingIfNeeded: (UInt64(bitPattern: time) >> 10) % UInt64(count))
        }
        var healthy: [Int] = []
        healthy.reserveCapacity(count)
        for offset in 0..<count {
            let index = (start + offset) % count
            if isUp(index, at: time) { healthy.append(index) }
        }
        if !healthy.isEmpty { return healthy }
        return (0..<count).map { (start + $0) % count }
    }

    /// Sets the calling thread's next start position (tests: a thread's rotation otherwise
    /// starts at its own index).
    func rotate(to position: Int) {
        guard let thread = ThreadIndex.current else { return }
        rotation[thread &* Self.stride] = position
    }

    /// The upstream the next request would start with, without advancing the rotation (for
    /// upgrade checks that usually do not send anything).
    func peek(now: ContinuousClock.Instant = .now) -> Int? {
        guard count > 1 else { return count == 1 ? 0 : nil }
        let time = nanoseconds(now)
        let next = ThreadIndex.current.map { rotation[$0 &* Self.stride] } ?? Int(truncatingIfNeeded: UInt64(bitPattern: time) >> 10)
        let start = (next % count + count) % count
        for offset in 0..<count where isUp((start + offset) % count, at: time) {
            return (start + offset) % count
        }
        return start
    }

    func isUp(_ index: Int, now: ContinuousClock.Instant = .now) -> Bool {
        isUp(index, at: nanoseconds(now))
    }

    private func isUp(_ index: Int, at time: Int64) -> Bool {
        if word(index, Self.activeDown).pointee.load(ordering: .relaxed) != 0 { return false }
        let until = word(index, Self.downUntil).pointee.load(ordering: .relaxed)
        return until == Self.notDown || time >= until
    }

    /// Clears the passive failure count and cool-down, writing only what is set.
    private func clearPassive(_ index: Int) {
        let failures = word(index, Self.failures)
        if failures.pointee.load(ordering: .relaxed) != 0 { failures.pointee.store(0, ordering: .relaxed) }
        let until = word(index, Self.downUntil)
        if until.pointee.load(ordering: .relaxed) != Self.notDown { until.pointee.store(Self.notDown, ordering: .relaxed) }
    }

    func recordSuccess(_ index: Int) {
        clearPassive(index)
    }

    /// Counts a failure; the `maxFailures`th in a row marks the upstream down for `cooldown`.
    /// After the cool-down one request probes it again, and one more failure re-arms the
    /// cool-down.
    func recordFailure(_ index: Int, now: ContinuousClock.Instant = .now) {
        guard policy.maxFailures > 0 else { return }
        let failures = word(index, Self.failures).pointee.wrappingAdd(1, ordering: .relaxed).newValue
        if failures >= Int64(policy.maxFailures) {
            word(index, Self.downUntil).pointee.store(nanoseconds(now + policy.cooldown), ordering: .relaxed)
        }
    }

    /// The result of an active health check.
    func recordCheck(_ index: Int, healthy: Bool) {
        let down = word(index, Self.activeDown)
        let value: Int64 = healthy ? 0 : 1
        if down.pointee.load(ordering: .relaxed) != value { down.pointee.store(value, ordering: .relaxed) }
        if healthy { clearPassive(index) }
    }
}
