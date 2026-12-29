import HTTPCore
import Testing
@testable import WebSockets

/// Keepalive decisions on simulated time (#0304): slow peers that only read stay, vanished
/// ones go. No sleeping.
@Suite struct WSKeepaliveTests {
    /// A session writing through a transport that buffers `buffer` bytes and drains at `rate`
    /// bytes per second (0: the peer is gone). `send` returns once its bytes are buffered, as
    /// on a socket. The peer answers a ping when it has everything before it.
    struct Simulation {
        var keepalive: WSKeepalive
        let start: ContinuousClock.Instant
        var rate: Int
        let buffer: Int
        /// Bytes of each frame still to be written.
        var frames: [Int]
        var elapsed = Duration.zero
        /// Bytes of the current send that do not fit in the buffer yet.
        var blocked: Int?
        var buffered = 0
        /// The ping under way: the bytes up to its end, and its payload.
        var ping: (ahead: Int, payload: ByteBuffer)?
        var pings = 0
        var timedOutAt: Duration?
        /// When the session started closing, after which the close timeout applies instead.
        var closingSince: Duration?
        static let tick = Duration.milliseconds(50)

        init(rate: Int, buffer: Int, frames: [Int] = [],
             configuration: WebSocketConfiguration.Keepalive = .init()) {
            start = .now
            keepalive = WSKeepalive(configuration, now: start)
            self.rate = rate
            self.buffer = buffer
            self.frames = frames
        }

        var now: ContinuousClock.Instant { start + elapsed }
        var delivered: Bool { frames.isEmpty && blocked == nil && buffered == 0 }

        mutating func startSend(_ count: Int) {
            blocked = count
            keepalive.willSend(count, at: now)
        }

        mutating func step() {
            elapsed += Self.tick
            // The peer takes bytes, and answers a ping it has reached.
            let taken = min(buffered, rate / 20)
            buffered -= taken
            if var ping {
                ping.ahead -= taken
                self.ping = ping
                if ping.ahead <= 0 && rate > 0 {
                    keepalive.received(at: now)
                    keepalive.receivedPong(ping.payload, at: now)
                    self.ping = nil
                }
            }
            // The writer.
            if let count = blocked {
                let fits = min(count, buffer - buffered)
                buffered += fits
                blocked = count - fits
            }
            if blocked ?? 0 == 0 {
                let finished = blocked != nil
                blocked = nil
                if finished { _ = keepalive.didSend(at: now) }
                if let payload = keepalive.takePing(frameSize: 6, at: now) {
                    // The transport has room for six more bytes, or nearly.
                    buffered += 6
                    ping = (buffered, payload)
                    pings += 1
                    _ = keepalive.didSend(at: now)
                } else if !frames.isEmpty {
                    startSend(frames.removeFirst())
                }
            }
            // The close timer, or the keepalive task.
            if let closingSince {
                let deadline = keepalive.closeDeadline(startedAt: start + closingSince, timeout: .seconds(5))
                if timedOutAt == nil && deadline <= now { timedOutAt = elapsed }
            } else if timedOutAt == nil, keepalive.next(at: now, awaitingApplication: false) == .timedOut {
                timedOutAt = elapsed
            }
        }

        /// Runs until the peer is dropped, or `limit`.
        mutating func run(for limit: Duration) {
            let end = elapsed + limit
            while elapsed < end && timedOutAt == nil { step() }
        }
    }

    static let mebibyte = 1024 * 1024
    static let replay = [Int](repeating: 64 * 1024, count: 64)   // 4 MiB

    /// 1 Mbps, 0.5 Mbps and just above the slowest accepted rate; small and 4 MiB buffers. With
    /// the large buffer every send finishes at once, and the peer drains with none finishing.
    @Test(arguments: [125_000, 62_500, 17_000], [128 * 1024, mebibyte, 4 * mebibyte])
    func aSlowPeerThatKeepsReadingStays(rate: Int, buffer: Int) {
        var simulation = Simulation(rate: rate, buffer: buffer, frames: Self.replay)
        while !simulation.delivered && simulation.timedOutAt == nil { simulation.step() }
        #expect(simulation.timedOutAt == nil)
        #expect(simulation.elapsed > .seconds(30))
        // It also survives the quiet time after the replay.
        simulation.run(for: .seconds(120))
        #expect(simulation.timedOutAt == nil)
        #expect(simulation.pings > 1)
    }

    @Test func aQuietDeadPeerIsDroppedAfterIntervalAndTimeout() throws {
        var simulation = Simulation(rate: 0, buffer: Self.mebibyte)
        simulation.run(for: .seconds(60))
        let dropped = try #require(simulation.timedOutAt)
        #expect(dropped >= .seconds(30) && dropped <= .milliseconds(30_200))
    }

    @Test func aPeerThatTakesNothingIsDroppedWithinTheBound() throws {
        // Sends stall once the buffer is full, so the ping is never written.
        var simulation = Simulation(rate: 0, buffer: Self.mebibyte, frames: Self.replay)
        simulation.run(for: .seconds(600))
        let dropped = try #require(simulation.timedOutAt)
        #expect(simulation.pings == 0)
        // About 1 MiB plus one frame at 16 KiB/s, plus the timeout.
        #expect(dropped >= .seconds(74) && dropped <= .seconds(82))
    }

    @Test func theAllowanceIsCapped() throws {
        var simulation = Simulation(rate: 0, buffer: 64 * Self.mebibyte, frames: [Int](repeating: Self.mebibyte, count: 32))
        simulation.run(for: .seconds(600))
        // 4 MiB at 16 KiB/s is 256 s.
        #expect(try #require(simulation.timedOutAt) <= .seconds(20 + 256 + 11))
    }

    @Test func sendingToAVanishedPeerDoesNotKeepIt() throws {
        // Every send finishes into the buffer below, before and after the ping.
        var simulation = Simulation(rate: 0, buffer: Self.mebibyte)
        for second in 0..<60 where simulation.timedOutAt == nil {
            if second % 3 == 0 { simulation.frames.append(200) }
            simulation.run(for: .seconds(1))
        }
        #expect(try #require(simulation.timedOutAt) <= .seconds(31))
    }

    @Test func aPeerThatVanishesAfterAnsweredPingsIsDroppedAsUsual() throws {
        // A fast peer takes 4 MiB and answers a ping: nothing is assumed to be on its way.
        var simulation = Simulation(rate: 50 * Self.mebibyte, buffer: 4 * Self.mebibyte, frames: Self.replay)
        while simulation.pings == 0 || simulation.ping != nil { simulation.run(for: .seconds(1)) }
        let vanished = simulation.elapsed
        simulation.rate = 0
        simulation.run(for: .seconds(300))
        #expect(try #require(simulation.timedOutAt) - vanished <= .seconds(31))
    }

    // MARK: closing (#0305)

    /// The session closes with 4 MiB still to be written.
    @Test(arguments: [125_000, 62_500, 17_000], [128 * 1024, mebibyte, 4 * mebibyte])
    func closingWaitsForASlowPeer(rate: Int, buffer: Int) {
        var simulation = Simulation(rate: rate, buffer: buffer, frames: Self.replay)
        simulation.closingSince = .zero
        while !simulation.delivered && simulation.timedOutAt == nil { simulation.step() }
        #expect(simulation.timedOutAt == nil)
        #expect(simulation.elapsed > .seconds(30))
        // The peer has everything and does not answer.
        simulation.run(for: .seconds(300))
        #expect(simulation.timedOutAt != nil)
    }

    @Test func closingAQuietPeerTakesTheCloseTimeout() throws {
        var simulation = Simulation(rate: 0, buffer: Self.mebibyte)
        simulation.run(for: .seconds(10))
        simulation.closingSince = simulation.elapsed
        simulation.run(for: .seconds(60))
        let dropped = try #require(simulation.timedOutAt)
        #expect(dropped >= .seconds(15) && dropped <= .milliseconds(15_100))
    }

    @Test(arguments: [mebibyte, 64 * mebibyte])
    func closingAVanishedPeerIsBounded(buffer: Int) throws {
        var simulation = Simulation(rate: 0, buffer: buffer, frames: Self.replay)
        simulation.closingSince = .zero
        simulation.run(for: .seconds(600))
        // At most 4 MiB at 16 KiB/s, plus the timeout.
        #expect(try #require(simulation.timedOutAt) <= .seconds(256 + 6))
    }

    @Test func onlyThePongOfTheLastPingConfirmsBytes() {
        let start = ContinuousClock.now
        var keepalive = WSKeepalive(.init(), now: start)
        keepalive.receivedPong(ByteBuffer(), at: start)
        keepalive.willSend(Self.mebibyte, at: start)
        let drainedBy = keepalive.drainedBy
        #expect(drainedBy == start + .seconds(64))
        let later = start + .seconds(20)
        #expect(keepalive.next(at: later, awaitingApplication: false) == .requestPing)
        let payload = keepalive.takePing(frameSize: 6, at: later)
        #expect(payload == WSKeepalive.payload(1))
        // Unsolicited pongs and those of the application's own pings do not count.
        keepalive.receivedPong(ByteBuffer(), at: later)
        #expect(keepalive.drainedBy >= drainedBy)
        keepalive.receivedPong(WSKeepalive.payload(1), at: later)
        #expect(keepalive.drainedBy == later)
    }

    @Test func anAnswerBeforeThePingIsWrittenCancelsIt() {
        let start = ContinuousClock.now
        var keepalive = WSKeepalive(.init(), now: start)
        #expect(keepalive.next(at: start + .seconds(20), awaitingApplication: false) == .requestPing)
        keepalive.received(at: start + .seconds(21))
        #expect(keepalive.takePing(frameSize: 6, at: start + .seconds(22)) == nil)
        #expect(keepalive.next(at: start + .seconds(22), awaitingApplication: false)
                == .wait(until: start + .seconds(41)))
    }
}
