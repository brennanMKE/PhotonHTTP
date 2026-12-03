// A concrete use of MCUServer for scripts/check-embedded.sh. Embedded Swift generates a generic
// type's code only where it is used, so without this most of MCUServer would go unchecked.
import HTTPWire
import MCUServer

/// One client that sends `request` and keeps what it receives.
struct OneClientNetwork: MCUNetwork {
    var request: ByteBuffer
    var response = ByteBuffer()
    var accepted = false

    mutating func accept() -> MCUSocket? {
        if accepted { return nil }
        accepted = true
        return MCUSocket(rawValue: 3)
    }

    mutating func receive(_ socket: MCUSocket, into buffer: UnsafeMutableRawBufferPointer) -> MCUReceiveResult {
        let count = Swift.min(request.readableBytes, buffer.count, 7)
        if count == 0 { return .wouldBlock }
        request.withUnsafeReadableBytes { bytes in
            for i in 0..<count { buffer[i] = bytes[i] }
        }
        request.moveReaderIndex(forwardBy: count)
        return .bytes(count)
    }

    mutating func send(_ socket: MCUSocket, _ bytes: UnsafeRawBufferPointer) -> MCUSendResult {
        response.append(contentsOf: bytes.bytes)
        return .sent(bytes.count)
    }

    mutating func shutdownSending(_ socket: MCUSocket) {}
    mutating func close(_ socket: MCUSocket) {}
    mutating func wait(for interests: [MCUInterest], acceptingConnections: Bool, timeoutMilliseconds: Int32) -> Bool {
        acceptingConnections && !accepted
    }
    mutating func nowMilliseconds() -> UInt64 { 0 }
}

/// Sends `length` request bytes to a server and copies what it answers to `output`. Returns the
/// number of bytes copied.
@_cdecl("mcu_check")
public func check(_ request: UnsafePointer<UInt8>, _ length: Int, _ output: UnsafeMutablePointer<UInt8>, _ capacity: Int) -> Int {
    let bytes = ByteBuffer(bytes: UnsafeBufferPointer(start: request, count: length))
    var server = MCUServer(network: OneClientNetwork(request: bytes)) { request in
        request.isPath("/") ? .html("<h1>Hello, World!</h1>") : MCUResponse(status: .notFound)
    }
    for _ in 0..<(length + 4) { server.poll(timeoutMilliseconds: 0) }
    return server.network.response.withUnsafeReadableBytes { bytes in
        let count = Swift.min(bytes.count, capacity)
        for i in 0..<count { output[i] = bytes[i] }
        return count
    }
}
