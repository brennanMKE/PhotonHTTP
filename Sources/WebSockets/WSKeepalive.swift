import HTTPCore

/// Decides when a session pings its peer and when it presumes the peer gone (#0137, #0304).
/// No I/O and no clock: every event carries the time, so tests run on simulated time.
///
/// Only received bytes prove that the peer is alive. A finished send does not: the bytes may
/// sit in a buffer below us, and a vanished peer accepts that many too. But a peer that only
/// reads cannot answer a ping before it has taken every byte ahead of it. So the deadline
/// allows for those bytes at ``slowestRate``, the slowest peer the session keeps:
///
/// - ``drainedBy`` is when a peer that slow has taken everything sent so far. Transports do
///   not report what they still hold, so this is an estimate, at most ``maxBuffered`` ahead.
/// - Until the ping is written, each finished send restarts the timeout.
/// - Once it is written its deadline is fixed: later sends do not extend it, so an
///   application that keeps sending does not keep a vanished peer.
///
/// Closing uses the same estimate: ``closeDeadline(startedAt:timeout:)``.
struct WSKeepalive: Sendable {
    typealias Instant = ContinuousClock.Instant

    enum Step: Equatable {
        /// Nothing to do before this time; ask again then.
        case wait(until: Instant)
        /// Have the writer send a ping between two frames.
        case requestPing
        /// The peer is presumed gone.
        case timedOut
    }

    enum Ping: Equatable {
        case none
        /// The writer has not sent it yet.
        case requested(at: Instant)
        case sent(deadline: Instant)
    }

    let configuration: WebSocketConfiguration.Keepalive
    var lastReceive: Instant
    /// When the transport last accepted bytes.
    var lastSend: Instant
    var drainedBy: Instant
    var ping = Ping.none
    /// Number of the last ping sent; its payload.
    var pingNumber: UInt32 = 0
    /// Bytes sent after the last ping.
    var bytesSincePing = 0

    init(_ configuration: WebSocketConfiguration.Keepalive, now: Instant) {
        self.configuration = configuration
        lastReceive = now
        lastSend = now
        drainedBy = now
    }

    // MARK: Events

    /// Bytes arrived from the peer.
    mutating func received(at now: Instant) {
        lastReceive = now
        ping = .none
    }

    /// A pong arrived. One that answers the last ping proves that the peer has everything sent
    /// before that ping.
    mutating func receivedPong(_ payload: ByteBuffer, at now: Instant) {
        guard pingNumber > 0, payload == Self.payload(pingNumber) else { return }
        drainedBy = min(drainedBy, now + drainTime(bytesSincePing))
    }

    /// `count` bytes are about to be handed to the transport.
    mutating func willSend(_ count: Int, at now: Instant) {
        bytesSincePing += count
        drainedBy = min(max(drainedBy, now) + drainTime(count), now + drainTime(configuration.maxBuffered))
    }

    /// The transport accepted the bytes. Returns whether a ping waits to be sent.
    mutating func didSend(at now: Instant) -> Bool {
        lastSend = now
        if case .requested = ping { return true }
        return false
    }

    /// The writer is about to send the requested ping, `frameSize` bytes. Returns its payload,
    /// or `nil` when it is no longer wanted.
    mutating func takePing(frameSize: Int, at now: Instant) -> ByteBuffer? {
        guard case .requested = ping else { return nil }
        willSend(frameSize, at: now)
        ping = .sent(deadline: max(now, drainedBy) + configuration.timeout)
        bytesSincePing = 0
        pingNumber = pingNumber == .max ? 1 : pingNumber + 1
        return Self.payload(pingNumber)
    }

    /// What to do at `now`. `awaitingApplication`: the reader has stopped until the application
    /// takes a message, so the peer is ahead of us, not gone.
    mutating func next(at now: Instant, awaitingApplication: Bool) -> Step {
        if awaitingApplication {
            ping = .none
            return .wait(until: now + configuration.interval)
        }
        let deadline: Instant
        switch ping {
        case .none:
            let due = lastReceive + configuration.interval
            if due > now { return .wait(until: due) }
            ping = .requested(at: now)
            return .requestPing
        case .requested(let requestedAt):
            deadline = max(requestedAt, lastSend, drainedBy) + configuration.timeout
        case .sent(let sentDeadline):
            deadline = sentDeadline
        }
        if deadline <= now { return .timedOut }
        // Look again within an interval: an answer starts the next interval, which can end
        // long before this deadline.
        return .wait(until: min(deadline, now + configuration.interval))
    }

    /// When a session that started closing at `startedAt` gives up on the peer: `timeout` after
    /// the peer should have everything sent. Finished sends extend it, but nothing new is
    /// queued once a session closes, so it is bounded (#0305).
    func closeDeadline(startedAt: Instant, timeout: Duration) -> Instant {
        max(startedAt, lastSend, drainedBy) + timeout
    }

    // MARK: Helpers

    static let payloadSize = 4

    static func payload(_ number: UInt32) -> ByteBuffer {
        var payload = ByteBuffer(capacity: payloadSize)
        payload.append(bigEndian: number)
        return payload
    }

    func drainTime(_ bytes: Int) -> Duration {
        .microseconds(Int64(bytes) * 1_000_000 / Int64(configuration.slowestRate))
    }
}
