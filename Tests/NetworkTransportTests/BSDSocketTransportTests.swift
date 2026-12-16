import Foundation
import HTTPCore
import NetworkTransport
import Testing

/// The BSD socket transport over loopback on every platform: kqueue on Apple platforms, epoll
/// on Linux (#0155). Each test exercises a readiness path: reads that wait, writes that hit a
/// full send buffer, half-close, cancellation, `sendfile`, and many short-lived descriptors
/// (registration and release).
@Suite struct BSDSocketTransportTests {
    /// A started loopback listener on port 0.
    static func listener() async throws -> (BSDSocketListener, UInt16) {
        let listener = try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))
        let port = try await listener.start()
        return (listener, port)
    }

    /// Reads until end of stream (or `limit` bytes), in reads of at most `chunk` bytes.
    static func readAll(_ transport: BSDSocketTransport, limit: Int = .max, chunk: Int = 64 * 1024,
                        pauseEvery: Int = 0) async throws -> [UInt8] {
        var collected: [UInt8] = []
        var reads = 0
        while collected.count < limit {
            var buffer = ByteBuffer(capacity: chunk)
            let n = try await transport.receive(into: &buffer, maxLength: min(chunk, limit - collected.count))
            if n == 0 { break }
            buffer.withUnsafeReadableBytes { collected.append(contentsOf: $0) }
            reads += 1
            if pauseEvery > 0, reads % pauseEvery == 0 { try await Task.sleep(for: .milliseconds(5)) }
        }
        return collected
    }

    static func pattern(_ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ $0 >> 9) }
    }

    @Test(.timeLimit(.minutes(1)))
    func echoRoundTrip() async throws {
        let (listener, port) = try await Self.listener()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var iterator = listener.connections.makeAsyncIterator()
                guard let server = try await iterator.next() else { return }
                let request = try await Self.readAll(server)
                try await server.send(ByteBuffer(bytes: request.reversed()), endOfStream: true)
                await server.close(.normal)
            }
            let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            try await client.send(ByteBuffer(bytes: Array("hello, epoll".utf8)), endOfStream: true)
            let answer = try await Self.readAll(client)
            #expect(String(decoding: answer, as: UTF8.self) == "llope ,olleh")
            await client.close(.normal)
            try await group.waitForAll()
        }
        await listener.close()
    }

    /// 16 MiB from server to a client that reads slowly at first: the server's writes fill the
    /// socket buffer, wait for writability and resume.
    @Test(.timeLimit(.minutes(1)))
    func largeTransferWaitsForWritability() async throws {
        let (listener, port) = try await Self.listener()
        let payload = Self.pattern(16 << 20)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var iterator = listener.connections.makeAsyncIterator()
                guard let server = try await iterator.next() else { return }
                var offset = 0
                while offset < payload.count {
                    let end = min(offset + (1 << 20), payload.count)
                    try await server.send(ByteBuffer(bytes: payload[offset..<end]), endOfStream: end == payload.count)
                    offset = end
                }
                await server.close(.normal)
            }
            let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            let received = try await Self.readAll(client, chunk: 32 * 1024, pauseEvery: 16)
            #expect(received.count == payload.count)
            #expect(received == payload)
            await client.close(.normal)
            try await group.waitForAll()
        }
        await listener.close()
    }

    /// The client's end of stream reaches a server that is already waiting to read, and the
    /// server can still answer on its half of the connection.
    @Test(.timeLimit(.minutes(1)))
    func halfCloseReachesAWaitingReader() async throws {
        let (listener, port) = try await Self.listener()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var iterator = listener.connections.makeAsyncIterator()
                guard let server = try await iterator.next() else { return }
                var buffer = ByteBuffer(capacity: 1024)
                let n = try await server.receive(into: &buffer, maxLength: 1024)   // waits, then 0
                #expect(n == 0)
                try await server.send(ByteBuffer(bytes: Array("bye".utf8)), endOfStream: true)
                await server.close(.normal)
            }
            let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            try await Task.sleep(for: .milliseconds(50))   // let the server park in receive
            try await client.send(ByteBuffer(), endOfStream: true)
            #expect(try await Self.readAll(client) == Array("bye".utf8))
            await client.close(.normal)
            try await group.waitForAll()
        }
        await listener.close()
    }

    /// Cancelling a receive that is waiting for data ends it with `CancellationError`.
    @Test(.timeLimit(.minutes(1)))
    func cancellingAWaitingReceive() async throws {
        let (listener, port) = try await Self.listener()
        let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        var iterator = listener.connections.makeAsyncIterator()
        let server = try #require(try await iterator.next())
        let waiting = Task {
            var buffer = ByteBuffer(capacity: 64)
            _ = try await server.receive(into: &buffer, maxLength: 64)
        }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        await server.close(.normal)
        await client.close(.normal)
        await listener.close()
    }

    /// `sendFile` (Darwin and Linux `sendfile(2)`) delivers a file region intact.
    @Test(.timeLimit(.minutes(1)))
    func sendFileDeliversTheRegion() async throws {
        let path = NSTemporaryDirectory() + "sws-bsd-sendfile-\(UInt32.random(in: 0...UInt32.max)).bin"
        let content = Self.pattern(3 << 20 | 12_345)
        try Data(content).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let offset = 1000
        let length = content.count - offset - 77

        let (listener, port) = try await Self.listener()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var iterator = listener.connections.makeAsyncIterator()
                guard let server = try await iterator.next() else { return }
                let file = try OwnedFileDescriptor.openForReading(path: path)
                try await server.sendFile(FileRegion(file: file, offset: Int64(offset), length: Int64(length)))
                try await server.send(ByteBuffer(), endOfStream: true)
                await server.close(.normal)
            }
            let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            let received = try await Self.readAll(client)
            #expect(received.count == length)
            #expect(received == Array(content[offset..<(offset + length)]))
            await client.close(.normal)
            try await group.waitForAll()
        }
        await listener.close()
    }

    /// Many concurrent short connections: every descriptor is registered, served and released,
    /// and none of their events reaches the next connection that reuses the number.
    @Test(.timeLimit(.minutes(1)))
    func manyShortConnections() async throws {
        let (listener, port) = try await Self.listener()
        let total = 400
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withThrowingTaskGroup(of: Void.self) { servers in
                    var served = 0
                    for try await connection in listener.connections {
                        servers.addTask {
                            let request = try await Self.readAll(connection)
                            try await connection.send(ByteBuffer(bytes: request), endOfStream: true)
                            await connection.close(.normal)
                        }
                        served += 1
                        if served == total { break }
                    }
                    try await servers.waitForAll()
                }
            }
            try await withThrowingTaskGroup(of: Void.self) { clients in
                for index in 0..<total {
                    clients.addTask {
                        let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
                        let message = Array("connection \(index)".utf8)
                        try await client.send(ByteBuffer(bytes: message), endOfStream: true)
                        let echoed = try await Self.readAll(client)
                        #expect(echoed == message)
                        await client.close(.normal)
                    }
                    // At most 32 in flight: well under macOS's listen-queue cap (kern.ipc.somaxconn,
                    // 128), which a slow accept loop under load would otherwise overflow (#0168).
                    if index >= 31 { try await clients.next() }
                }
                try await clients.waitForAll()
            }
            try await group.waitForAll()
        }
        #expect(listener.acceptedConnectionCount == total)
        await listener.close()
    }

    /// A peer reset while a write is in flight fails the send instead of killing the process
    /// (`SIGPIPE`: `SO_NOSIGPIPE` on Darwin, ignored on Linux).
    @Test(.timeLimit(.minutes(1)))
    func writeToAResetPeerThrows() async throws {
        let (listener, port) = try await Self.listener()
        let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        var iterator = listener.connections.makeAsyncIterator()
        let server = try #require(try await iterator.next())
        await client.close(.protocolError)   // abortive where supported
        try await Task.sleep(for: .milliseconds(50))
        let chunk = ByteBuffer(bytes: Self.pattern(1 << 20))
        await #expect(throws: (any Error).self) {
            for _ in 0..<64 { try await server.send(chunk, endOfStream: false) }
        }
        await server.close(.normal)
        await listener.close()
    }

    // Connection tasks run on the loops, except on macOS with the SharedKqueueLoops trait (#0211).
    #if !(canImport(Darwin) && SharedKqueueLoops)
    /// #0192: there is one loop per core (not a fixed pair), so connections spread over
    /// several worker threads, and each connection's task runs on the loop that owns it.
    @Test(.timeLimit(.minutes(1)))
    func connectionsSpreadOverOneLoopPerCore() async throws {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let (listener, port) = try await Self.listener()
        var iterator = listener.connections.makeAsyncIterator()
        var clients: [BSDSocketTransport] = []
        var workers = Set<Int>()
        for _ in 0..<(4 * cores) {
            clients.append(try await BSDSocketTransport.connect(host: "127.0.0.1", port: port))
            let server = try #require(try await iterator.next())
            let executor = try #require(server.preferredTaskExecutor)
            let worker = await withTaskGroup(of: Int?.self) { group in
                group.addTask(executorPreference: executor) { WorkerThread.current }
                return await group.next()!
            }
            workers.insert(try #require(worker))
            await server.close(.normal)
        }
        #expect(workers.allSatisfy { $0 < cores })
        if cores >= 4 { #expect(workers.count >= 2, "workers: \(workers.sorted())") }
        for client in clients { await client.close(.normal) }
        await listener.close()
    }

    /// #0173 (epoll), #0192 (kqueue): a connection's task prefers its socket's event loop, so
    /// it runs on that loop's thread (a registered ``WorkerThread``) and comes back to it after
    /// every wait: a read resumed by readiness, a write, and a timer resumed from another
    /// thread.
    @Test(.timeLimit(.minutes(1)))
    func connectionTaskStaysOnItsEventLoop() async throws {
        let (listener, port) = try await Self.listener()
        var iterator = listener.connections.makeAsyncIterator()
        let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        let server = try #require(try await iterator.next())
        let executor = try #require(server.preferredTaskExecutor)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(executorPreference: executor) {
                let worker = try #require(WorkerThread.current)
                for round in 0..<20 {
                    var buffer = ByteBuffer(capacity: 64)
                    let n = try await server.receive(into: &buffer, maxLength: 64)
                    #expect(n > 0)
                    #expect(WorkerThread.current == worker, "round \(round): after receive")
                    if round % 5 == 0 {
                        try await LoopTimer.sleep(for: .milliseconds(2))
                        #expect(WorkerThread.current == worker, "round \(round): after a timer")
                    }
                    try await server.send(buffer, endOfStream: false)
                    #expect(WorkerThread.current == worker, "round \(round): after send")
                }
                await server.close(.normal)
            }
            for round in 0..<20 {
                let message = Array("ping \(round)".utf8)
                try await client.send(ByteBuffer(bytes: message), endOfStream: false)
                var echoed: [UInt8] = []
                while echoed.count < message.count {
                    var buffer = ByteBuffer(capacity: 64)
                    let n = try await client.receive(into: &buffer, maxLength: 64)
                    if n == 0 { break }
                    buffer.withUnsafeReadableBytes { echoed.append(contentsOf: $0) }
                }
                #expect(echoed == message)
            }
            try await group.waitForAll()
        }
        #expect(WorkerThread.current == nil, "the test's own task is not on a loop")
        await client.close(.normal)
        await listener.close()
    }
    #endif
}

#if os(Linux)
/// #0170: a restart rebinds its port while the server's side of earlier connections is still
/// in TIME_WAIT (the server closed them first), with the settings `photon` uses
/// (`allowLocalEndpointReuse: false`); a second listener on a listening port still fails.
@Suite struct LinuxRebindTests {
    static func configuration(port: UInt16) -> BSDSocketListener.Configuration {
        .init(host: "127.0.0.1", port: port, tcp: TCPConfiguration(allowLocalEndpointReuse: false))
    }

    @Test(.timeLimit(.minutes(1)))
    func rebindsWhileConnectionsAreInTimeWait() async throws {
        let first = try BSDSocketListener(configuration: Self.configuration(port: 0))
        let port = try await first.start()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var served = 0
                for try await connection in first.connections {
                    try await connection.send(ByteBuffer(bytes: Array("bye".utf8)), endOfStream: true)
                    await connection.close(.normal)   // the server closes first: its side enters TIME_WAIT
                    served += 1
                    if served == 5 { break }
                }
            }
            for _ in 0..<5 {
                let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
                _ = try await BSDSocketTransportTests.readAll(client)
                await client.close(.normal)
            }
            try await group.waitForAll()
        }
        await first.close()

        let second = try BSDSocketListener(configuration: Self.configuration(port: port))
        #expect(try await second.start() == port)

        let third = try BSDSocketListener(configuration: Self.configuration(port: port))
        await #expect(throws: TransportError.self) { try await third.start() }
        await second.close()
    }
}
#endif
