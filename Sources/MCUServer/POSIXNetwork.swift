// BSD sockets, for running an MCUServer on a Mac or Linux. Not part of an Embedded build.
#if canImport(Darwin) || canImport(Glibc) || canImport(Musl)
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A listening socket could not be opened.
public struct POSIXNetworkError: Error, Sendable, Hashable {
    /// The `errno` of the call that failed.
    public var code: Int32
}

/// ``MCUNetwork`` over BSD sockets and `poll`. Listens on the IPv4 loopback address only.
public struct POSIXNetwork: MCUNetwork, ~Copyable {
    private let listener: Int32
    /// The port it listens on, also when created with port 0.
    public let port: UInt16
    private var descriptors: [pollfd] = []

    public init(port: UInt16, backlog: Int32 = 16) throws(POSIXNetworkError) {
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw POSIXNetworkError(code: errno) }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let opened = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && listen(fd, backlog) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard opened, setNonBlocking(fd) else {
            let code = errno
            _ = closeDescriptor(fd)
            throw POSIXNetworkError(code: code)
        }
        listener = fd
        self.port = UInt16(bigEndian: address.sin_port)
    }

    deinit { _ = closeDescriptor(listener) }

    public mutating func accept() -> MCUSocket? {
        let fd = acceptDescriptor(listener)
        guard fd >= 0 else { return nil }
        guard setNonBlocking(fd) else {
            _ = closeDescriptor(fd)
            return nil
        }
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        return MCUSocket(rawValue: fd)
    }

    public mutating func receive(_ socket: MCUSocket, into buffer: UnsafeMutableRawBufferPointer) -> MCUReceiveResult {
        let count = recv(socket.rawValue, buffer.baseAddress, buffer.count, 0)
        if count > 0 { return .bytes(count) }
        if count == 0 { return .endOfStream }
        return isTransient(errno) ? .wouldBlock : .failed
    }

    public mutating func send(_ socket: MCUSocket, _ bytes: UnsafeRawBufferPointer) -> MCUSendResult {
        let count = sendBytes(socket.rawValue, bytes)
        if count > 0 { return .sent(count) }
        return count < 0 && isTransient(errno) ? .wouldBlock : .failed
    }

    public mutating func shutdownSending(_ socket: MCUSocket) {
        _ = shutdown(socket.rawValue, Int32(SHUT_WR))
    }

    public mutating func close(_ socket: MCUSocket) {
        _ = closeDescriptor(socket.rawValue)
    }

    public mutating func wait(for interests: [MCUInterest], acceptingConnections: Bool, timeoutMilliseconds: Int32) -> Bool {
        descriptors.removeAll(keepingCapacity: true)
        // poll ignores a negative descriptor.
        descriptors.append(pollfd(fd: acceptingConnections ? listener : -1, events: Int16(POLLIN), revents: 0))
        for interest in interests {
            descriptors.append(pollfd(fd: interest.socket.rawValue,
                                      events: Int16(interest.wantsWrite ? POLLOUT : POLLIN), revents: 0))
        }
        let ready = poll(&descriptors, nfds_t(descriptors.count), timeoutMilliseconds)
        return ready > 0 && descriptors[0].revents != 0
    }

    public mutating func nowMilliseconds() -> UInt64 {
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC, &time)
        return UInt64(time.tv_sec) * 1_000 + UInt64(time.tv_nsec) / 1_000_000
    }
}

// Calls whose names collide with methods of `POSIXNetwork`.

private func closeDescriptor(_ fd: Int32) -> Int32 { close(fd) }
private func acceptDescriptor(_ fd: Int32) -> Int32 { accept(fd, nil, nil) }

private func sendBytes(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Int {
    #if canImport(Darwin)
    send(fd, bytes.baseAddress, bytes.count, 0)   // SO_NOSIGPIPE is set on the socket
    #else
    send(fd, bytes.baseAddress, bytes.count, Int32(MSG_NOSIGNAL))
    #endif
}

private func isTransient(_ code: Int32) -> Bool { code == EAGAIN || code == EWOULDBLOCK || code == EINTR }

private func setNonBlocking(_ fd: Int32) -> Bool {
    let flags = fcntl(fd, F_GETFL)
    return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
}
#endif
