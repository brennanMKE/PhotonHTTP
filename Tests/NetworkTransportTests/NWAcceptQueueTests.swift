#if canImport(Network) // Network.framework listeners: Apple platforms only (#0154)
import HTTPCore
import HTTPTestSupport
@testable import NetworkTransport
import Testing

/// The Network.framework listeners' accept state, confined to the listener's queue (#0208):
/// connections still arrive in order with no lock, and `detach()` ends one accept loop without
/// closing the listener (the graceful-restart hand-over, #0144). Loopback, port 0.
@Suite("NW accept queue (#0208)")
struct NWAcceptQueueTests {
    @Test(.timeLimit(.minutes(1)))
    func manyConnectionsAreHandedOverInOrderOfReadiness() async throws {
        let listener = try await makeListener(limit: 256)
        defer { Task { await listener.close() } }
        var iterator = listener.connections.makeAsyncIterator()
        var clients: [TCPTransport] = []
        for _ in 0..<50 { clients.append(try await TCPTransport.connect(host: "127.0.0.1", port: listener.port)) }
        var accepted = 0
        while accepted < 50, try await iterator.next() != nil { accepted += 1 }
        #expect(accepted == 50)
        #expect(listener.pendingConnectionCount == 0)
        #expect(listener.rejectedConnectionCount == 0)
        for client in clients { await client.close(.normal) }
    }

    @Test(.timeLimit(.minutes(1)))
    func detachEndsTheWaitingAcceptLoopAndTheNextOneContinues() async throws {
        let listener = try await makeListener()
        defer { Task { await listener.close() } }
        let first = Task {
            var iterator = listener.connections.makeAsyncIterator()
            return try await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(50))   // waiting in next()
        listener.detach()
        #expect(try await first.value == nil)

        // A connection that arrives after the detach goes to the next accept loop.
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port)
        var second = listener.connections.makeAsyncIterator()
        let server = try #require(try await second.next())
        try await client.send(ByteBuffer("hi"), endOfStream: false)
        #expect(try await receive(server, exactly: 2).bytes == Array("hi".utf8))
        await client.close(.normal)
        await server.close(.normal)
    }

    @Test(.timeLimit(.minutes(1)))
    func aDetachedIteratorThatComesBackLateEnds() async throws {
        let listener = try await makeListener()
        defer { Task { await listener.close() } }
        var old = listener.connections.makeAsyncIterator()
        listener.detach()
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port)
        #expect(try await old.next() == nil)
        // The connection waits for the current iterator.
        var current = listener.connections.makeAsyncIterator()
        #expect(try await current.next() != nil)
        await client.close(.normal)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAWaitingNextThrowsAndLeavesTheListenerUsable() async throws {
        let listener = try await makeListener()
        defer { Task { await listener.close() } }
        let waiting = Task {
            var iterator = listener.connections.makeAsyncIterator()
            return try await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(30))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port)
        var iterator = listener.connections.makeAsyncIterator()
        #expect(try await iterator.next() != nil)
        await client.close(.normal)
    }

    @Test(.timeLimit(.minutes(1)))
    func closeEndsTheWaitingAcceptLoop() async throws {
        let listener = try await makeListener()
        let waiting = Task {
            var iterator = listener.connections.makeAsyncIterator()
            return try await iterator.next()
        }
        try await Task.sleep(for: .milliseconds(30))
        await listener.close()
        #expect(try await waiting.value == nil)
    }
}
#endif
