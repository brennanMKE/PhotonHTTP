// macOS ngtcp2 engines (#0214) with the NGTCP2 trait: shard 0's routing of new client paths (#0217).
#if HTTP3 && NGTCP2 && !os(Linux)
import Darwin
import HTTPCore
@testable import NetworkTransport
import Testing

/// ``QUICPathRouter`` (#0217, #0221): new client paths pack onto the lowest engine that is not
/// held (busy, or full for the current burst), and every connection of one path stays on one
/// engine.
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
    }

    /// A busy engine takes no new paths for ``QUICPathRouter/busyHold``; the lowest engine that
    /// is not busy does. Once the hold ends the lowest engine takes them again. With every
    /// engine busy, the one free soonest does.
    @Test func aBusyEngineIsSkippedWhileHeld() {
        var router = QUICPathRouter(engineCount: 3)
        let hold = QUICPathRouter.busyHold
        #expect(router.owner(of: Self.path(1), now: 10 * Self.ms) == 0)
        router.engineIsBusy(0, now: 10 * Self.ms)
        #expect(router.owner(of: Self.path(2), now: 10 * Self.ms + 10_000) == 1)
        router.engineIsBusy(2, now: 10 * Self.ms + 20_000)   // not the one taking paths: held too
        #expect(router.owner(of: Self.path(3), now: 10 * Self.ms + 30_000) == 1)
        router.engineIsBusy(1, now: 10 * Self.ms + 40_000)
        #expect(router.owner(of: Self.path(4), now: 10 * Self.ms + 50_000) == 0)   // free soonest
        #expect(router.owner(of: Self.path(5), now: 10 * Self.ms + hold + 30_000) == 0)   // its hold ended
    }

    /// More than ``QUICPathRouter/burstLimit`` new paths within a millisecond spread: each
    /// engine takes the limit, then the next one; spaced out again, they pack onto the first.
    @Test func aBurstOfNewPathsSpreads() {
        var router = QUICPathRouter(engineCount: 4)
        let limit = QUICPathRouter.burstLimit
        var owners: [Int] = []
        for index in 0..<(limit * 3) {
            owners.append(router.owner(of: Self.path(UInt16(1000 + index)), now: 10 * Self.ms + UInt64(index) * 10_000))
        }
        #expect(owners == (0..<3).flatMap { Array(repeating: $0, count: limit) })
        for index in 0..<(limit * 3) {
            #expect(router.owner(of: Self.path(UInt16(2000 + index)), now: 20 * Self.ms + UInt64(index) * 2 * Self.ms) == 0)
        }
    }

    /// A bigger burst (64 long-lived connections opened at once) takes ``QUICPathRouter/burstEngines``
    /// engines, each its share of the burst up to ``QUICPathRouter/burstPerEngine``, instead of
    /// ``QUICPathRouter/burstLimit`` on every engine (#0222); a burst bigger still reaches more
    /// engines, and every engine once it is big enough.
    @Test func aBigBurstTakesFewEngines() {
        let engines = 12
        let perEngine = QUICPathRouter(engineCount: engines).burstPerEngine
        #expect(perEngine == 16)
        func spread(_ paths: Int, from base: UInt16) -> [Int: Int] {
            var router = QUICPathRouter(engineCount: engines)
            var counts: [Int: Int] = [:]
            for index in 0..<paths {
                counts[router.owner(of: Self.path(base + UInt16(index)), now: 10 * Self.ms + UInt64(index) * 1_000), default: 0] += 1
            }
            return counts
        }
        let sixteen = spread(16, from: 1000)
        #expect(sixteen == [0: 4, 1: 4, 2: 4, 3: 4])
        let sixtyFour = spread(64, from: 2000)
        #expect(sixtyFour.keys.sorted() == [0, 1, 2, 3], "\(sixtyFour)")
        #expect(sixtyFour.values.allSatisfy { $0 == perEngine }, "\(sixtyFour)")
        let twoHundred = spread(200, from: 3000)
        #expect(twoHundred.count == engines, "\(twoHundred)")
        #expect(twoHundred.values.allSatisfy { $0 >= perEngine }, "\(twoHundred)")
    }

    /// ``QUICConfiguration/burstEngines`` (#0223): with 2, a burst of 64 fills 2 engines (32
    /// each) and one of 16 takes 2 engines of 8; with 1, 64 stay on the first engine.
    @Test func burstEnginesSetsHowManyEnginesABurstFills() {
        func spread(_ paths: Int, burstEngines: Int) -> [Int: Int] {
            var router = QUICPathRouter(engineCount: 12, burstEngines: burstEngines)
            var counts: [Int: Int] = [:]
            for index in 0..<paths {
                counts[router.owner(of: Self.path(5000 + UInt16(index)), now: 10 * Self.ms + UInt64(index) * 1_000), default: 0] += 1
            }
            return counts
        }
        #expect(spread(64, burstEngines: 2) == [0: 32, 1: 32])
        #expect(spread(16, burstEngines: 2) == [0: 8, 1: 8])
        #expect(spread(64, burstEngines: 1) == [0: 64])
        #expect(spread(100, burstEngines: 2).count > 2)
    }

    /// A steady stream of new paths (short connections) is not a burst once the recent rate
    /// shows it: twice the rate, not ``QUICPathRouter/burstLimit``, fills an engine (#0221).
    @Test func aSteadyStreamOfNewPathsIsNotABurst() {
        var router = QUICPathRouter(engineCount: 4)
        let perWindow = QUICPathRouter.burstLimit * 2
        var port: UInt16 = 3000
        var owners: [Int] = []
        for window in 0..<40 {
            for step in 0..<perWindow {
                port += 1
                let now = 10 * Self.ms + UInt64(window) * QUICPathRouter.burstWindow + UInt64(step) * 50_000
                owners.append(router.owner(of: Self.path(port), now: now))
            }
        }
        // The first windows look like bursts and spread; once the rate is known, all pack.
        #expect(owners.suffix(perWindow * 10).allSatisfy { $0 == 0 }, "\(owners.suffix(perWindow * 10))")
        // A real burst on top of that rate still spreads.
        var burst: Set<Int> = []
        for step in 0..<(perWindow * 4) {
            port += 1
            burst.insert(router.owner(of: Self.path(port), now: 60 * Self.ms + UInt64(step) * 1_000))
        }
        #expect(burst.count > 1)
    }

    /// Every connection of one path lives on one engine (it owns the path's connected socket):
    /// a path's later datagrams go to the engine chosen first, even after that engine became
    /// busy and in a burst; once the choice expired, the path is new again.
    @Test func aPathKeepsItsEngine() {
        var router = QUICPathRouter(engineCount: 4)
        let client = Self.path(5000)
        #expect(router.owner(of: client, now: 10 * Self.ms) == 0)
        router.engineIsBusy(0, now: 10 * Self.ms)
        #expect(router.owner(of: Self.path(5001), now: 11 * Self.ms) == 1)
        for step in 0..<(QUICPathRouter.burstLimit * 2) {
            #expect(router.owner(of: client, now: 12 * Self.ms + UInt64(step)) == 0)
        }
        // Another address with the same port is another path.
        #expect(router.owner(of: Self.path(5000, host: "127.0.0.2"), now: 11 * Self.ms + 500_000) == 1)
        router.engineIsBusy(0, now: 12 * Self.ms)
        let later = 12 * Self.ms + QUICPathRouter.lifetime + Self.ms
        router.engineIsBusy(0, now: later)
        #expect(router.owner(of: client, now: later) == 1)
    }

    /// A new connection from a client port that an earlier connection used (another
    /// destination ID) is placed like a new path, not sent to the engine the port had (#0221);
    /// a later packet of the same connection (its first destination ID, or an ID the server
    /// issued, which names the engine) still goes to that engine.
    @Test func aReusedClientPortIsPlacedAnew() {
        var router = QUICPathRouter(engineCount: 4)
        let client = Self.path(6000)
        #expect(router.owner(of: client, connectionID: 1, now: 10 * Self.ms) == 0)
        router.engineIsBusy(0, now: 10 * Self.ms)
        #expect(router.owner(of: client, connectionID: 1, now: 10 * Self.ms + 1) == 0)   // a retransmission
        #expect(router.owner(of: client, connectionID: 99, serverShard: 0, now: 10 * Self.ms + 2) == 0)
        #expect(router.owner(of: client, connectionID: 2, now: 10 * Self.ms + 3) == 1)   // a new connection
        #expect(router.owner(of: client, connectionID: 2, now: 20 * Self.ms) == 1)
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
