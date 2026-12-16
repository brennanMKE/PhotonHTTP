// ngtcp2 QUIC (#0162): on Linux with OpenSSL, and on macOS with the NGTCP2 trait next to
// Network.framework's QUIC (#0186). Both only with the HTTP3 trait.
#if HTTP3 && canImport(CNGTCP2) && ((os(Linux) && OpenSSL) || NGTCP2)
public import HTTPCore
import CNGTCP2
import Synchronization

/// One QUIC stream of a Linux ``NGTCP2QUICConnection`` (M19 #0162).
///
/// ## Buffers and flow control
///
/// Received bytes wait in this stream until ``receive(into:maxLength:)`` takes them; only then
/// is the peer's stream and connection credit extended, so a slow reader stops the peer
/// instead of growing a buffer (at most the stream window is ever held). Sent bytes are
/// copied once into chunks that ngtcp2 reads from until the peer acknowledges them;
/// ``send(_:endOfStream:)`` returns once ngtcp2 has taken all of its bytes into packets, so a
/// sender waits on congestion and flow control.
///
/// ## FIN, reset and STOP_SENDING
///
/// The peer's RESET_STREAM makes `receive` throw ``TransportError/connectionReset`` (the code is
/// ``peerResetCode``); its STOP_SENDING makes `send` throw the same (code in
/// ``peerStopSendingCode``). Both also end ``waitForPeerAbort()``.
///
/// ## Threads (#0191)
///
/// The connection's tasks normally run on its engine's thread (``NGTCP2QUICEngine``), so these calls
/// reach ngtcp2 directly and only mark the connection for the engine's end-of-pass flush. From
/// any other thread they queue the same work with ``NGTCP2QUICEngine/perform(_:)``. The `state` lock
/// is this stream's own: only the stream's task and its engine take it.
public final class NGTCP2QUICStreamTransport: ByteStreamTransport, StreamIdentified, ResettableStream, PeerAbortNotifying,
    InputCompletionReporting, @unchecked Sendable {
    // @unchecked: all mutable state is in `state`; `chunks` memory is freed on the engine thread.

    let connection: NGTCP2QUICConnection
    let id: Int64
    public var streamID: UInt64 { UInt64(id) }

    /// Bytes ngtcp2 sends from, kept until acknowledged.
    final class Chunk: @unchecked Sendable {
        let bytes: UnsafeMutableRawBufferPointer
        let start: UInt64
        init(copying source: UnsafeRawBufferPointer, start: UInt64) {
            bytes = .allocate(byteCount: max(source.count, 1), alignment: 1)
            bytes.copyMemory(from: source)
            self.start = start
        }
        var end: UInt64 { start + UInt64(bytes.count) }
        deinit { bytes.deallocate() }
    }

    struct State {
        // Receive side.
        var received: [UInt8] = []
        var readIndex = 0
        var receivedFin = false
        var peerResetCode: UInt64?
        var receiveWaiter: CheckedContinuation<Void, Never>?
        // Send side.
        var chunks: [Chunk] = []
        var queuedEnd: UInt64 = 0
        var written: UInt64 = 0
        var finQueued = false
        var finWritten = false
        var blocked = false
        var writeEnded = false
        var peerStopSendingCode: UInt64?
        var sendWaiters: [(target: UInt64, fin: Bool, continuation: CheckedContinuation<Void, Never>)] = []
        // Both.
        var failure: TransportError?
        var abortWaiters: [CheckedContinuation<Void, Never>] = []
        var closedLocally = false
        var resetSent = false
    }
    let state = Mutex(State())

    /// The ``PeerAbortNotifying`` handler (#0215). Its own lock, also only this stream's: the
    /// handler runs under it (so ``clearPeerAbortHandler()`` returning means it is not running)
    /// and may cancel a task whose cancellation handlers take `state`.
    struct AbortNotification {
        var handler: (@Sendable () -> Void)?
        var fired = false
    }
    let abortNotification = Mutex(AbortNotification())
    /// Credit taken by the reader and not yet granted (engine-confined; see
    /// ``NGTCP2QUICConnection/queueCredit(_:for:)``).
    var pendingCredit: UInt64 = 0

    init(connection: NGTCP2QUICConnection, id: Int64) {
        self.connection = connection
        self.id = id
    }

    /// The code of the peer's RESET_STREAM, if it sent one.
    public var peerResetCode: UInt64? { state.withLock { $0.peerResetCode } }
    /// The code of the peer's STOP_SENDING, if it sent one.
    public var peerStopSendingCode: UInt64? { state.withLock { $0.peerStopSendingCode } }

    public var info: ConnectionInfo { connection.info }

    public var isInputFullyConsumed: Bool {
        state.withLock { $0.receivedFin && $0.readIndex == $0.received.count && $0.peerResetCode == nil }
    }

    public func setPeerAbortHandler(_ handler: @escaping @Sendable () -> Void) -> Bool {
        let aborted = state.withLock { $0.peerResetCode != nil || $0.peerStopSendingCode != nil || $0.failure != nil }
        return abortNotification.withLock { notification in
            if aborted || notification.fired { notification.fired = true; return false }
            notification.handler = handler
            return true
        }
    }

    public func clearPeerAbortHandler() -> Bool {
        abortNotification.withLock { notification in
            notification.handler = nil
            return notification.fired
        }
    }

    public var isAbortedByPeer: Bool {
        state.withLock { $0.peerResetCode != nil || $0.peerStopSendingCode != nil }
    }

    /// The peer aborted or the stream failed: runs the handler once (engine thread; outside
    /// `state`'s lock).
    private func notifyAbort() {
        abortNotification.withLock { notification in
            guard !notification.fired else { return }
            notification.fired = true
            let handler = notification.handler
            notification.handler = nil
            handler?()
        }
    }

    public var isIdleAndOpen: Bool {
        state.withLock { $0.failure == nil && !$0.closedLocally && $0.readIndex == $0.received.count && !$0.receivedFin }
    }

    // MARK: Receive

    public func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int {
        precondition(maxLength > 0, "maxLength must be positive")
        while true {
            enum Step { case data(Int), end, wait, fail(TransportError) }
            let step: Step = state.withLock { state in
                if state.readIndex < state.received.count {
                    let count = min(maxLength, state.received.count - state.readIndex)
                    buffer.append(contentsOf: state.received[state.readIndex ..< state.readIndex + count])
                    state.readIndex += count
                    if state.readIndex == state.received.count {
                        state.received.removeAll(keepingCapacity: true)
                        state.readIndex = 0
                    }
                    return .data(count)
                }
                if state.peerResetCode != nil { return .fail(.connectionReset) }
                if state.receivedFin { return .end }
                if let failure = state.failure { return .fail(failure) }
                return .wait
            }
            switch step {
            case .data(let count):
                grantCredit(count)
                return count
            case .end:
                return 0
            case .fail(let error):
                throw error
            case .wait:
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let resumeNow = state.withLock { state -> Bool in
                            if state.readIndex < state.received.count || state.receivedFin || state.peerResetCode != nil
                                || state.failure != nil || Task.isCancelled { return true }
                            state.receiveWaiter = continuation
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                } onCancel: {
                    state.withLock { $0.receiveWaiter.take() }?.resume()
                }
                if Task.isCancelled { throw CancellationError() }
            }
        }
    }

    /// The reader took `count` bytes: let the peer send that many more (batched per engine
    /// pass).
    private func grantCredit(_ count: Int) {
        if connection.engine.isEngineThread { return connection.queueCredit(count, for: self) }
        connection.engine.perform { [self] in connection.queueCredit(count, for: self) }
    }

    // MARK: Send

    public func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws {
        let (target, unwritten, blocked) = try state.withLock { state throws(TransportError) -> (UInt64, UInt64, Bool) in
            if let failure = state.failure { throw failure }
            if state.peerStopSendingCode != nil || state.resetSent { throw .connectionReset }
            if state.finQueued { throw .outputShutdown }
            if bytes.readableBytes > 0 {
                let chunk = bytes.withUnsafeReadableBytes { Chunk(copying: $0, start: state.queuedEnd) }
                state.chunks.append(chunk)
                state.queuedEnd = chunk.end
            }
            if endOfStream { state.finQueued = true }
            return (state.queuedEnd, state.queuedEnd - state.written, state.blocked)
        }
        // #0224: the stream's last bytes, which the peer's flow control and the congestion
        // window let ngtcp2 take at once: the end of the engine's pass writes them, and the
        // sender has nothing more to wait for (no suspension, no job to resume it).
        if endOfStream && !blocked && connection.engine.isEngineThread && connection.takesAtOnce(unwritten, on: id) {
            connection.markNeedsFlush()
            return
        }
        connection.requestFlush()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if Self.sendDone(state, target: target, fin: endOfStream) { return true }
                state.sendWaiters.append((target, endOfStream, continuation))
                return false
            }
            if resumeNow { continuation.resume() }
        }
        try state.withLock { state throws(TransportError) in
            if state.peerStopSendingCode != nil || state.resetSent { throw .connectionReset }
            if !Self.sendDone(state, target: target, fin: endOfStream), let failure = state.failure { throw failure }
        }
    }

    private static func sendDone(_ state: State, target: UInt64, fin: Bool) -> Bool {
        if state.failure != nil || state.writeEnded || state.peerStopSendingCode != nil || state.resetSent { return true }
        return state.written >= target && (!fin || state.finWritten)
    }

    // MARK: Close, reset, STOP_SENDING

    public func close(_ reason: CloseReason) async {
        let (alreadyClosed, needFin, needStopReading) = state.withLock { state -> (Bool, Bool, Bool) in
            if state.closedLocally { return (true, false, false) }
            state.closedLocally = true
            let needFin = !state.finQueued && state.failure == nil && !state.resetSent
            if needFin && !reason.isAbortive { state.finQueued = true }
            return (false, needFin, !state.receivedFin && state.peerResetCode == nil && state.failure == nil)
        }
        if alreadyClosed { return }
        let abortive = reason.isAbortive
        if connection.engine.isEngineThread {
            return closeNow(abortive: abortive, needStopReading: needStopReading, needFin: needFin)
        }
        connection.engine.perform { [self] in closeNow(abortive: abortive, needStopReading: needStopReading, needFin: needFin) }
    }

    /// Engine thread.
    private func closeNow(abortive: Bool, needStopReading: Bool, needFin: Bool) {
        guard let conn = connection.conn else { return }
        let isUnidirectionalLocal = streamID & 0x3 == 0x3   // server-initiated unidirectional: no receive side
        if abortive {
            _ = ngtcp2_conn_shutdown_stream(conn, 0, id, 0x10c)   // H3_REQUEST_CANCELLED
        } else if needStopReading && !isUnidirectionalLocal && id & 0x2 == 0 {
            _ = ngtcp2_conn_shutdown_stream_read(conn, 0, id, 0x100)   // H3_NO_ERROR
        }
        if abortive || needStopReading || needFin { connection.markNeedsFlush() }
    }

    public func reset(applicationError: UInt64) async {
        let first = state.withLock { state -> Bool in
            if state.resetSent { return false }
            state.resetSent = true
            return true
        }
        guard first else { return }
        if connection.engine.isEngineThread { return resetNow(applicationError) }
        connection.engine.perform { [self] in resetNow(applicationError) }
    }

    /// Engine thread.
    private func resetNow(_ applicationError: UInt64) {
        if let conn = connection.conn {
            _ = ngtcp2_conn_shutdown_stream_write(conn, 0, id, applicationError)
            connection.markNeedsFlush()
        }
        writeEnded()
    }

    public func stopSending(applicationError: UInt64) async {
        if connection.engine.isEngineThread { return stopSendingNow(applicationError) }
        connection.engine.perform { [self] in stopSendingNow(applicationError) }
    }

    /// Engine thread.
    private func stopSendingNow(_ applicationError: UInt64) {
        guard let conn = connection.conn else { return }
        _ = ngtcp2_conn_shutdown_stream_read(conn, 0, id, applicationError)
        connection.markNeedsFlush()
    }

    public func waitForPeerAbort() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let now = state.withLock { state -> Bool in
                    if state.peerResetCode != nil || state.peerStopSendingCode != nil || state.failure != nil || Task.isCancelled {
                        return true
                    }
                    state.abortWaiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        } onCancel: {
            let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                defer { state.abortWaiters.removeAll() }
                return state.abortWaiters
            }
            for waiter in waiters { waiter.resume() }
        }
    }

    // MARK: Engine thread

    var hasDataToWrite: Bool {
        state.withLock { state in
            !state.blocked && !state.writeEnded && !state.resetSent && state.failure == nil
                && (state.written < state.queuedEnd || (state.finQueued && !state.finWritten))
        }
    }

    /// The next bytes for ngtcp2 (from the chunk holding the first unwritten byte) and whether
    /// they end the stream.
    func nextWrite() -> (ngtcp2_vec, Bool) {
        state.withLock { state in
            guard state.written < state.queuedEnd,
                  let chunk = state.chunks.first(where: { $0.end > state.written }) else {
                return (ngtcp2_vec(base: nil, len: 0), state.finQueued)
            }
            let skip = Int(state.written - chunk.start)
            let base = chunk.bytes.baseAddress!.advanced(by: skip).assumingMemoryBound(to: UInt8.self)
            let length = chunk.bytes.count - skip
            let last = chunk.end == state.queuedEnd
            return (ngtcp2_vec(base: base, len: length), state.finQueued && last)
        }
    }

    func didWrite(_ count: Int, finIncluded: Bool) {
        let ready = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.written += UInt64(count)
            if finIncluded { state.finWritten = true }
            return Self.takeReadySenders(&state)
        }
        for waiter in ready { waiter.resume() }
    }

    func setBlocked() { state.withLock { $0.blocked = true } }

    func unblock() { state.withLock { $0.blocked = false } }

    /// The send side can take no more (reset sent, or the stream's write side is shut).
    func writeEnded() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.writeEnded = true
            state.chunks.removeAll()
            defer { state.sendWaiters.removeAll() }
            return state.sendWaiters.map(\.continuation)
        }
        for waiter in waiters { waiter.resume() }
    }

    func received(_ data: UnsafePointer<UInt8>?, count: Int, fin: Bool) {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if let data, count > 0 { state.received.append(contentsOf: UnsafeBufferPointer(start: data, count: count)) }
            if fin { state.receivedFin = true }
            return state.receiveWaiter.take()
        }
        waiter?.resume()
    }

    func acknowledged(through offset: UInt64) {
        state.withLock { state in
            while let first = state.chunks.first, first.end <= offset { state.chunks.removeFirst() }
        }
    }

    func peerReset(_ code: UInt64) {
        let (receiver, aborts) = state.withLock { state -> (CheckedContinuation<Void, Never>?, [CheckedContinuation<Void, Never>]) in
            state.peerResetCode = code
            defer { state.abortWaiters.removeAll() }
            return (state.receiveWaiter.take(), state.abortWaiters)
        }
        receiver?.resume()
        for waiter in aborts { waiter.resume() }
        notifyAbort()
    }

    func peerStopSending(_ code: UInt64) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.peerStopSendingCode = code
            state.chunks.removeAll()
            defer { state.sendWaiters.removeAll(); state.abortWaiters.removeAll() }
            return state.sendWaiters.map(\.continuation) + state.abortWaiters
        }
        for waiter in waiters { waiter.resume() }
        notifyAbort()
    }

    /// ngtcp2 closed the stream (both directions done, or reset).
    func closedByTransport(applicationError: UInt64?) {
        var failed = false
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.writeEnded = true
            state.chunks.removeAll()
            let cleanlyFinished = state.receivedFin || state.finWritten
            if state.failure == nil, !cleanlyFinished, applicationError != nil, state.peerResetCode == nil {
                state.failure = .connectionReset
            }
            var waiters = state.sendWaiters.map(\.continuation)
            state.sendWaiters.removeAll()
            if let receiver = state.receiveWaiter.take() { waiters.append(receiver) }
            failed = state.failure != nil
            return waiters
        }
        for waiter in waiters { waiter.resume() }
        if failed { notifyAbort() }
    }

    /// The connection ended: every pending call fails with `failure`.
    func connectionEnded(_ failure: TransportError) {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            if state.failure == nil { state.failure = failure }
            state.chunks.removeAll()
            var waiters = state.sendWaiters.map(\.continuation) + state.abortWaiters
            state.sendWaiters.removeAll()
            state.abortWaiters.removeAll()
            if let receiver = state.receiveWaiter.take() { waiters.append(receiver) }
            return waiters
        }
        for waiter in waiters { waiter.resume() }
        notifyAbort()
    }

    private static func takeReadySenders(_ state: inout State) -> [CheckedContinuation<Void, Never>] {
        var ready: [CheckedContinuation<Void, Never>] = []
        state.sendWaiters.removeAll { waiter in
            guard state.written >= waiter.target && (!waiter.fin || state.finWritten) else {
                return false
            }
            ready.append(waiter.continuation)
            return true
        }
        return ready
    }
}
#endif
