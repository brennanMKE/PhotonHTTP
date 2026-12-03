import Foundation
import HTTPWire
import MCUServer
import Testing

@Suite struct POSIXNetworkTests {
    /// Real sockets: a page far larger than a socket buffer, and several clients at once.
    @Test(.timeLimit(.minutes(1))) func servesURLSessionOverLoopback() async throws {
        let (ports, port) = AsyncStream<UInt16>.makeStream()
        let stop = Flag()
        let thread = Thread {
            guard let network = try? POSIXNetwork(port: 0) else { return port.finish() }
            port.yield(network.port)
            var big = ByteBuffer(capacity: 2_000_000)
            for i in 0..<2_000_000 { big.append(UInt8(truncatingIfNeeded: i)) }
            var server = MCUServer(network: network) { request in
                request.isPath("/big") ? MCUResponse(body: .bytes(big)) : .html("<h1>Hello</h1>")
            }
            while !stop.isSet { server.poll(timeoutMilliseconds: 20) }
        }
        thread.start()
        defer { stop.set() }
        var iterator = ports.makeAsyncIterator()
        let number = try #require(await iterator.next())
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let base = "http://127.0.0.1:\(number)"
        let (data, response) = try await session.data(from: URL(string: base + "/")!)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(data == Data("<h1>Hello</h1>".utf8))

        let expected = Data((0..<2_000_000).map { UInt8(truncatingIfNeeded: $0) })
        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<8 {
                group.addTask { try await session.data(from: URL(string: base + "/big")!).0 }
            }
            for try await body in group { #expect(body == expected) }
        }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
