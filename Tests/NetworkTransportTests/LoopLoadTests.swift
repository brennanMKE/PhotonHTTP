#if canImport(Darwin)
import Testing
@testable import NetworkTransport

/// #0211: a kqueue loop's busy share, which decides whether its acceptor keeps the accept turn
/// (connections pack onto as few loops as the load needs) or passes it to the next loop.
@Suite("LoopLoad (#0211)")
struct LoopLoadTests {
    static let ms: UInt64 = 1_000_000

    @Test func idleLoopHasRoom() {
        let start: UInt64 = 1_000 * Self.ms
        let load = LoopLoad(now: start - 20 * Self.ms)
        load.idled(from: start - 20 * Self.ms, to: start)   // blocked since it started
        #expect(load.busyFraction(now: start) < LoopLoad.keepThreshold)   // first look
        // Blocked 0.9 ms of each 1 ms.
        for i in 0..<5 {
            let t = start + UInt64(i) * Self.ms
            load.idled(from: t, to: t + 900_000)
        }
        #expect(load.busyFraction(now: start + 5 * Self.ms) < 0.2)
    }

    @Test func busyLoopPassesTheTurn() {
        let start: UInt64 = 1_000 * Self.ms
        let load = LoopLoad(now: start - 20 * Self.ms)
        _ = load.busyFraction(now: start)
        // Blocked 0.1 ms of a 2 ms window: 95% busy.
        load.idled(from: start, to: start + 100_000)
        #expect(load.busyFraction(now: start + 2 * Self.ms) > LoopLoad.keepThreshold)
    }

    /// A burst makes a loop busy within a window: once ``LoopLoad/minimum`` has passed, the
    /// current window counts, so the loop stops taking connections before the window ends.
    @Test func burstCountsBeforeTheWindowEnds() {
        let start: UInt64 = 1_000 * Self.ms
        let load = LoopLoad(now: start - 20 * Self.ms)
        load.idled(from: start - 20 * Self.ms, to: start)   // idle until the burst
        #expect(load.busyFraction(now: start) < 0.01)      // starts a new window
        // Busy without blocking from here on.
        #expect(load.busyFraction(now: start + LoopLoad.minimum / 2) < 0.01)   // too early to tell
        #expect(load.busyFraction(now: start + LoopLoad.minimum) > LoopLoad.keepThreshold)
    }

    /// A long idle spell before the turn comes back reads as idle, whatever came before.
    @Test func idleSpellResetsTheShare() {
        let start: UInt64 = 1_000 * Self.ms
        let load = LoopLoad(now: start - 20 * Self.ms)
        _ = load.busyFraction(now: start)
        #expect(load.busyFraction(now: start + 2 * Self.ms) > 0.99)   // never blocked
        let resume = start + 2 * Self.ms
        load.idled(from: resume, to: resume + 50 * Self.ms)
        #expect(load.busyFraction(now: resume + 50 * Self.ms + 10_000) < 0.01)
    }
}
#endif
