public import HTTPCore
import Synchronization

/// Errors thrown by ``WebSocket``.
public enum WebSocketError: Error, Sendable, Hashable {
    /// The connection is closing or closed; nothing more can be sent.
    case closed
    /// The close code may not be sent (RFC 6455 §7.4).
    case invalidCloseCode(WebSocketCloseCode)
    /// A close reason longer than 123 UTF-8 bytes (a control frame holds 125).
    case closeReasonTooLong
    /// A ping payload longer than 125 bytes.
    case pingPayloadTooLong
    /// No pong answered ``WebSocket/ping(_:timeout:)`` within its timeout. The connection
    /// stays open; the application decides what to do.
    case pingTimedOut
}

/// Limits and timeouts of a WebSocket session.
public struct WebSocketConfiguration: Sendable, Hashable {
    /// Largest payload of one received frame (1009 beyond).
    public var maxFrameSize: Int
    /// Largest received message after reassembly (1009 beyond).
    public var maxMessageSize: Int
    /// How long to wait for the peer's Close after ours, or for its end of stream after the
    /// handshake, before the transport is closed anyway. It starts once a peer reading
    /// 16 KiB/s would have taken everything sent, counting at most 4 MiB (256 s), so that a
    /// slow peer still gets what was sent before the Close (#0305).
    public var closeTimeout: Duration
    /// Received messages buffered for the application before reading stops (backpressure).
    public var inboundMessageCapacity: Int
    /// Frames queued for sending before `send` suspends.
    public var outboundFrameCapacity: Int
    /// Largest single read from the transport.
    public var receiveSize: Int
    /// permessage-deflate (RFC 7692, #0110): `nil` (the default) declines the extension;
    /// otherwise ``WebSocketUpgrade`` accepts a client's offer on these terms. The inflated
    /// size of a received message is bounded by ``maxMessageSize``.
    public var compression: PerMessageDeflate.Configuration?
    /// Automatic keepalive (#0137): when nothing has arrived from the peer for
    /// ``Keepalive/interval``, the session sends a ping; when nothing arrives within
    /// ``Keepalive/timeout`` after it, the peer is presumed gone and the connection closes
    /// as 1006 (abnormal closure). `nil` turns it off. The default (20 s, 10 s) keeps a quiet
    /// HTTP/3 stream below QUIC's 30 s idle timeout and drops a vanished peer within 30 s.
    /// After a large send the peer gets longer: it cannot answer before it has taken the bytes
    /// ahead of the ping, so the timeout starts once a 16 KiB/s peer would have them (#0304).
    public var keepalive: Keepalive?

    /// Keepalive timing; see ``WebSocketConfiguration/keepalive``.
    public struct Keepalive: Sendable, Hashable {
        /// How long the peer may be silent before the session pings it. Keep it below any
        /// idle timeout on the path (QUIC's is 30 s by default; proxies and NATs often 60 s).
        public var interval: Duration
        /// How long after the ping something (its pong or any frame) must arrive.
        public var timeout: Duration
        /// The slowest peer, in bytes per second, that is not presumed gone while it takes
        /// what was sent.
        var slowestRate = 16 * 1024
        /// The most sent bytes assumed to be still on their way. Transports do not report the
        /// number; 4 MiB is the largest TCP send buffer that macOS and Linux tune to by default.
        var maxBuffered = 4 * 1024 * 1024

        public init(interval: Duration = .seconds(20), timeout: Duration = .seconds(10)) {
            precondition(interval > .zero && timeout > .zero)
            self.interval = interval
            self.timeout = timeout
        }
    }

    public init(
        maxFrameSize: Int = 16 * 1024 * 1024,
        maxMessageSize: Int = 16 * 1024 * 1024,
        closeTimeout: Duration = .seconds(5),
        inboundMessageCapacity: Int = 1,
        outboundFrameCapacity: Int = 8,
        receiveSize: Int = 64 * 1024,
        compression: PerMessageDeflate.Configuration? = nil,
        keepalive: Keepalive? = Keepalive()
    ) {
        precondition(maxFrameSize >= 125 && maxMessageSize >= 0 && inboundMessageCapacity >= 1
                     && outboundFrameCapacity >= 1 && receiveSize > 0)
        self.maxFrameSize = maxFrameSize
        self.maxMessageSize = maxMessageSize
        self.closeTimeout = closeTimeout
        self.inboundMessageCapacity = inboundMessageCapacity
        self.outboundFrameCapacity = outboundFrameCapacity
        self.receiveSize = receiveSize
        self.compression = compression
        self.keepalive = keepalive
    }
}

/// One WebSocket connection (RFC 6455): the server end, from ``WebSocketUpgrade``, or the
/// client end, from ``connect(to:path:headers:subprotocols:configuration:httpConfiguration:_:)``
/// (#0180).
///
/// Received messages arrive through ``messages``, an `AsyncSequence` that ends when the
/// connection closes. Reading is demand-driven: the session buffers at most
/// ``WebSocketConfiguration/inboundMessageCapacity`` messages, then stops reading the
/// transport until the application takes one, so a slow reader slows the peer. ``send(_:)``
/// suspends while ``WebSocketConfiguration/outboundFrameCapacity`` frames wait for the
/// transport. Control frames do not wait for the application: while it has not taken a
/// message, the session keeps reading up to the next data frame, so pings are answered and
/// pongs and Close are seen. Pings are answered automatically; ``ping(_:timeout:)`` sends one
/// and waits for its pong; ``WebSocketConfiguration/keepalive`` pings an idle peer and drops
/// one that stopped answering.
///
/// The session runs over any ``ByteStreamTransport`` (an HTTP/1.1 connection after `101`
/// today, an HTTP/2 or HTTP/3 extended CONNECT stream later), started by
/// ``run(over:subprotocol:configuration:handler:)``.
public final class WebSocket: Sendable {
    /// The subprotocol agreed in the handshake, if any.
    public let subprotocol: String?
    /// The permessage-deflate parameters agreed in the handshake, or `nil` when messages are
    /// not compressed.
    public let compression: PerMessageDeflate.Parameters?
    /// The underlying connection's addresses.
    public let connectionInfo: ConnectionInfo
    public let configuration: WebSocketConfiguration

    struct Outbound: Sendable {
        var opcode: WSOpcode
        var payload: ByteBuffer
        /// The last frame: shut down the sending side after it.
        var endOfStream = false
        /// Not a frame: wakes an idle writer to send the ping ``WSKeepalive`` requested.
        var wakesForKeepalive = false
    }

    struct PingWaiter: Sendable {
        var payload: ByteBuffer
        var signal: ShutdownSignal
    }

    struct Shared: Sendable {
        var connection: WSConnection
        var pingWaiters: [UInt64: PingWaiter] = [:]
        var answeredPings: Set<UInt64> = []
        var nextPingID: UInt64 = 0
        var readerFinished = false
        var writerFinished = false
        /// A delivered message the inbound queue had no room for; the reader stops before the
        /// next data frame until the application takes it.
        var pending: WebSocketMessage?
        /// The session ended while a message was pending: finish ``inbound`` once it is taken.
        var finishInboundAfterPending = false
        /// The application stopped reading ``messages``.
        var inboundAbandoned = false
        /// The reader waits for the application (``WSConnection/Action/awaitApplication``).
        var awaitingApplication = false
        /// Also there when keepalive is off, for ``WSKeepalive/closeDeadline(startedAt:timeout:)``;
        /// it asks for no pings then, because no ``keepaliveLoop(_:)`` runs.
        var keepalive: WSKeepalive
    }

    let inbound: BoundedAsyncQueue<WebSocketMessage>
    let outbound: BoundedAsyncQueue<Outbound>
    let shared: Mutex<Shared>
    /// Wakes the reader when the application takes the pending message (or abandons reading).
    let applicationTook = BoundedAsyncQueue<Void>(capacity: 1)
    /// Triggered when a Close frame is queued or the peer's stream ended: starts the close timer.
    let closeStarted = ShutdownSignal()
    /// Compresses outgoing data messages; used only by the writer task.
    let deflater: PerMessageDeflate.Deflater?

    /// The client end (#0180): outgoing frames are masked, incoming ones must not be.
    let isClient: Bool

    init(subprotocol: String?, connectionInfo: ConnectionInfo, configuration: WebSocketConfiguration,
         compression: PerMessageDeflate.Parameters? = nil, deflater: PerMessageDeflate.Deflater? = nil,
         inflater: PerMessageDeflate.Inflater? = nil, isClient: Bool = false) {
        self.subprotocol = subprotocol
        self.connectionInfo = connectionInfo
        self.configuration = configuration
        self.compression = compression
        self.deflater = deflater
        self.isClient = isClient
        inbound = BoundedAsyncQueue(capacity: configuration.inboundMessageCapacity)
        outbound = BoundedAsyncQueue(capacity: configuration.outboundFrameCapacity)
        shared = Mutex(Shared(connection: WSConnection(configuration: .init(
            maxFrameSize: configuration.maxFrameSize, maxMessageSize: configuration.maxMessageSize,
            isClient: isClient), inflater: inflater),
            keepalive: WSKeepalive(configuration.keepalive ?? .init(), now: .now)))
    }

    /// Compressed messages received so far.
    var compressedMessagesReceived: Int { shared.withLock { $0.connection.compressedMessages } }

    // MARK: Application API

    /// Received messages, in order. Iteration ends when the connection closes. Iterate from
    /// one task at a time.
    public var messages: Messages { Messages(socket: self) }

    public struct Messages: AsyncSequence, Sendable {
        public typealias Element = WebSocketMessage
        public typealias Failure = Never
        let socket: WebSocket

        public func makeAsyncIterator() -> Iterator { Iterator(socket: socket) }

        public struct Iterator: AsyncIteratorProtocol {
            let socket: WebSocket
            public mutating func next() async -> WebSocketMessage? {
                let message = await socket.inbound.next()
                socket.promotePending()
                return message
            }
        }
    }

    /// Moves the pending message into the room the application just made, and wakes the reader.
    func promotePending() {
        let promoted = shared.withLock { shared -> Bool in
            guard let message = shared.pending, inbound.trySend(message) else { return false }
            shared.pending = nil
            if shared.finishInboundAfterPending { inbound.finish() }
            return true
        }
        if promoted { _ = applicationTook.trySend(()) }
    }

    /// Hands a received message to the application without waiting for it: into the inbound
    /// queue, or, when that is full, into the single pending slot.
    func deliver(_ message: WebSocketMessage) {
        shared.withLock { shared in
            guard !shared.inboundAbandoned, !inbound.trySend(message) else { return }
            shared.pending = message
        }
    }

    /// The connection state.
    public var state: WSConnection.State { shared.withLock { $0.connection.state } }

    /// The code the peer closed with (``WebSocketCloseCode/noStatusReceived`` for a Close
    /// without one, ``WebSocketCloseCode/abnormalClosure`` if the stream ended without a
    /// Close), or `nil` while no Close was received.
    public var closeCode: WebSocketCloseCode? { shared.withLock { $0.connection.receivedCloseCode } }

    /// The reason in the peer's Close frame.
    public var closeReason: String { shared.withLock { $0.connection.receivedCloseReason } }

    /// The code that failed the connection when the peer violated the protocol.
    public var failureCode: WebSocketCloseCode? { shared.withLock { $0.connection.failure } }

    /// Sends a message as one frame. Suspends while the outbound queue is full.
    public func send(_ message: WebSocketMessage) async throws {
        switch message {
        case .text(let text):
            var payload = ByteBuffer(capacity: text.utf8.count)
            payload.append(contentsOf: text.utf8)
            try await enqueue(Outbound(opcode: .text, payload: payload))
        case .binary(let bytes):
            try await enqueue(Outbound(opcode: .binary, payload: bytes))
        }
    }

    /// Sends a text message.
    public func send(text: String) async throws {
        try await send(.text(text))
    }

    /// Sends a binary message.
    public func send(binary: ByteBuffer) async throws {
        try await send(.binary(binary))
    }

    /// Sends a ping and waits up to `timeout` for a pong with the same payload.
    ///
    /// The pong is seen even while the application is not reading ``messages``, unless the
    /// peer sent a data message ahead of it that is still waiting behind an unread one.
    ///
    /// - Throws: ``WebSocketError/pingTimedOut`` when no pong arrives in time (the connection
    ///   stays open), ``WebSocketError/closed`` if the connection closes first.
    public func ping(_ payload: ByteBuffer = ByteBuffer(), timeout: Duration = .seconds(10)) async throws {
        guard payload.readableBytes <= 125 else { throw WebSocketError.pingPayloadTooLong }
        let signal = ShutdownSignal()
        let id = try shared.withLock { shared throws(WebSocketError) -> UInt64 in
            guard shared.connection.state == .open, !shared.readerFinished else { throw .closed }
            let id = shared.nextPingID
            shared.nextPingID &+= 1
            shared.pingWaiters[id] = PingWaiter(payload: payload, signal: signal)
            return id
        }
        do {
            try await enqueue(Outbound(opcode: .ping, payload: payload))
        } catch {
            _ = shared.withLock { $0.pingWaiters.removeValue(forKey: id) }
            throw error
        }
        let timedOut = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await signal.wait(); return false }
            group.addTask {
                do { try await LoopTimer.sleep(for: timeout) } catch { return false }
                return true
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        let answered = shared.withLock { shared -> Bool in
            shared.pingWaiters.removeValue(forKey: id)
            return shared.answeredPings.remove(id) != nil
        }
        if answered { return }
        try Task.checkCancellation()
        throw timedOut ? WebSocketError.pingTimedOut : WebSocketError.closed
    }

    /// Starts the close handshake with `code` and `reason`. Returns once the Close frame is
    /// queued; ``messages`` ends when the peer answers (or the close timeout passes). Closing
    /// a connection that is already closing does nothing.
    public func close(code: WebSocketCloseCode = .normalClosure, reason: String = "") async throws {
        guard code.isValidOnTheWire else { throw WebSocketError.invalidCloseCode(code) }
        guard reason.utf8.count <= 123 else { throw WebSocketError.closeReasonTooLong }
        let action = shared.withLock { $0.connection.handle(.closeRequested(code, reason: reason)) }
        guard case .sendClose(let code, let reason, _) = action else { return }
        closeStarted.trigger()
        try? await outbound.send(Outbound(opcode: .close, payload: WSFrameWriter.closePayload(code: code, reason: reason)))
    }

    func enqueue(_ frame: Outbound) async throws {
        guard state == .open else { throw WebSocketError.closed }
        do {
            try await outbound.send(frame)
        } catch is BoundedAsyncQueueFinishedError {
            throw WebSocketError.closed
        }
    }

    // MARK: Session

    enum Role { case reader, writer, handler, timer, shutdownWatcher, keepalive }

    /// Runs a WebSocket session over `transport` (after the handshake) until the connection
    /// closes and `handler` returns, then closes the transport.
    ///
    /// When `handler` returns while the connection is open, the session closes it with 1000;
    /// when it throws, with 1011. When `shutdown` triggers (the server is draining, from the
    /// tunnel's ``TunnelContext``), the session starts the close handshake with 1001 Going
    /// Away; the handler sees ``messages`` end once the peer answers (#0116). The session
    /// reads, writes and times the close handshake in child tasks of one task group; nothing
    /// outlives this call.
    ///
    /// `compression` is the permessage-deflate agreement from the handshake
    /// (``PerMessageDeflate/negotiate(offers:configuration:)``); with it, data messages are
    /// compressed per message and RSV1 messages from the peer are inflated.
    public static func run<T: ByteStreamTransport>(
        over transport: T,
        subprotocol: String? = nil,
        configuration: WebSocketConfiguration = WebSocketConfiguration(),
        compression: PerMessageDeflate.Parameters? = nil,
        shutdown: ShutdownSignal? = nil,
        handler: @escaping @Sendable (WebSocket) async throws -> Void
    ) async {
        _ = await runSession(over: transport, subprotocol: subprotocol, configuration: configuration,
                             compression: compression, shutdown: shutdown, isClient: false, handler: handler)
    }

    /// ``run(over:subprotocol:configuration:compression:shutdown:handler:)`` for either end;
    /// returns the error `handler` threw, if any (#0180).
    static func runSession<T: ByteStreamTransport>(
        over transport: T,
        subprotocol: String?,
        configuration: WebSocketConfiguration,
        compression: PerMessageDeflate.Parameters?,
        shutdown: ShutdownSignal?,
        isClient: Bool,
        handler: @escaping @Sendable (WebSocket) async throws -> Void
    ) async -> (any Error)? {
        var deflater: PerMessageDeflate.Deflater?
        var inflater: PerMessageDeflate.Inflater?
        if let compression {
            deflater = PerMessageDeflate.Deflater(compression)
            inflater = PerMessageDeflate.Inflater(compression)
            guard deflater != nil, inflater != nil else {
                // zlib could not allocate its state: refuse the session with 1011.
                var frame = ByteBuffer()
                WSFrameWriter.appendFrame(opcode: .close, payload: WSFrameWriter.closePayload(code: .internalServerError),
                                          into: &frame)
                try? await transport.send(frame, endOfStream: true)
                await transport.close(.normal)
                return nil
            }
        }
        let socket = WebSocket(subprotocol: subprotocol, connectionInfo: transport.info, configuration: configuration,
                               compression: compression, deflater: deflater, inflater: inflater, isClient: isClient)
        let handlerError = Mutex<(any Error)?>(nil)
        await withTaskGroup(of: Role.self) { group in
            group.addTask { await socket.readLoop(transport); return .reader }
            group.addTask { await socket.writeLoop(transport); return .writer }
            group.addTask { await socket.closeTimer(transport); return .timer }
            if configuration.keepalive != nil {
                group.addTask { await socket.keepaliveLoop(transport); return .keepalive }
            }
            if let shutdown {
                group.addTask {
                    await shutdown.wait()
                    if shutdown.isTriggered && !Task.isCancelled {
                        try? await socket.close(code: .goingAway)
                    }
                    return .shutdownWatcher
                }
            }
            group.addTask {
                do {
                    try await handler(socket)
                    try? await socket.close(code: .normalClosure)
                } catch {
                    handlerError.withLock { $0 = error }
                    try? await socket.close(code: .internalServerError)
                }
                socket.abandonInbound()
                return .handler
            }
            var running = 3
            while let role = await group.next() {
                if role == .reader || role == .writer || role == .handler {
                    running -= 1
                    if running == 0 { group.cancelAll() }
                }
            }
        }
        await transport.close(.normal)
        return handlerError.withLock { $0 }
    }

    /// The application stopped reading: drop what is buffered and whatever arrives later, so
    /// the reader never waits for it.
    func abandonInbound() {
        shared.withLock { shared in
            shared.inboundAbandoned = true
            shared.pending = nil
        }
        inbound.finish()
        while inbound.tryNext() != nil {}
        _ = applicationTook.trySend(())
    }

    func readLoop<T: ByteStreamTransport>(_ transport: T) async {
        var buffer = ByteBuffer(capacity: configuration.receiveSize)
        /// After our final Close: discard input until the peer's end of stream.
        var draining = false
        var received = false
        reading: while true {
            if !draining {
                processing: while true {
                    let action = shared.withLock { shared in
                        if received { shared.keepalive.received(at: .now) }
                        shared.connection.holdsDataFrames = shared.pending != nil
                        return shared.connection.process(&buffer)
                    }
                    received = false
                    switch action {
                    case .needMoreBytes, .none:
                        break processing
                    case .deliver(let message):
                        deliver(message)
                    case .awaitApplication:
                        // The application is behind and a data frame is next: read nothing more
                        // until it takes the pending message (backpressure on the peer).
                        shared.withLock { $0.awaitingApplication = true }
                        while shared.withLock({ $0.pending != nil }) {
                            guard await applicationTook.next() != nil else {
                                shared.withLock { $0.awaitingApplication = false }
                                break reading
                            }
                        }
                        shared.withLock { $0.awaitingApplication = false }
                    case .sendPong(let payload):
                        try? await outbound.send(Outbound(opcode: .pong, payload: payload))
                    case .receivedPong(let payload):
                        shared.withLock { $0.keepalive.receivedPong(payload, at: .now) }
                        answerPings(payload)
                    case .sendClose(let code, let reason, let thenCloseTransport):
                        closeStarted.trigger()
                        let payload = WSFrameWriter.closePayload(code: code, reason: reason)
                        try? await outbound.send(Outbound(opcode: .close, payload: payload, endOfStream: thenCloseTransport))
                        if thenCloseTransport {
                            endApplicationSide()
                            draining = true
                            break processing
                        }
                    case .closeTransport:
                        break reading
                    }
                }
            }
            if draining { buffer.clear() } else { buffer.discardReadBytes() }
            let count: Int
            do {
                count = try await transport.receive(into: &buffer, maxLength: configuration.receiveSize)
            } catch {
                _ = shared.withLock { $0.connection.handle(.endOfStream) }
                break reading
            }
            if count == 0 {
                _ = shared.withLock { $0.connection.handle(.endOfStream) }
                break reading
            }
            received = true
        }
        shared.withLock { $0.readerFinished = true }
        endApplicationSide()
        // The writer may be stuck in a send to a peer that takes nothing more.
        closeStarted.trigger()
    }

    /// Ends ``messages``, stops accepting frames once the queued ones are written, and fails
    /// waiting pings.
    func endApplicationSide() {
        shared.withLock { shared in
            // A pending message is still delivered; ``messages`` ends after it.
            if shared.pending != nil {
                shared.finishInboundAfterPending = true
            } else {
                inbound.finish()
            }
        }
        outbound.finish()
        let waiters = shared.withLock { shared -> [PingWaiter] in
            defer { shared.pingWaiters = [:] }
            return Array(shared.pingWaiters.values)
        }
        for waiter in waiters { waiter.signal.trigger() }
    }

    func answerPings(_ payload: ByteBuffer) {
        let signals = shared.withLock { shared -> [ShutdownSignal] in
            var signals: [ShutdownSignal] = []
            for (id, waiter) in shared.pingWaiters where waiter.payload == payload {
                shared.answeredPings.insert(id)
                signals.append(waiter.signal)
            }
            return signals
        }
        for signal in signals { signal.trigger() }
    }

    func writeLoop<T: ByteStreamTransport>(_ transport: T) async {
        var frame = ByteBuffer(capacity: 256)
        var compressed = ByteBuffer()
        var closeSent = false
        defer { shared.withLock { $0.writerFinished = true } }
        for await item in outbound {
            // Nothing follows a Close (RFC 6455 §5.5.1); late frames are dropped.
            if closeSent { continue }
            closeSent = item.opcode == .close
            do {
                var pingRequested = item.wakesForKeepalive
                if !pingRequested {
                    pingRequested = try await writeFrame(item, frame: &frame, compressed: &compressed, to: transport)
                }
                if pingRequested && !closeSent { try await writeKeepalivePing(frame: &frame, to: transport) }
            } catch {
                await abandonWrites(transport)
                return
            }
            // Do not keep a large message's buffers for the rest of the connection.
            if compressed.capacity > 256 * 1024 { compressed = ByteBuffer() }
            if frame.capacity > 256 * 1024 { frame = ByteBuffer(capacity: 256) }
        }
    }

    /// Writes one frame, using `frame` and `compressed` as scratch space. Returns whether
    /// keepalive wants a ping sent.
    func writeFrame<T: ByteStreamTransport>(_ item: Outbound, frame: inout ByteBuffer, compressed: inout ByteBuffer,
                                            to transport: T) async throws -> Bool {
        frame.clear()
        if isClient {
            // A client masks every frame with a fresh key (RFC 6455 §5.3): copy the payload
            // through the mask. The client never negotiates permessage-deflate.
            let key = UInt32.random(in: .min ... .max)
            WSFrameWriter.appendHeader(opcode: item.opcode, payloadLength: item.payload.readableBytes,
                                       maskKey: key, into: &frame)
            WSMasking.appendMasked(item.payload, key: key, offset: 0, into: &frame)
            return try await write(frame, endOfStream: item.endOfStream, to: transport)
        }
        if let deflater, !item.opcode.isControl,
           let length = deflater.compress(item.payload, into: &compressed) {
            // permessage-deflate: one frame with RSV1, the deflate data without its tail.
            WSFrameWriter.appendHeader(reservedBits: 0x40, opcode: item.opcode, payloadLength: length, into: &frame)
            frame.append(ByteView(offset: compressed.readerIndex, length: length), from: compressed)
            return try await write(frame, endOfStream: item.endOfStream, to: transport)
        }
        WSFrameWriter.appendHeader(opcode: item.opcode, payloadLength: item.payload.readableBytes, into: &frame)
        if item.payload.readableBytes <= 16 * 1024 {
            frame.append(item.payload)
            return try await write(frame, endOfStream: item.endOfStream, to: transport)
        }
        _ = try await write(frame, endOfStream: false, to: transport)
        return try await write(item.payload, endOfStream: item.endOfStream, to: transport)
    }

    /// Sends the ping keepalive requested, unless something arrived from the peer meanwhile.
    func writeKeepalivePing<T: ByteStreamTransport>(frame: inout ByteBuffer, to transport: T) async throws {
        let size = 2 + (isClient ? 4 : 0) + WSKeepalive.payloadSize
        guard let payload = shared.withLock({ $0.keepalive.takePing(frameSize: size, at: .now) }) else { return }
        frame.clear()
        WSFrameWriter.appendFrame(opcode: .ping, payload: payload,
                                  maskKey: isClient ? UInt32.random(in: .min ... .max) : nil, into: &frame)
        try await transport.send(frame, endOfStream: false)
        _ = shared.withLock { $0.keepalive.didSend(at: .now) }
    }

    /// The most bytes given to the transport in one send, so that a slow peer is seen
    /// taking a large frame.
    static let largestSend = 256 * 1024

    /// Sends `bytes` and tells keepalive. Returns whether keepalive wants a ping sent.
    func write<T: ByteStreamTransport>(_ bytes: ByteBuffer, endOfStream: Bool, to transport: T) async throws -> Bool {
        guard bytes.readableBytes > Self.largestSend else {
            return try await writePiece(bytes, endOfStream: endOfStream, to: transport)
        }
        var pingRequested = false
        var offset = bytes.readerIndex
        var remaining = bytes.readableBytes
        var piece = ByteBuffer(capacity: Self.largestSend)
        while remaining > 0 {
            let count = min(remaining, Self.largestSend)
            piece.clear()
            piece.append(ByteView(offset: offset, length: count), from: bytes)
            offset += count
            remaining -= count
            pingRequested = try await writePiece(piece, endOfStream: endOfStream && remaining == 0, to: transport)
        }
        return pingRequested
    }

    func writePiece<T: ByteStreamTransport>(_ bytes: ByteBuffer, endOfStream: Bool, to transport: T) async throws -> Bool {
        shared.withLock { $0.keepalive.willSend(bytes.readableBytes, at: .now) }
        try await transport.send(bytes, endOfStream: endOfStream)
        return shared.withLock { $0.keepalive.didSend(at: .now) }
    }

    /// The peer is gone: unblock the reader and drop the rest.
    func abandonWrites<T: ByteStreamTransport>(_ transport: T) async {
        outbound.finish()
        while outbound.tryNext() != nil {}
        await transport.close(.abort)
    }

    /// Automatic keepalive: carries out what ``WSKeepalive`` decides. A peer presumed gone is
    /// dropped as 1006 with no close handshake; closing the transport also ends a send that
    /// is stuck. Ends when the connection leaves `open`.
    func keepaliveLoop<T: ByteStreamTransport>(_ transport: T) async {
        while !Task.isCancelled {
            let step = shared.withLock { shared -> WSKeepalive.Step? in
                guard shared.connection.state == .open, !shared.readerFinished else { return nil }
                let step = shared.keepalive.next(at: .now, awaitingApplication: shared.awaitingApplication)
                if step == .timedOut { _ = shared.connection.handle(.pongTimedOut) }
                return step
            }
            switch step {
            case nil:
                return
            case .wait(let until):
                do { try await LoopTimer.sleep(until: until) } catch { return }
            case .requestPing:
                // Wakes an idle writer. When the queue is full the writer is busy, and sends
                // the ping after its current frame, ahead of the queued ones.
                _ = outbound.trySend(Outbound(opcode: .ping, payload: ByteBuffer(), wakesForKeepalive: true))
            case .timedOut:
                endApplicationSide()
                await transport.close(.timeout)
                return
            }
        }
    }

    /// Closes the transport when the close handshake, or writing what is still queued, takes
    /// too long (``WSKeepalive/closeDeadline(startedAt:timeout:)``).
    func closeTimer<T: ByteStreamTransport>(_ transport: T) async {
        await closeStarted.wait()
        let startedAt = ContinuousClock.now
        while !Task.isCancelled {
            // Moves while frames ahead of the Close are being written.
            let deadline = shared.withLock {
                $0.keepalive.closeDeadline(startedAt: startedAt, timeout: configuration.closeTimeout)
            }
            guard deadline <= .now else {
                do { try await LoopTimer.sleep(until: deadline) } catch { return }
                continue
            }
            let finished = shared.withLock { shared -> Bool in
                _ = shared.connection.handle(.closeTimedOut)
                return shared.readerFinished && shared.writerFinished
            }
            if !finished { await transport.close(.timeout) }
            return
        }
    }
}
