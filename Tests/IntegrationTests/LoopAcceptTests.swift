import Foundation
import HTTPCore
import HTTPServer
import HTTPTestSupport
import NetworkTransport
import Synchronization
import Testing

// Per-loop accepting is off on macOS with the SharedKqueueLoops trait (#0211).
#if !(canImport(Darwin) && SharedKqueueLoops)
/// #0206: a server over a ``BSDSocketListener`` accepts on every event loop, and each
/// connection's task runs on the loop that accepted it.
@Suite struct LoopAcceptTests {
    /// Answers each connection with the worker thread its task runs on, before and after a
    /// read, then closes.
    struct WorkerProtocol: ConnectionProtocol {
        static var alpnTokens: [String] { ["worker"] }
        static func matchesCleartextPreface(_ bytes: borrowing ByteBuffer) -> SniffResult { .match }

        func run<T: ByteStreamTransport, H: HTTPHandler>(_ t: T, handler: H, context: ConnectionContext) async {
            let before = WorkerThread.current ?? -1
            var buffer = ByteBuffer(capacity: 64)
            _ = try? await t.receive(into: &buffer, maxLength: 64)
            let after = WorkerThread.current ?? -1
            try? await t.send(ByteBuffer(bytes: Array("\(before) \(after)\n".utf8)), endOfStream: true)
            await t.close(.normal)
        }
    }

    /// Connects, sends a byte, and returns the server's answer (or `nil` if the server closed
    /// without one).
    static func ask(port: UInt16) async throws -> String? {
        let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        var buffer = ByteBuffer(capacity: 64)
        do {
            try await client.send(ByteBuffer(bytes: [0x21]), endOfStream: false)
            while try await client.receive(into: &buffer, maxLength: 64) > 0 {}
        } catch {
            await client.close(.normal)
            throw error
        }
        await client.close(.normal)
        let text = buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
        return text.isEmpty ? nil : text
    }

    @Test(.timeLimit(.minutes(1)))
    func connectionsRunOnTheLoopThatAcceptedThem() async throws {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let listener = try BSDSocketListener()
        let server = Server(listeners: [ServerListener.byteStream(listener, name: "w")],
                            protocols: [WorkerProtocol()], handler: NoContentHandler())
        try await withThrowingTaskGroup { group in
            group.addTask { try await server.run() }
            let port = try #require(try await server.waitUntilRunning().first?.port)
            var workers = Set<Int>()
            for _ in 0..<(4 * cores) {
                let answer = try #require(try await Self.ask(port: port))
                let parts = answer.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Int($0) }
                #expect(parts.count == 2 && parts[0] >= 0 && parts[0] == parts[1], "answer: \(answer)")
                workers.insert(parts[0])
            }
            #expect(workers.allSatisfy { $0 < cores })
            #if !canImport(Darwin)
            // Linux spreads by the kernel's SO_REUSEPORT hash. macOS packs connections onto a
            // loop until it is busy (#0211), so one client at a time may all land on one.
            if cores >= 4 { #expect(workers.count >= 2, "workers: \(workers.sorted())") }
            #endif
            #expect(server.acceptedConnectionCount == 4 * cores)
            // Taken by the per-loop acceptors, not by `connections`.
            let acceptors = try listener.loopAcceptors()
            #expect(acceptors.count == min(cores, WorkerThread.capacity))
            #expect(acceptors.reduce(0) { $0 + $1.acceptedConnectionCount } == 4 * cores)
            await server.shutdown()
            try await group.waitForAll()
        }
    }

    #if canImport(Darwin)
    /// Like ``WorkerProtocol``, but each connection first keeps its loop busy for 3 ms.
    struct BusyWorkerProtocol: ConnectionProtocol {
        static var alpnTokens: [String] { ["busy"] }
        static func matchesCleartextPreface(_ bytes: borrowing ByteBuffer) -> SniffResult { .match }

        func run<T: ByteStreamTransport, H: HTTPHandler>(_ t: T, handler: H, context: ConnectionContext) async {
            let worker = WorkerThread.current ?? -1
            var buffer = ByteBuffer(capacity: 64)
            _ = try? await t.receive(into: &buffer, maxLength: 64)
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: .milliseconds(3))
            while clock.now < end {}   // the loop is busy, never blocked in kevent
            try? await t.send(ByteBuffer(bytes: Array("\(worker) \(worker)\n".utf8)), endOfStream: true)
            await t.close(.normal)
        }
    }

    /// #0211: on macOS a loop keeps the accept turn only while it has room. Connections that
    /// keep their loop busy push the next connections to other loops, even one client at a
    /// time (an idle loop would take them all).
    @Test(.timeLimit(.minutes(1)))
    func busyLoopPassesTheAcceptTurnOn() async throws {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        guard cores >= 2 else { return }
        let server = Server(listeners: [ServerListener.byteStream(try BSDSocketListener(), name: "b")],
                            protocols: [BusyWorkerProtocol()], handler: NoContentHandler())
        try await withThrowingTaskGroup { group in
            group.addTask { try await server.run() }
            let port = try #require(try await server.waitUntilRunning().first?.port)
            var workers = Set<Int>()
            for _ in 0..<8 {
                let answer = try #require(try await Self.ask(port: port))
                workers.insert(Int(answer.split(separator: " ")[0]) ?? -1)
            }
            #expect(workers.count >= 2, "workers: \(workers.sorted())")
            #expect(!workers.contains(-1))
            await server.shutdown()
            try await group.waitForAll()
        }
    }
    #endif

    /// The connection limit holds across the loops' accept tasks: with `.refuse` and a limit
    /// of 2, a third connection is closed unanswered while two are open, and one is served
    /// again after a slot frees.
    @Test(.timeLimit(.minutes(1)))
    func connectionLimitHoldsAcrossLoops() async throws {
        let probe = Probe()
        let server = Server(configuration: ServerConfiguration(maxConnections: 2, connectionLimitPolicy: .refuse),
                            listeners: [ServerListener.byteStream(try BSDSocketListener(), name: "e")],
                            protocols: [TestEchoProtocol(probe: probe)], handler: NoContentHandler())
        try await withThrowingTaskGroup { group in
            group.addTask { try await server.run() }
            let port = try #require(try await server.waitUntilRunning().first?.port)
            let first = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            let second = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            try await eventually { server.openConnectionCount == 2 }
            let third = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            try await eventually { server.refusedConnectionCount == 1 }
            var buffer = ByteBuffer(capacity: 16)
            #expect((try? await third.receive(into: &buffer, maxLength: 16)) ?? 0 == 0)
            #expect(server.openConnectionCount == 2)
            #expect(server.peakConnectionCount == 2)

            await first.close(.normal)
            try await eventually { server.openConnectionCount == 1 }
            let fourth = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            try await fourth.send(ByteBuffer(bytes: [0x34]), endOfStream: false)
            buffer.clear()
            #expect(try await fourth.receive(into: &buffer, maxLength: 16) == 1)
            #expect(server.acceptedConnectionCount == 3)

            for client in [second, third, fourth] { await client.close(.normal) }
            await server.shutdown()
            try await group.waitForAll()
        }
    }

    /// `.backpressure` across the loops: many clients at once through a limit of 3 are all
    /// served, none refused, and every slot comes back.
    @Test(.timeLimit(.minutes(1)))
    func backpressureServesEveryClientAcrossLoops() async throws {
        let server = Server(configuration: ServerConfiguration(maxConnections: 3, connectionLimitPolicy: .backpressure,
                                                               drainTimeout: .seconds(5)),
                            listeners: [ServerListener.byteStream(try BSDSocketListener(), name: "w")],
                            protocols: [WorkerProtocol()], handler: NoContentHandler())
        try await withThrowingTaskGroup { group in
            group.addTask { try await server.run() }
            let port = try #require(try await server.waitUntilRunning().first?.port)
            let answered = try await withThrowingTaskGroup(of: Bool.self) { clients in
                for _ in 0..<48 {
                    clients.addTask { try await Self.ask(port: port) != nil }
                }
                return try await clients.reduce(0) { $0 + ($1 ? 1 : 0) }
            }
            #expect(answered == 48)
            try await eventually { server.openConnectionCount == 0 }
            #expect(server.acceptedConnectionCount == 48)
            #expect(server.refusedConnectionCount == 0)
            #expect(server.peakConnectionCount <= 3)
            await server.shutdown()
            try await group.waitForAll()
        }
    }

    /// #0209: a server over a ``UnixSocketListener`` accepts on every event loop too (duplicate
    /// descriptors taking turns on Apple platforms, `EPOLLEXCLUSIVE` on Linux), and each
    /// connection's task runs on the loop that accepted it.
    @Test(.timeLimit(.minutes(1)))
    func unixSocketConnectionsRunOnTheLoopThatAcceptedThem() async throws {
        var template = Array((NSTemporaryDirectory() + "pla.XXXXXX").utf8CString)
        let folder = String(cString: try #require(mkdtemp(&template)))
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/w.sock"
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let listener = try UnixSocketListener(path: path)
        let server = Server(listeners: [ServerListener.byteStream(listener, name: "unix")],
                            protocols: [WorkerProtocol()], handler: NoContentHandler())
        try await withThrowingTaskGroup { group in
            group.addTask { try await server.run() }
            _ = try await server.waitUntilRunning()
            var workers = Set<Int>()
            let count = 4 * cores
            for _ in 0..<count {
                let client = try await BSDSocketTransport.connect(unixPath: path)
                var buffer = ByteBuffer(capacity: 64)
                try await client.send(ByteBuffer(bytes: [0x21]), endOfStream: false)
                while try await client.receive(into: &buffer, maxLength: 64) > 0 {}
                await client.close(.normal)
                let answer = buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
                let parts = answer.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Int($0) }
                #expect(parts.count == 2 && parts[0] >= 0 && parts[0] == parts[1], "answer: \(answer)")
                if let worker = parts.first { workers.insert(worker) }
            }
            #expect(workers.allSatisfy { $0 < cores })
            #expect(server.acceptedConnectionCount == count)
            let acceptors = try listener.loopAcceptors()
            #expect(acceptors.count == min(cores, WorkerThread.capacity))
            #expect(acceptors.reduce(0) { $0 + $1.acceptedConnectionCount } == count)
            #expect(listener.acceptedConnectionCount == count)
            await server.shutdown()
            try await group.waitForAll()
        }
    }

    /// A restartable Unix-socket listener is handed to the next generation by detaching its
    /// per-loop acceptors (#0209): no relay task, the socket stays open, and connections after
    /// the restart reach the new generation on the loops that accepted them.
    @Test(.timeLimit(.minutes(1)))
    func unixSocketListenerIsHandedOverOnRestart() async throws {
        var template = Array((NSTemporaryDirectory() + "plr.XXXXXX").utf8CString)
        let folder = String(cString: try #require(mkdtemp(&template)))
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/r.sock"
        let address = TransportAddress(unixPath: path)
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let listener = try UnixSocketListener(path: path)
        let made = Mutex(0)
        let server = Server(configuration: ServerConfiguration(drainTimeout: .seconds(2)),
                            listeners: [ServerListener.byteStream(listener, name: "unix").restartable(address: address, identity: "u")],
                            protocols: [WorkerProtocol()], handler: NoContentHandler())
        func ask() async throws -> Bool {
            let client = try await BSDSocketTransport.connect(unixPath: path)
            var buffer = ByteBuffer(capacity: 64)
            try await client.send(ByteBuffer(bytes: [0x21]), endOfStream: false)
            while try await client.receive(into: &buffer, maxLength: 64) > 0 {}
            await client.close(.normal)
            let answer = buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
            let parts = answer.split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { Int($0) }
            return parts.count == 2 && parts[0] >= 0 && parts[0] == parts[1]
        }
        try await withThrowingTaskGroup { group in
            group.addTask { try await server.run() }
            _ = try await server.waitUntilRunning()
            let count = 2 * cores
            for _ in 0..<count { #expect(try await ask()) }
            for round in 0..<2 {
                let next = ServerListener.byteStream(name: "unix") { _ -> UnixSocketListener in
                    made.withLock { $0 += 1 }
                    return try UnixSocketListener(path: path)
                }.restartable(address: address, identity: "u")
                let addresses = try await server.restart(listeners: [next], grace: .milliseconds(50))
                #expect(addresses == [address], "round \(round)")
                for _ in 0..<count { #expect(try await ask(), "round \(round)") }
            }
            #expect(made.withLock { $0 } == 0, "a handed-over listener is not made again")
            #expect(!listener.isClosed)
            #expect(listener.acceptedConnectionCount == 3 * count, "every connection taken by the per-loop acceptors")
            await server.shutdown()
            try await group.waitForAll()
        }
        #expect(listener.isClosed)
    }
}
#endif
