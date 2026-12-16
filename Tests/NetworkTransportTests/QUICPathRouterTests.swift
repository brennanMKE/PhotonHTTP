// macOS ngtcp2 engines (#0214) with the NGTCP2 trait: shard 0's routing of new client paths (#0217).
#if HTTP3 && NGTCP2 && !os(Linux)
import Darwin
import HTTPCore
@testable import NetworkTransport
import Testing

/// ``QUICPathRouter`` (#0217): new client paths pack onto the engine holding the turn while it
/// has room, spill to the next one when it reports busy or a burst arrives, and every
/// connection of one path stays on one engine.
@Suite struct QUICPathRouterTests {
    static let ms: UInt64 = 1_000_000

    static func path(_ port: UInt16, host: String = "127.0.0.1") -> QUICPathKey {
        QUICPathKey(remote: BSDSocket.address(host: host, port: port)!, local: BSDSocket.address(host: "127.0.0.1", port: 443)!)
    }

    /// Paths that arrive one at a time, below the burst limit and with no busy report, all go
    /// to the first engine.
    @Test func newPathsPackOntoOneEngineWhileItHasRoom() {
        var router = QUICPathRouter(engineCount: 4)
        for index in 0..<20 {
            #expect(router.owner(of: Self.path(UInt16(40_000 + index)), now: 10 * Self.ms + UInt64(index) * 2 * Self.ms) == 0)
        }
        #expect(router.cursor == 0)
    }

    /// The engine holding the turn reports busy: new paths go to the next engine. A report
    /// from an engine that does not hold the turn changes nothing; the turn wraps around.
    @Test func aBusyEnginePassesTheTurnOn() {
        var router = QUICPathRouter(engineCount: 3)
        #expect(router.owner(of: Self.path(1), now: 10 * Self.ms) == 0)
        router.engineIsBusy(0)
        #expect(router.owner(of: Self.path(2), now: 20 * Self.ms) == 1)
        router.engineIsBusy(0)   // not the cursor: ignored
        #expect(router.owner(of: Self.path(3), now: 30 * Self.ms) == 1)
        router.engineIsBusy(1)
        router.engineIsBusy(2)
        #expect(router.owner(of: Self.path(4), now: 40 * Self.ms) == 0)
    }

    /// More than ``QUICPathRouter/burstLimit`` new paths within a millisecond spread: each
    /// engine takes the limit, then the next one; spaced out again, they pack.
    @Test func aBurstOfNewPathsSpreads() {
        var router = QUICPathRouter(engineCount: 4)
        let limit = QUICPathRouter.burstLimit
        var owners: [Int] = []
        for index in 0..<(limit * 3) {
            owners.append(router.owner(of: Self.path(UInt16(1000 + index)), now: 10 * Self.ms + UInt64(index) * 10_000))
        }
        #expect(owners == (0..<3).flatMap { Array(repeating: $0, count: limit) })
        let holder = router.cursor
        for index in 0..<(limit * 3) {
            #expect(router.owner(of: Self.path(UInt16(2000 + index)), now: 20 * Self.ms + UInt64(index) * 2 * Self.ms) == holder)
        }
    }

    /// Every connection of one path lives on one engine (it owns the path's connected socket):
    /// a path's later datagrams go to the engine chosen first, even after the turn moved on and
    /// in a burst; once the choice expired, the path is new again.
    @Test func aPathKeepsItsEngine() {
        var router = QUICPathRouter(engineCount: 4)
        let client = Self.path(5000)
        #expect(router.owner(of: client, now: 10 * Self.ms) == 0)
        router.engineIsBusy(0)
        #expect(router.owner(of: Self.path(5001), now: 11 * Self.ms) == 1)
        for step in 0..<(QUICPathRouter.burstLimit * 2) {
            #expect(router.owner(of: client, now: 12 * Self.ms + UInt64(step)) == 0)
        }
        // Another address with the same port is another path.
        #expect(router.owner(of: Self.path(5000, host: "127.0.0.2"), now: 20 * Self.ms) == 1)
        let later = 12 * Self.ms + QUICPathRouter.lifetime + Self.ms
        #expect(router.owner(of: client, now: later) == router.cursor)
        #expect(router.cursor == 1)
    }

    /// Choices are forgotten after ``QUICPathRouter/lifetime``, so the table stays bounded.
    @Test func expiredChoicesArePruned() {
        var router = QUICPathRouter(engineCount: 2)
        for index in 0..<3000 {
            _ = router.owner(of: Self.path(UInt16(10_000 + index)), now: UInt64(index) * 10 * Self.ms)
        }
        // 3000 paths over 30 s, each remembered 10 s: about a third remain (plus slack).
        #expect(router.count <= 2 * QUICPathRouter.minimumPrune)
    }
}
#endif
