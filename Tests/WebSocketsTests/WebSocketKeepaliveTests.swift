import HTTPCore
import HTTPTestSupport
import Synchronization
import Testing
@testable import WebSockets

/// Ping deadlines, control frames while the handler is not reading, and automatic keepalive
/// (#0137), over in-memory transports.
@Suite struct WebSocketKeepaliveTests {
    final class Box<Value: Sendable>: Sendable {
        let value: Mutex<Value>
        init(_ value: Value) { self.value = Mutex(value) }
        var current: Value { value.withLock { $0 } }
        func set(_ newValue: Value) { value.withLock { $0 = newValue } }
    }

    func session(
        configuration: WebSocketConfiguration,
        handler: @escaping @Sendable (WebSocket) async throws -> Void,
        client: @Sendable (InMemoryTransport) async throws -> Void
    ) async throws {
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await WebSocket.run(over: serverSide, configuration: configuration, handler: handler)
            }
            try await client(clientSide)
            try await group.waitForAll()
        }
        #expect(serverSide.isClosed)
    }

    func send(_ transport: InMemoryTransport, _ bytes: [UInt8]) async throws {
        try await transport.send(ByteBuffer(bytes: bytes), endOfStream: false)
    }

    /// Answers the peer's Close and expects the server's end of stream.
    func finishClose(_ client: InMemoryTransport, _ reader: inout FrameReader) async throws {
        try await send(client, clientFrame(.close, closePayload(1000)))
        #expect(try await reader.next()?.closeCode == 1000)
        #expect(try await reader.readsEndOfStream())
        await client.close(.normal)
    }

    // MARK: ping deadline

    @Test(.timeLimit(.minutes(1)))
    func pingTimesOutWithoutAPong() async throws {
        let result = Box<WebSocketError?>(nil)
        let state = Box<WSConnection.State?>(nil)
        let gaveUp = ShutdownSignal()
        try await session(configuration: WebSocketConfiguration(keepalive: nil), handler: { socket in
            do {
                try await socket.ping(ByteBuffer(bytes: [1, 2]), timeout: .milliseconds(100))
            } catch let error as WebSocketError {
                result.set(error)
            }
            state.set(socket.state)
            gaveUp.trigger()
            for await _ in socket.messages {}
        }) { (client: InMemoryTransport) async throws in
            var reader = FrameReader(client)
            #expect(try await reader.next() == ServerFrame(opcode: .ping, fin: true, payload: [1, 2]))
            // No pong: the handler's ping times out; the connection stays open until we close.
            await gaveUp.wait()
            try await send(client, clientFrame(.close, closePayload(1000)))
            #expect(try await reader.next()?.closeCode == 1000)
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
        #expect(result.current == .pingTimedOut)
        #expect(state.current == .open)
    }

    @Test(.timeLimit(.minutes(1)))
    func pingSucceedsWithinItsTimeout() async throws {
        try await session(configuration: WebSocketConfiguration(keepalive: nil), handler: { socket in
            try await socket.ping(ByteBuffer(bytes: [7]), timeout: .seconds(30))
            try await socket.close()
            for await _ in socket.messages {}
        }) { (client: InMemoryTransport) async throws in
            var reader = FrameReader(client)
            #expect(try await reader.next()?.opcode == .ping)
            try await send(client, clientFrame(.pong, [7]))
            #expect(try await reader.next()?.closeCode == 1000)
            try await send(client, clientFrame(.close, closePayload(1000)))
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
    }

    // MARK: control frames while the handler is not reading

    @Test(.timeLimit(.minutes(1)))
    func controlFramesAreHandledWhileTheHandlerIsNotReading() async throws {
        let buffered = ShutdownSignal()
        let readingStarted = Box(false)
        let pongWhileReading = Box<Bool?>(nil)
        let received = Box<[WebSocketMessage]>([])
        try await session(configuration: WebSocketConfiguration(keepalive: nil), handler: { socket in
            await buffered.wait()
            // Two messages wait unread (one queued, one pending), yet our ping's pong is seen.
            try await socket.ping(ByteBuffer(bytes: [9]), timeout: .seconds(30))
            readingStarted.set(true)
            for await message in socket.messages { received.value.withLock { $0.append(message) } }
        }) { (client: InMemoryTransport) async throws in
            var reader = FrameReader(client)
            try await send(client, clientFrame(.text, "one") + clientFrame(.text, "two") + clientFrame(.ping, [1]))
            // The peer's ping is answered although the handler has read nothing.
            #expect(try await reader.next() == ServerFrame(opcode: .pong, fin: true, payload: [1]))
            buffered.trigger()
            #expect(try await reader.next() == ServerFrame(opcode: .ping, fin: true, payload: [9]))
            // A third message is behind the unread ones: the ping after it waits for the handler.
            try await send(client, clientFrame(.pong, [9]) + clientFrame(.text, "three") + clientFrame(.ping, [2]))
            #expect(try await reader.next() == ServerFrame(opcode: .pong, fin: true, payload: [2]))
            pongWhileReading.set(readingStarted.current)
            try await send(client, clientFrame(.close, closePayload(1000)))
            #expect(try await reader.next()?.closeCode == 1000)
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
        #expect(pongWhileReading.current == true)
        #expect(received.current == [.text("one"), .text("two"), .text("three")])
    }

    @Test(.timeLimit(.minutes(1)))
    func closeBehindUnreadMessagesStillDeliversThem() async throws {
        let go = ShutdownSignal()
        let received = Box<[WebSocketMessage]>([])
        try await session(configuration: WebSocketConfiguration(keepalive: nil), handler: { socket in
            await go.wait()
            for await message in socket.messages { received.value.withLock { $0.append(message) } }
        }) { (client: InMemoryTransport) async throws in
            var reader = FrameReader(client)
            try await send(client, clientFrame(.text, "a") + clientFrame(.text, "b") + clientFrame(.close, closePayload(1000)))
            // The Close is seen and echoed before the handler reads anything.
            #expect(try await reader.next()?.closeCode == 1000)
            #expect(try await reader.readsEndOfStream())
            go.trigger()
            await client.close(.normal)
        }
        #expect(received.current == [.text("a"), .text("b")])
    }

    // MARK: keepalive

    static let fast = WebSocketConfiguration.Keepalive(interval: .milliseconds(100), timeout: .milliseconds(150))

    @Test(.timeLimit(.minutes(1)))
    func keepaliveClosesASilentPeer() async throws {
        let code = Box<WebSocketCloseCode?>(nil)
        try await session(configuration: WebSocketConfiguration(keepalive: Self.fast), handler: { socket in
            for await _ in socket.messages {}
            code.set(socket.closeCode)
        }) { (client: InMemoryTransport) async throws in
            var reader = FrameReader(client)
            // The peer is gone: it never answers. One ping, then the transport closes with no
            // close handshake.
            #expect(try await reader.next() == ServerFrame(opcode: .ping, fin: true, payload: [0, 0, 0, 1]))
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
        #expect(code.current == .abnormalClosure)
    }

    @Test(.timeLimit(.minutes(1)))
    func keepaliveKeepsAHealthyIdlePeerOpen() async throws {
        let pings = Box(0)
        let state = Box<WSConnection.State?>(nil)
        let code = Box<WebSocketCloseCode?>(nil)
        let done = ShutdownSignal()
        try await session(configuration: WebSocketConfiguration(keepalive: Self.fast), handler: { socket in
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    await done.wait()
                    state.set(socket.state)
                    try await socket.close()
                }
                for await _ in socket.messages {}
                try await group.waitForAll()
            }
            code.set(socket.closeCode)
        }) { (client: InMemoryTransport) async throws in
            var reader = FrameReader(client)
            // Answer every ping for well past interval + timeout.
            while pings.current < 4 {
                let frame = try await reader.next()
                #expect(frame?.opcode == .ping)
                guard frame?.opcode == .ping else { break }
                pings.value.withLock { $0 += 1 }
                try await send(client, clientFrame(.pong, frame!.payload))
            }
            done.trigger()
            var frame = try await reader.next()
            while frame?.opcode == .ping { frame = try await reader.next() }
            #expect(frame?.closeCode == 1000)
            try await send(client, clientFrame(.close, closePayload(1000)))
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
        #expect(pings.current == 4)
        #expect(state.current == .open)
        #expect(code.current == .normalClosure)
    }

    @Test(.timeLimit(.minutes(1)))
    func keepaliveSparesAPeerAheadOfASlowHandler() async throws {
        let go = ShutdownSignal()
        let state = Box<WSConnection.State?>(nil)
        let received = Box<[WebSocketMessage]>([])
        try await session(configuration: WebSocketConfiguration(keepalive: Self.fast), handler: { socket in
            // Busy for several keepalive periods while the peer's messages wait.
            await go.wait()
            state.set(socket.state)
            try await socket.close()
            for await message in socket.messages { received.value.withLock { $0.append(message) } }
        }) { (client: InMemoryTransport) async throws in
            var reader = FrameReader(client)
            try await send(client, clientFrame(.text, "1") + clientFrame(.text, "2") + clientFrame(.text, "3"))
            try await Task.sleep(for: .milliseconds(800))
            go.trigger()
            var frame = try await reader.next()
            while frame?.opcode == .ping {
                try await send(client, clientFrame(.pong, frame!.payload))
                frame = try await reader.next()
            }
            #expect(frame?.closeCode == 1000)
            try await send(client, clientFrame(.close, closePayload(1000)))
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
        #expect(state.current == .open)
    }

    /// Four periods of `fast` pass while the client takes one large frame and sends nothing;
    /// the ping goes out behind that frame, ahead of the queued ones (#0304).
    @Test(.timeLimit(.minutes(1)))
    func keepaliveSparesASlowReaderOfALargeFrame() async throws {
        let state = Box<WSConnection.State?>(nil)
        let answered = ShutdownSignal()
        let size = 1024 * 1024
        try await session(configuration: WebSocketConfiguration(keepalive: Self.fast), handler: { socket in
            try await socket.send(binary: ByteBuffer(bytes: [UInt8](repeating: 7, count: size)))
            for _ in 0..<8 { try await socket.send(text: "queued") }
            await answered.wait()
            state.set(socket.state)
            try await socket.close()
            for await _ in socket.messages {}
        }) { (client: InMemoryTransport) async throws in
            // 1 MiB in 4 KiB reads, 4 ms apart: over a second.
            var taken = ByteBuffer()
            while taken.readableBytes < size {
                // End of stream here means the slow reader was dropped.
                try #require(try await client.receive(into: &taken, maxLength: 4096) > 0)
                try await Task.sleep(for: .milliseconds(4))
            }
            var reader = FrameReader(client, prefix: taken)
            let large = try await reader.next()
            #expect(large?.payload.count == size)
            #expect(large?.payload.allSatisfy { $0 == 7 } == true)
            let ping = try await reader.next()
            #expect(ping?.opcode == .ping)
            try await send(client, clientFrame(.pong, ping?.payload ?? []))
            for _ in 0..<8 { #expect(try await reader.next()?.payload == Array("queued".utf8)) }
            answered.trigger()
            var frame = try await reader.next()
            while frame?.opcode == .ping { frame = try await reader.next() }
            #expect(frame?.closeCode == 1000)
            try await send(client, clientFrame(.close, closePayload(1000)))
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
        #expect(state.current == .open)
    }

    /// The peer takes nothing: the send never finishes, and the session still ends.
    @Test(.timeLimit(.minutes(1)))
    func keepaliveEndsASendThatNeverFinishes() async throws {
        var keepalive = Self.fast
        keepalive.slowestRate = 4 * 1024 * 1024
        let code = Box<WebSocketCloseCode?>(nil)
        let ended = ShutdownSignal()
        try await session(configuration: WebSocketConfiguration(keepalive: keepalive), handler: { socket in
            try? await socket.send(binary: ByteBuffer(bytes: [UInt8](repeating: 7, count: 1024 * 1024)))
            for await _ in socket.messages {}
            code.set(socket.closeCode)
            ended.trigger()
        }) { (client: InMemoryTransport) async throws in
            await ended.wait()
            await client.close(.normal)
        }
        #expect(code.current == .abnormalClosure)
    }

    // MARK: closing a slow peer

    /// The server closes right after a large frame. The client takes over a second to read it,
    /// many times the close timeout, and still gets the frame and the Close (#0305).
    @Test(.timeLimit(.minutes(1)), arguments: [Self.fast, nil])
    func closeWaitsForASlowReader(keepalive: WebSocketConfiguration.Keepalive?) async throws {
        let code = Box<WebSocketCloseCode?>(nil)
        let size = 1024 * 1024
        let configuration = WebSocketConfiguration(closeTimeout: .milliseconds(150), keepalive: keepalive)
        try await session(configuration: configuration, handler: { socket in
            try await socket.send(binary: ByteBuffer(bytes: [UInt8](repeating: 7, count: size)))
            try await socket.close()
            for await _ in socket.messages {}
            code.set(socket.closeCode)
        }) { (client: InMemoryTransport) async throws in
            var taken = ByteBuffer()
            while taken.readableBytes < size {
                // End of stream here means the slow reader was cut off.
                try #require(try await client.receive(into: &taken, maxLength: 4096) > 0)
                try await Task.sleep(for: .milliseconds(4))
            }
            var reader = FrameReader(client, prefix: taken)
            #expect(try await reader.next()?.payload.count == size)
            var frame = try await reader.next()
            while frame?.opcode == .ping { frame = try await reader.next() }
            #expect(frame?.closeCode == 1000)
            try await send(client, clientFrame(.close, closePayload(1000)))
            #expect(try await reader.readsEndOfStream())
            await client.close(.normal)
        }
        #expect(code.current == .normalClosure)
    }

    enum Peer: CaseIterable { case silent, sendsClose, endsItsStream }

    /// The peer takes nothing, so the send under way never finishes; the session still ends,
    /// also when the peer has closed its own side (#0305).
    @Test(.timeLimit(.minutes(1)), arguments: Peer.allCases)
    func closeEndsASendThatNeverFinishes(peer: Peer) async throws {
        var keepalive = WebSocketConfiguration.Keepalive()
        keepalive.slowestRate = 4 * 1024 * 1024
        let configuration = WebSocketConfiguration(closeTimeout: .milliseconds(150), keepalive: keepalive)
        let (client, server) = InMemoryTransport.makePair()
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await WebSocket.run(over: server, configuration: configuration) { socket in
                    try await socket.send(binary: ByteBuffer(bytes: [UInt8](repeating: 7, count: 1024 * 1024)))
                    if peer == .silent { try await socket.close() }
                    for await _ in socket.messages {}
                }
            }
            // The send is under way; take no more after this.
            var first = ByteBuffer()
            _ = try? await client.receive(into: &first, maxLength: 1)
            switch peer {
            case .silent: break
            case .sendsClose:
                try? await client.send(ByteBuffer(bytes: clientFrame(.close, closePayload(1000))), endOfStream: true)
            case .endsItsStream:
                try? await client.send(ByteBuffer(), endOfStream: true)
            }
            // Bounded here, so that a session that hangs fails instead of running out the clock.
            let deadline = ContinuousClock.now + .seconds(15)
            while !server.isClosed && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            #expect(server.isClosed)
            await client.close(.abort)
        }
    }

    @Test func defaults() {
        let keepalive = WebSocketConfiguration().keepalive
        #expect(keepalive == WebSocketConfiguration.Keepalive(interval: .seconds(20), timeout: .seconds(10)))
        // Below HTTP/3's 30 s QUIC idle timeout.
        #expect(keepalive!.interval < .seconds(30))
    }

    // MARK: state machine

    @Test func holdingDataFramesStopsBeforeTheNextDataFrameOnly() {
        var connection = WSConnection()
        connection.holdsDataFrames = true
        var input = ByteBuffer(bytes: clientFrame(.ping, [1]) + clientFrame(.text, "x") + clientFrame(.ping, [2]))
        #expect(connection.process(&input) == .sendPong(ByteBuffer(bytes: [1])))
        #expect(connection.process(&input) == .awaitApplication)
        #expect(connection.process(&input) == .awaitApplication)
        connection.holdsDataFrames = false
        #expect(connection.process(&input) == .deliver(.text("x")))
        #expect(connection.process(&input) == .sendPong(ByteBuffer(bytes: [2])))
        #expect(connection.process(&input) == .needMoreBytes)
    }

    @Test func pongTimeoutClosesAsAbnormal() {
        var connection = WSConnection()
        #expect(connection.handle(.pongTimedOut) == .closeTransport(.timeout))
        #expect(connection.state == .closed)
        #expect(connection.receivedCloseCode == .abnormalClosure)
        #expect(connection.handle(.pongTimedOut) == .none)
    }
}
