import MCUServer

/// A scripted network with a manual clock. A class, so that tests keep a handle on it while the
/// server owns a ``FakeNetworkAdapter``.
final class FakeNetwork {
    struct Peer {
        var incoming: [UInt8] = []
        var finished = false
        var received: [UInt8] = []
        /// Bytes the peer accepts before its window is full.
        var window = Int.max
        var sawEnd = false
        var isClosed = false
        var text: String { String(decoding: received, as: UTF8.self) }
    }

    var now: UInt64 = 1_000
    var backlog: [Int32] = []
    var peers: [Int32: Peer] = [:]
    var maxReceive = Int.max
    var waits: [(accepting: Bool, timeout: Int32)] = []

    func connect(_ request: String = "") -> Int32 {
        let id = Int32(peers.count + 10)
        peers[id] = Peer(incoming: Array(request.utf8))
        backlog.append(id)
        return id
    }

    func write(_ text: String, to id: Int32) { peers[id]!.incoming += Array(text.utf8) }
}

struct FakeNetworkAdapter: MCUNetwork {
    let fake: FakeNetwork

    func accept() -> MCUSocket? {
        fake.backlog.isEmpty ? nil : MCUSocket(rawValue: fake.backlog.removeFirst())
    }

    func receive(_ socket: MCUSocket, into buffer: UnsafeMutableRawBufferPointer) -> MCUReceiveResult {
        precondition(!buffer.isEmpty)
        let peer = fake.peers[socket.rawValue]!
        precondition(!peer.isClosed)
        if peer.incoming.isEmpty { return peer.finished ? .endOfStream : .wouldBlock }
        let count = min(buffer.count, peer.incoming.count, fake.maxReceive)
        buffer.copyBytes(from: peer.incoming[..<count])
        fake.peers[socket.rawValue]!.incoming.removeFirst(count)
        return .bytes(count)
    }

    func send(_ socket: MCUSocket, _ bytes: UnsafeRawBufferPointer) -> MCUSendResult {
        precondition(!bytes.isEmpty)
        let peer = fake.peers[socket.rawValue]!
        precondition(!peer.isClosed && !peer.sawEnd)
        let count = min(bytes.count, peer.window)
        if count == 0 { return .wouldBlock }
        fake.peers[socket.rawValue]!.received += bytes[..<count]
        fake.peers[socket.rawValue]!.window -= count
        return .sent(count)
    }

    func shutdownSending(_ socket: MCUSocket) { fake.peers[socket.rawValue]!.sawEnd = true }

    func close(_ socket: MCUSocket) {
        precondition(!fake.peers[socket.rawValue]!.isClosed, "closed twice")
        fake.peers[socket.rawValue]!.isClosed = true
    }

    func wait(for interests: [MCUInterest], acceptingConnections: Bool, timeoutMilliseconds: Int32) -> Bool {
        fake.waits.append((acceptingConnections, timeoutMilliseconds))
        return acceptingConnections && !fake.backlog.isEmpty
    }

    func nowMilliseconds() -> UInt64 { fake.now }
}
