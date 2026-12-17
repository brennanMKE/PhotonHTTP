// ngtcp2 QUIC (#0162): on Linux with OpenSSL, and on macOS with the NGTCP2 trait next to
// Network.framework's QUIC (#0186). Both only with the HTTP3 trait.
#if HTTP3 && canImport(CNGTCP2) && ((os(Linux) && OpenSSL) || NGTCP2)
public import HTTPCore
import CNGTCP2
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import Synchronization

/// One QUIC connection of a Linux ``NGTCP2QUICListener``, over ngtcp2 (M19 #0162).
///
/// Every ngtcp2 call happens on the listener's ``NGTCP2QUICEngine`` thread; this class's
/// engine-confined state (`conn`, `streams`, …) is only touched there. The connection's tasks
/// prefer the engine as their executor (``preferredTaskExecutor``, #0191), so the public API
/// normally runs on that thread and calls ngtcp2 directly; called from any other thread it
/// queues the work on the engine (``NGTCP2QUICEngine/perform(_:)``) and waits for it.
///
/// Peer-opened streams arrive on ``inboundStreams`` (bounded by
/// ``QUICConfiguration/effectivePendingStreamLimit``; a stream beyond it is refused with
/// ``QUICConfiguration/rejectedStreamErrorCode``). Stream credit (MAX_STREAMS) is granted only
/// through ``raiseMaxStreams(bidirectional:unidirectional:)``, as ngtcp2 never raises it itself.
public final class NGTCP2QUICConnection: MultiplexedTransport, StreamCreditGranting, @unchecked Sendable {
    // @unchecked: engine-confined state, plus `shared` behind a Mutex.

    let engine: NGTCP2QUICEngine   // strong: a connection a task still holds outlives the listener
    let remote: sockaddr_storage
    let local: sockaddr_storage
    let inbound: BoundedAsyncQueue<NGTCP2QUICStreamTransport>

    struct Shared {
        var alpn: String?
        var closed = false
        var taken = false
        var handedOver = false
    }
    let shared = Mutex(Shared())

    // Engine-confined.
    var quic: OpaquePointer?          // photon_quic_conn *
    var conn: OpaquePointer?          // ngtcp2_conn *
    var streams: [Int64: NGTCP2QUICStreamTransport] = [:]
    var routeIDs: [QUICConnectionID] = []
    /// The destination ID of the client's first Initial (its own choice), until the client hears
    /// from the server it uses the server's IDs instead (#0235).
    var originalDestination: QUICConnectionID?
    var grantedBidirectional: UInt64
    var grantedUnidirectional: UInt64
    var expiry: UInt64 = .max
    /// Position in the engine's ``QUICExpiryQueue`` (-1: not in it).
    var expiryIndex = -1
    /// In the engine's list of connections to flush this pass.
    var needsFlush = false
    /// Counted in the engine's `handshaking` (until the handshake completes or the connection ends).
    var countsAsHandshaking = false
    /// Receive credit taken by readers since the last flush, granted to the peer at the flush:
    /// streams with some (each holds its own `pendingCredit`), and the connection-level total.
    var creditStreams: [NGTCP2QUICStreamTransport] = []
    var pendingConnectionCredit: UInt64 = 0
    /// Bytes of streams' last sends that returned before ngtcp2 took them (#0224,
    /// ``takesAtOnce(_:on:)``): together within the peer's credit and the congestion window.
    /// Back to 0 once a flush wrote every stream's data.
    var unwrittenFinalBytes: UInt64 = 0
    /// macOS (#0214): the connected UDP socket of the connection's path (shared with the other
    /// connections a client runs from the same address), or -1.
    var socket: Int32 = -1
    #if !os(Linux)
    /// macOS: the path ``socket`` is connected to (or would be, when none could be opened): the
    /// addresses the connection was accepted on until its path changes (NAT rebinding or
    /// migration), then its current path's (#0234).
    var socketRemote: sockaddr_storage
    var socketLocal: sockaddr_storage
    #endif

    init(engine: NGTCP2QUICEngine, remote: sockaddr_storage, local: sockaddr_storage) {
        self.engine = engine
        self.remote = remote
        self.local = local
        #if !os(Linux)
        self.socketRemote = remote
        self.socketLocal = local
        #endif
        self.inbound = BoundedAsyncQueue(capacity: engine.configuration.effectivePendingStreamLimit)
        self.grantedBidirectional = UInt64(engine.configuration.maxStreamsBidirectional)
        self.grantedUnidirectional = UInt64(engine.configuration.maxStreamsUnidirectional)
    }

    deinit {
        if let quic { photon_quic_conn_free(quic) }
    }

    // MARK: MultiplexedTransport

    public var inboundStreams: InboundStreams { InboundStreams(queue: inbound) }

    public struct InboundStreams: AsyncSequence, Sendable {
        public typealias Element = NGTCP2QUICStreamTransport
        public typealias Failure = any Error
        let queue: BoundedAsyncQueue<NGTCP2QUICStreamTransport>

        public func makeAsyncIterator() -> Iterator { Iterator(queue: queue) }

        public struct Iterator: AsyncIteratorProtocol {
            let queue: BoundedAsyncQueue<NGTCP2QUICStreamTransport>
            public mutating func next() async throws -> NGTCP2QUICStreamTransport? { await queue.next() }
            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> NGTCP2QUICStreamTransport? {
                await queue.next()
            }
        }
    }

    /// The engine: the connection's task tree runs on its thread (#0191).
    public var preferredTaskExecutor: (any TaskExecutor)? { engine }

    public func openUnidirectionalStream() async throws -> NGTCP2QUICStreamTransport {
        if engine.isEngineThread { return try openUnidirectionalStreamNow().get() }
        let result: Result<NGTCP2QUICStreamTransport, TransportError> = await withCheckedContinuation { continuation in
            engine.perform { [self] in continuation.resume(returning: openUnidirectionalStreamNow()) }
        }
        return try result.get()
    }

    /// Engine thread.
    private func openUnidirectionalStreamNow() -> Result<NGTCP2QUICStreamTransport, TransportError> {
        guard let conn else { return .failure(.closed) }
        var id: Int64 = -1
        let rv = ngtcp2_conn_open_uni_stream(conn, &id, nil)
        guard rv == 0 else { return .failure(.failed(code: rv)) }
        let stream = NGTCP2QUICStreamTransport(connection: self, id: id)
        streams[id] = stream
        return .success(stream)
    }

    public func close(applicationError: UInt64) async {
        if engine.isEngineThread { return closeNow(applicationError: applicationError) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engine.perform { [self] in
                closeNow(applicationError: applicationError)
                continuation.resume()
            }
        }
    }

    public func raiseMaxStreams(bidirectional: UInt64?, unidirectional: UInt64?) {
        if engine.isEngineThread { return raiseMaxStreamsNow(bidirectional: bidirectional, unidirectional: unidirectional) }
        engine.perform { [self] in raiseMaxStreamsNow(bidirectional: bidirectional, unidirectional: unidirectional) }
    }

    /// Engine thread.
    private func raiseMaxStreamsNow(bidirectional: UInt64?, unidirectional: UInt64?) {
        guard let conn else { return }
        if let bidirectional, bidirectional > grantedBidirectional {
            ngtcp2_conn_extend_max_streams_bidi(conn, Int(bidirectional - grantedBidirectional))
            grantedBidirectional = bidirectional
        }
        if let unidirectional, unidirectional > grantedUnidirectional {
            ngtcp2_conn_extend_max_streams_uni(conn, Int(unidirectional - grantedUnidirectional))
            grantedUnidirectional = unidirectional
        }
        markNeedsFlush()
    }

    // MARK: Batched work (engine thread)

    /// Flushes the connection at the end of the engine's current pass (once, however many
    /// streams wrote or granted credit meanwhile).
    @inline(__always)
    func markNeedsFlush() {
        guard !needsFlush, conn != nil else { return }
        needsFlush = true
        engine.needFlush.append(self)
    }

    /// Asks for a flush from any thread: directly on the engine thread, else through
    /// ``NGTCP2QUICEngine/perform(_:)``.
    func requestFlush() {
        if engine.isEngineThread { return markNeedsFlush() }
        engine.perform { [self] in markNeedsFlush() }
    }

    /// Whether a stream's last send of `count` bytes (still unwritten, FIN included) may return
    /// at once (#0224): the peer's stream and connection credit and the congestion window have
    /// room for them and for the other such sends not yet written, so the next flush writes
    /// them all, unless pacing spreads them out. Bytes in flight never exceed what the peer
    /// and the window already allow, as if the sender had waited.
    func takesAtOnce(_ count: UInt64, on streamID: Int64) -> Bool {
        guard let conn else { return false }
        let total = unwrittenFinalBytes &+ count
        guard count <= ngtcp2_conn_get_max_stream_data_left(conn, streamID),
              total <= ngtcp2_conn_get_max_data_left(conn),
              total <= ngtcp2_conn_get_cwnd_left(conn) else { return false }
        unwrittenFinalBytes = total
        return true
    }

    /// A reader of `stream` took `count` bytes: the peer may send that many more on the stream
    /// and on the connection. Granted at the next flush, together with the others.
    func queueCredit(_ count: Int, for stream: NGTCP2QUICStreamTransport) {
        guard conn != nil, count > 0 else { return }
        if stream.pendingCredit == 0 { creditStreams.append(stream) }
        stream.pendingCredit += UInt64(count)
        pendingConnectionCredit += UInt64(count)
        markNeedsFlush()
    }

    /// The handshake completed or the connection ended: no longer counts against the engine's
    /// handshake limit.
    func handshakeEnded() {
        guard countsAsHandshaking else { return }
        countsAsHandshaking = false
        engine.handshaking -= 1
    }

    /// Whether `remote` and `local` are the addresses the connection was accepted on (its path
    /// until the handshake completes).
    func isOnAcceptedPath(remote: UnsafePointer<sockaddr_storage>, local: UnsafePointer<sockaddr_storage>) -> Bool {
        var acceptedRemote = self.remote
        var acceptedLocal = self.local
        return withUnsafePointer(to: &acceptedRemote) { a in
            withUnsafePointer(to: &acceptedLocal) { l in
                a.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                    l.withMemoryRebound(to: sockaddr.self, capacity: 1) { l in
                        remote.withMemoryRebound(to: sockaddr.self, capacity: 1) { r in
                            local.withMemoryRebound(to: sockaddr.self, capacity: 1) { o in
                                photon_sockaddr_equal(a, r) != 0 && photon_sockaddr_equal(l, o) != 0
                            }
                        }
                    }
                }
            }
        }
    }

    /// Addresses and security properties (TLS 1.3, ALPN once the handshake completed).
    public var info: ConnectionInfo {
        ConnectionInfo(localAddress: BSDSocket.transportAddress(local), remoteAddress: BSDSocket.transportAddress(remote),
                       isSecure: true, negotiatedALPN: shared.withLock { $0.alpn }, tlsVersion: .v1_3)
    }

    var isTaken: Bool { shared.withLock { $0.taken } }
    var isHandedOver: Bool { shared.withLock { $0.handedOver } }
    func markTaken() { shared.withLock { $0.taken = true } }

    // MARK: Engine thread

    /// Creates the ngtcp2 connection for a client Initial. False if that fails.
    func open(context: OpaquePointer, header: inout ngtcp2_pkt_hd, path: inout ngtcp2_path) -> Bool {
        let configuration = engine.configuration
        var params = photon_quic_params(
            max_streams_bidi: UInt64(configuration.maxStreamsBidirectional),
            max_streams_uni: UInt64(configuration.maxStreamsUnidirectional),
            max_data: UInt64(configuration.initialMaxData),
            max_stream_data_bidi_local: UInt64(configuration.initialMaxStreamDataBidirectionalLocal),
            max_stream_data_bidi_remote: UInt64(configuration.initialMaxStreamDataBidirectionalRemote),
            max_stream_data_uni: UInt64(configuration.initialMaxStreamDataUnidirectional),
            idle_timeout_ns: UInt64(configuration.idleTimeoutMilliseconds) * 1_000_000,
            ack_threshold: configuration.immediateAcknowledgements ? 1 : 0)
        var callbacks = Self.callbacks
        var error: Int32 = 0
        let made = photon_quic_server_new(context, &header, &path, &callbacks, &params, engine.shard,
                                          Unmanaged.passUnretained(self).toOpaque(), &error)
        guard let made else { return false }
        quic = made
        conn = photon_quic_conn_get(made)
        return true
    }

    /// `accepting`: the datagram the connection was accepted for, its first.
    func receive(_ bytes: UnsafePointer<UInt8>, count: Int, path: inout ngtcp2_path, accepting: Bool = false) {
        guard let conn else { return }
        var info = ngtcp2_pkt_info()
        let rv = photon_conn_read_pkt(conn, &path, &info, bytes, count, photon_quic_now())
        if rv != 0 {
            switch rv {
            case NGTCP2_ERR_DROP_CONN where accepting:
                // #0237: a client Initial without CRYPTO data, the probe a client whose first
                // flight was lost sends when its PTO fires. OpenSSL's QUIC client (curl) probes
                // with PING only and resends its ClientHello only once a packet sent after it is
                // acknowledged; dropped here, every probe was dropped the same way and the
                // client never connected. Its acknowledgement makes the client declare the
                // first flight lost and send it again (ngtcp2 processed the packet before it
                // returned DROP_CONN, so the connection can answer it). A first Initial that
                // could not be decrypted leaves nothing to acknowledge: dropped.
                if flush() == 0 { terminate(nil) }
            case NGTCP2_ERR_DRAINING, NGTCP2_ERR_CLOSING, NGTCP2_ERR_DROP_CONN, NGTCP2_ERR_RETRY:
                // The peer closed, or the connection cannot continue. RETRY: a later Initial of a
                // split ClientHello came first; drop the state (no Retry support) and let the
                // client's retransmission start a fresh connection.
                terminate(nil)
            case NGTCP2_ERR_CRYPTO:
                var ccerr = ngtcp2_ccerr()
                ngtcp2_ccerr_default(&ccerr)
                ngtcp2_ccerr_set_tls_alert(&ccerr, ngtcp2_conn_get_tls_alert(conn), nil, 0)
                closeWith(&ccerr)
            default:
                var ccerr = ngtcp2_ccerr()
                ngtcp2_ccerr_default(&ccerr)
                ngtcp2_ccerr_set_liberr(&ccerr, rv, nil, 0)
                closeWith(&ccerr)
            }
            return
        }
        // Flushed at the end of the pass (#0213), after the tasks this datagram woke have run:
        // the acknowledgement then rides in the response's packet, and a burst of datagrams
        // for one connection is answered once.
        markNeedsFlush()
    }

    func handleExpiry(now: UInt64) {
        guard let conn else { return }
        let rv = ngtcp2_conn_handle_expiry(conn, now)
        if rv == NGTCP2_ERR_IDLE_CLOSE { return terminate(nil) }
        if rv != 0 {
            var ccerr = ngtcp2_ccerr()
            ngtcp2_ccerr_default(&ccerr)
            ngtcp2_ccerr_set_liberr(&ccerr, rv, nil, 0)
            return closeWith(&ccerr)
        }
        // At the end of the pass too (#0213): an acknowledgement that fell due waits for the
        // tasks that run first, and rides in their packet.
        markNeedsFlush()
    }

    /// Writes every packet ngtcp2 has ready: stream data round-robin, then acknowledgements and
    /// control frames. Stops when ngtcp2 has nothing more (or congestion control says wait).
    /// The number of datagrams sent.
    @discardableResult
    func flush() -> Int {
        guard let conn else { return 0 }
        if pendingConnectionCredit > 0 {
            for stream in creditStreams {
                _ = ngtcp2_conn_extend_max_stream_offset(conn, stream.id, stream.pendingCredit)
                stream.pendingCredit = 0
            }
            creditStreams.removeAll(keepingCapacity: true)
            ngtcp2_conn_extend_max_offset(conn, pendingConnectionCredit)
            pendingConnectionCredit = 0
        }
        let path = engine.pathStorage
        var info = ngtcp2_pkt_info()
        let buffer = engine.sendBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        let capacity = Int(ngtcp2_conn_get_max_tx_udp_payload_size(conn))
        var skipped: Set<Int64> = []
        var packets = 0
        var heldBack = false
        let now = photon_quic_now()
        var wroteEverything = false
        while packets < 256 {
            let candidate = streams.values.first { !skipped.contains($0.id) && $0.hasDataToWrite }
            if candidate == nil && skipped.isEmpty { wroteEverything = true }
            var dataLength: ngtcp2_ssize = -1
            var written: ngtcp2_ssize = 0
            ngtcp2_path_storage_zero(path)
            if let candidate {
                let (vector, fin) = candidate.nextWrite()
                var vec = vector
                let flags = UInt32(fin ? NGTCP2_WRITE_STREAM_FLAG_FIN : 0)
                written = photon_conn_writev_stream(conn, &path.pointee.path, &info, buffer, capacity, &dataLength,
                                                    flags, candidate.id, &vec, vec.len > 0 ? 1 : 0, now)
                if written < 0 {
                    switch Int32(written) {
                    case NGTCP2_ERR_STREAM_DATA_BLOCKED:
                        candidate.setBlocked()
                        skipped.insert(candidate.id)
                        continue
                    case NGTCP2_ERR_STREAM_SHUT_WR, NGTCP2_ERR_STREAM_NOT_FOUND:
                        candidate.writeEnded()
                        skipped.insert(candidate.id)
                        continue
                    default:
                        failWrite(Int32(written))
                        return packets
                    }
                }
                if dataLength >= 0 {
                    candidate.didWrite(Int(dataLength), finIncluded: fin && Int(dataLength) == vec.len)
                } else if written > 0 && ngtcp2_conn_get_max_data_left(conn) > 0 {
                    // A packet of its own without the stream's data (#0228): PATH_CHALLENGE or
                    // PATH_RESPONSE (a client that migrated or rebound), or a PMTUD probe. The
                    // stream still has credit: it goes in the next packet, not after the next
                    // flush (which only an expiry might bring, up to a path validation's 3 s).
                } else {
                    skipped.insert(candidate.id)   // connection-level flow control: try others
                }
            } else {
                written = photon_conn_writev_stream(conn, &path.pointee.path, &info, buffer, capacity, &dataLength,
                                                    0, -1, nil, 0, now)
                if written < 0 {
                    failWrite(Int32(written))
                    return packets
                }
            }
            if written == 0 {
                if candidate != nil {
                    heldBack = true   // pacing or congestion control: not flow control (skipped above)
                    skipped.insert(candidate!.id)
                    if skipped.count < streams.count { continue }
                }
                break
            }
            engine.send(Int(written), path: path.pointee.path, for: self)
            packets += 1
        }
        if wroteEverything && !heldBack { unwrittenFinalBytes = 0 }
        // The pacing timer only when it holds packets back (#0222).
        expiry = photon_conn_flushed(conn, now, heldBack || packets >= 256 ? 1 : 0)
        engine.expiries.update(self)
        return packets
    }

    private func failWrite(_ rv: Int32) {
        var ccerr = ngtcp2_ccerr()
        ngtcp2_ccerr_default(&ccerr)
        ngtcp2_ccerr_set_liberr(&ccerr, rv, nil, 0)
        closeWith(&ccerr)
    }

    /// Sends CONNECTION_CLOSE with an application error code and ends the connection.
    func closeNow(applicationError: UInt64) {
        guard conn != nil else { return }
        var ccerr = ngtcp2_ccerr()
        ngtcp2_ccerr_default(&ccerr)
        ngtcp2_ccerr_set_application_error(&ccerr, applicationError, nil, 0)
        closeWith(&ccerr)
    }

    private func closeWith(_ ccerr: inout ngtcp2_ccerr) {
        guard let conn else { return }
        if ngtcp2_conn_in_closing_period(conn) == 0 && ngtcp2_conn_in_draining_period(conn) == 0 {
            let path = engine.pathStorage
            ngtcp2_path_storage_zero(path)
            var info = ngtcp2_pkt_info()
            let written = photon_conn_write_connection_close(
                conn, &path.pointee.path, &info, engine.sendBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                Int(ngtcp2_conn_get_max_tx_udp_payload_size(conn)), &ccerr, photon_quic_now())
            if written > 0 { engine.send(Int(written), path: path.pointee.path, for: self) }
        }
        terminate(TransportError.connectionReset)
    }

    /// Ends the connection: fails its streams, ends ``inboundStreams``, drops its routes. Not
    /// called from inside an ngtcp2 callback.
    func terminate(_ failure: TransportError?) {
        guard conn != nil else { return }
        conn = nil
        shared.withLock { $0.closed = true }
        for stream in streams.values { stream.connectionEnded(failure ?? .closed) }
        streams.removeAll()
        for stream in creditStreams { stream.pendingCredit = 0 }
        creditStreams.removeAll()
        pendingConnectionCredit = 0
        inbound.finish()
        engine.remove(self)
        if let quic { photon_quic_conn_free(quic) }
        quic = nil
    }

    /// Routes datagrams for `id` (a connection ID this server issued for the connection, or the
    /// client's original destination ID) to this connection. ngtcp2 reports every ID it issues
    /// through get_new_connection_id and every one it retires through remove_connection_id, so
    /// the routes are exact at all times: a client may use a new ID as soon as it sees it, even
    /// in a packet that arrives before this connection's next read.
    func addRoute(_ id: QUICConnectionID) {
        guard !routeIDs.contains(id) else { return }
        routeIDs.append(id)
        engine.addRoute(id, to: self)
    }

    func removeRoute(_ id: QUICConnectionID) {
        routeIDs.removeAll { $0 == id }
        engine.removeRoute(id, of: self)
    }

    /// Routes the client's original destination ID and the ID ngtcp2 was created with.
    func addInitialRoutes(original: QUICConnectionID) {
        originalDestination = original
        addRoute(original)
        guard let conn else { return }
        var cids = [ngtcp2_cid](repeating: ngtcp2_cid(), count: ngtcp2_conn_get_scid(conn, nil))
        _ = ngtcp2_conn_get_scid(conn, &cids)
        for cid in cids { addRoute(QUICConnectionID(cid)) }
    }

    // MARK: Callback targets (engine thread, inside ngtcp2 calls)

    func handshakeCompleted() {
        guard let quic else { return }
        var data: UnsafePointer<UInt8>?
        var length: UInt32 = 0
        photon_quic_conn_alpn(quic, &data, &length)
        let alpn = data.map { String(decoding: UnsafeBufferPointer(start: $0, count: Int(length)), as: UTF8.self) }
        shared.withLock { $0.alpn = alpn; $0.handedOver = true }
        handshakeEnded()
        if !engine.handOver(self) {
            // Over the accept limit or the listener closed: close it once the call returns.
            engine.perform { [self] in closeNow(applicationError: engine.closeApplicationError) }
        }
    }

    func streamOpened(_ id: Int64) {
        let stream = NGTCP2QUICStreamTransport(connection: self, id: id)
        streams[id] = stream
        if !inbound.trySend(stream) {
            streams[id] = nil
            if let conn { ngtcp2_conn_shutdown_stream(conn, 0, id, engine.configuration.rejectedStreamErrorCode) }
        }
    }

    // MARK: ngtcp2 callbacks

    static func from(_ userData: UnsafeMutableRawPointer?) -> NGTCP2QUICConnection {
        Unmanaged<NGTCP2QUICConnection>.fromOpaque(userData!).takeUnretainedValue()
    }

    static let callbacks: ngtcp2_callbacks = {
        var callbacks = ngtcp2_callbacks()
        callbacks.handshake_completed = { _, userData in
            NGTCP2QUICConnection.from(userData).handshakeCompleted()
            return 0
        }
        callbacks.stream_open = { _, streamID, userData in
            NGTCP2QUICConnection.from(userData).streamOpened(streamID)
            return 0
        }
        callbacks.recv_stream_data = { _, flags, streamID, _, data, length, userData, _ in
            let connection = NGTCP2QUICConnection.from(userData)
            let fin = flags & UInt32(NGTCP2_STREAM_DATA_FLAG_FIN) != 0
            connection.streams[streamID]?.received(data, count: length, fin: fin)
            return 0
        }
        callbacks.acked_stream_data_offset = { _, streamID, offset, length, userData, _ in
            NGTCP2QUICConnection.from(userData).streams[streamID]?.acknowledged(through: offset + length)
            return 0
        }
        callbacks.stream_close = { _, flags, streamID, code, userData, _ in
            let connection = NGTCP2QUICConnection.from(userData)
            let hasCode = flags & UInt32(NGTCP2_STREAM_CLOSE_FLAG_APP_ERROR_CODE_SET) != 0
            connection.streams.removeValue(forKey: streamID)?.closedByTransport(applicationError: hasCode ? code : nil)
            return 0
        }
        callbacks.stream_reset = { _, streamID, _, code, userData, _ in
            NGTCP2QUICConnection.from(userData).streams[streamID]?.peerReset(code)
            return 0
        }
        callbacks.stream_stop_sending = { _, streamID, code, userData, _ in
            NGTCP2QUICConnection.from(userData).streams[streamID]?.peerStopSending(code)
            return 0
        }
        callbacks.extend_max_stream_data = { _, streamID, _, userData, _ in
            NGTCP2QUICConnection.from(userData).streams[streamID]?.unblock()
            return 0
        }
        callbacks.get_new_connection_id = { _, cid, token, length, userData in
            let connection = NGTCP2QUICConnection.from(userData)
            guard let cid, photon_quic_fill_connection_id(cid, token, length, connection.engine.shard) == 0 else {
                return NGTCP2_ERR_CALLBACK_FAILURE
            }
            connection.addRoute(QUICConnectionID(cid.pointee))
            return 0
        }
        callbacks.remove_connection_id = { _, cid, userData in
            if let cid { NGTCP2QUICConnection.from(userData).removeRoute(QUICConnectionID(cid.pointee)) }
            return 0
        }
        return callbacks
    }()
}
#endif
