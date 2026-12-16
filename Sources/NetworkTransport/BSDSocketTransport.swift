public import HTTPCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
#if canImport(CLinuxSystem)
import CLinuxSystem
#endif
import Synchronization

/// A ``ByteStreamTransport`` over a non-blocking POSIX TCP socket and kqueue (#0113).
///
/// An optional alternative to ``TCPTransport`` for **cleartext TCP only**; TLS and QUIC stay on
/// Network.framework. It exists because accepting through `NWListener` costs hundreds of
/// microseconds of CPU per connection on one process-wide serial queue (see
/// `docs/benchmarks/M3-accept.md`).
///
/// ## Demand
///
/// Each ``receive(into:maxLength:)`` makes one `read(2)` of at most `maxLength` bytes straight
/// into the caller's buffer tail. Only when the socket has nothing to read does it arm a
/// one-shot kqueue wait and suspend; the event resumes the task, which reads again. Nothing is
/// read ahead and no bytes are buffered outside the kernel, so a connection that stops
/// receiving applies TCP flow control to the peer.
///
/// ## Sending
///
/// ``send(_:endOfStream:)`` writes until the kernel has accepted every byte, waiting for
/// writability when the socket buffer is full, so a slow reader slows the writer.
/// `endOfStream` then shuts down the write side (`shutdown(SHUT_WR)`, a FIN); receiving
/// continues.
///
/// ## Cancellation and close
///
/// As in ``TCPTransport``: cancelling a task waiting in `receive` or `send` throws
/// `CancellationError` at once and closes the connection; later calls throw
/// ``TransportError/closed``. ``close(_:)`` closes the socket (gracefully, or with a reset for
/// ``CloseReason/abort``) and fails a receive or send in progress with
/// ``TransportError/closed``.
public final class BSDSocketTransport: ByteStreamTransport {
    let core: SocketCore
    public let info: ConnectionInfo
    /// `CLOCK_UPTIME_RAW` nanoseconds when `accept(2)` returned this connection (0 for
    /// outbound connections). An accepted socket is ready at once.
    let acceptedAt: UInt64

    init(core: SocketCore, info: ConnectionInfo, acceptedAt: UInt64 = 0) {
        self.core = core
        self.info = info
        self.acceptedAt = acceptedAt
    }

    deinit {
        core.requestClose(abortive: false)
    }

    /// When the listener accepted this connection and when it became ready (the same instant
    /// for a socket), in `CLOCK_UPTIME_RAW` nanoseconds. For `sws-bench accept`.
    @_spi(Benchmark) public var acceptTimestamps: (handedOver: UInt64, ready: UInt64) {
        (acceptedAt, acceptedAt)
    }

    /// The event loop that owns this socket (epoll on Linux #0173, kqueue on Apple platforms
    /// #0192): the server runs the connection's task on that loop's thread, so a readiness
    /// event resumes it without a thread hop. `nil` on macOS with the `SharedKqueueLoops` trait
    /// (#0211): connection tasks then run on the global pool, as before #0192.
    #if canImport(Darwin) && SharedKqueueLoops
    public var preferredTaskExecutor: (any TaskExecutor)? { nil }
    #else
    public var preferredTaskExecutor: (any TaskExecutor)? { core.loop }
    #endif

    // MARK: Client

    /// Opens a TCP connection to the numeric address `host:port` and returns once it is
    /// established. A refused or unreachable connection throws. Cancelling the calling task
    /// cancels the attempt.
    public static func connect(
        host: String,
        port: UInt16,
        configuration: TCPConfiguration = TCPConfiguration()
    ) async throws -> BSDSocketTransport {
        guard port != 0, let address = BSDSocket.address(host: host, port: port) else {
            throw TransportError.failed(code: EINVAL)
        }
        let fd = socket(Int32(address.ss_family), Self.streamType, 0)
        guard fd >= 0 else { throw TransportError(errno: errno) }
        if BSDSocket.setNonBlocking(fd) != 0 {
            let code = errno
            Libc.close(fd)
            throw TransportError(errno: code)
        }
        BSDSocket.configureConnection(fd, configuration)
        let core = SocketCore(fd: fd, loop: BSDEventLoop.next(), closesOnCancel: true)
        var storage = address
        let result = withUnsafePointer(to: &storage) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Libc.connect(fd, $0, BSDSocket.length(of: address)) }
        }
        if result != 0 {
            let code = errno
            guard code == EINPROGRESS || code == EINTR else {
                core.requestClose(abortive: false)
                throw TransportError(errno: code)
            }
            switch await core.wait(.write) {
            case .ready: break
            case .cancelled: throw CancellationError()
            case .closed: throw TransportError.closed
            }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length)
            if error != 0 {
                core.requestClose(abortive: false)
                throw TransportError(errno: error)
            }
        }
        var peer = sockaddr_storage()
        var peerLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &peerLength) }
        }
        let info = ConnectionInfo(localAddress: BSDSocket.localAddress(fd), remoteAddress: BSDSocket.transportAddress(peer))
        return BSDSocketTransport(core: core, info: info)
    }

    // MARK: ByteStreamTransport

    public func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int {
        precondition(maxLength > 0, "maxLength must be positive")
        let start = try core.state.withLock { state throws(TransportError) -> Bool in
            if state.closedLocally { throw .closed }
            if state.receiving { throw .receiveAlreadyPending }
            if let error = state.inputError { throw error }
            if state.inputEnded { return false }
            state.receiving = true
            return true
        }
        guard start else { return 0 }
        defer { core.state.withLock { $0.receiving = false } }

        while true {
            guard let fd = core.acquire() else { throw TransportError.closed }
            let result: Int = buffer.withUnsafeMutableWritableBytes(minimumWritableBytes: maxLength) { tail in
                let n = read(fd, tail.baseAddress, maxLength)
                return n >= 0 ? n : -Int(errno)
            }
            core.release()
            if result > 0 {
                buffer.commitWritten(result)
                return result
            }
            if result == 0 {
                core.state.withLock { $0.inputEnded = true }
                return 0
            }
            let code = Int32(-result)
            if code == EINTR { continue }
            if code == EAGAIN {
                switch await core.wait(.read) {
                case .ready: continue
                case .cancelled: throw CancellationError()
                case .closed: throw TransportError.closed
                }
            }
            let error = core.state.withLock { state -> TransportError in
                let error = state.closedLocally ? TransportError.closed : TransportError(errno: code)
                state.inputError = error
                return error
            }
            throw error
        }
    }

    public func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws {
        try core.state.withLock { state throws(TransportError) in
            if state.closedLocally { throw .closed }
            if state.outputShutdown { throw .outputShutdown }
            precondition(!state.sending, "BSDSocketTransport: concurrent send calls")
            state.sending = true
            if endOfStream { state.outputShutdown = true }
        }
        defer { core.state.withLock { $0.sending = false } }

        let total = bytes.readableBytes
        if endOfStream && total > 0, let fd = core.acquire() {
            // Hold the last bytes until the shutdown below, so they leave with the FIN in one
            // segment (#0174). Otherwise a client that closes as soon as it has the response
            // can send its FIN before ours arrives: a simultaneous close, which leaves the
            // client in TIME_WAIT too and runs it out of ports under new-connection load.
            _ = BSDSocket.setOption(fd, Int32(IPPROTO_TCP), Self.corkOption, 1)
            core.release()
        }
        var offset = 0
        while offset < total {
            guard let fd = core.acquire() else { throw TransportError.closed }
            let result: Int = bytes.withUnsafeReadableBytes { raw in
                let n = write(fd, raw.baseAddress! + offset, total - offset)
                return n >= 0 ? n : -Int(errno)
            }
            core.release()
            if result >= 0 {
                offset += result
                continue
            }
            let code = Int32(-result)
            if code == EINTR { continue }
            if code == EAGAIN {
                switch await core.wait(.write) {
                case .ready: continue
                case .cancelled: throw CancellationError()
                case .closed: throw TransportError.closed
                }
            }
            throw core.state.withLock { $0.closedLocally } ? TransportError.closed : TransportError(errno: code)
        }
        if endOfStream {
            guard let fd = core.acquire() else { throw TransportError.closed }
            let result = shutdown(fd, Int32(SHUT_WR))
            let code = errno
            core.release()
            if result != 0 && code != ENOTCONN { throw TransportError(errno: code) }
        }
    }

    /// Sends `region` with `sendfile(2)`: the kernel copies from the page cache to the socket,
    /// so no bytes pass through user space (#0084). The socket is non-blocking: a partial send
    /// waits for writability, which is the backpressure, and cancellation while waiting throws
    /// `CancellationError` as in ``send(_:endOfStream:)``. Callers slice large regions (the
    /// HTTP/1.1 runner sends at most 1 MiB per call, each under the send timeout).
    ///
    /// - Throws: ``TransportError/unexpectedEndOfFile`` when the file is shorter than the
    ///   region, ``TransportError/closed``, or the socket error.
    public func sendFile(_ region: FileRegion) async throws {
        guard region.length > 0 else { return }
        try core.state.withLock { state throws(TransportError) in
            if state.closedLocally { throw .closed }
            if state.outputShutdown { throw .outputShutdown }
            precondition(!state.sending, "BSDSocketTransport: concurrent send calls")
            state.sending = true
        }
        defer { core.state.withLock { $0.sending = false } }

        var offset = region.offset
        var remaining = region.length
        while remaining > 0 {
            guard let fd = core.acquire() else { throw TransportError.closed }
            #if canImport(Darwin)
            var length = off_t(remaining)
            let result = Darwin.sendfile(region.file.rawValue, fd, off_t(offset), &length, nil, 0)
            let code = result == 0 ? 0 : errno
            #else
            // Linux: sendfile(out, in, &offset, count) returns the bytes sent; map it onto the
            // Darwin shape (result 0 with `length` sent, or -1 with errno and partial length).
            var fileOffset = off_t(offset)
            let sent = sendfile(fd, region.file.rawValue, &fileOffset, Int(min(remaining, Int64(Int32.max))))
            let code = sent < 0 ? errno : 0
            var length = off_t(max(sent, 0))
            let result: Int32 = sent < 0 ? -1 : 0
            #endif
            core.release()
            offset += Int64(length)
            remaining -= Int64(length)
            if result == 0 {
                // Complete, or end of file before the region's end.
                if remaining > 0 && length == 0 { throw TransportError.unexpectedEndOfFile }
                continue
            }
            if code == EINTR { continue }
            if code == EAGAIN {
                if length > 0 { continue }       // made progress; try again before waiting
                switch await core.wait(.write) {
                case .ready: continue
                case .cancelled: throw CancellationError()
                case .closed: throw TransportError.closed
                }
            }
            if (code == ENOTSUP || code == EOPNOTSUPP) && offset == region.offset {
                // A file `sendfile` cannot read (not a regular file on a supporting file
                // system): fall back to the bounded read loop, which calls `send`.
                core.state.withLock { $0.sending = false }
                defer { core.state.withLock { $0.sending = true } }
                try await sendFileByReading(FileRegion(file: region.file, offset: offset, length: remaining),
                                            chunkSize: FileRegion.defaultChunkSize)
                return
            }
            throw core.state.withLock { $0.closedLocally } ? TransportError.closed : TransportError(errno: code)
        }
    }

    /// Whether an idle connection can still be used: nothing is waiting to be read and the
    /// peer has not closed or reset it. One non-blocking `recv(MSG_PEEK)`, no suspension. For
    /// a pooled client connection before reuse (#0120): an upstream that closed a keep-alive
    /// connection while it sat idle has left a FIN (or stray bytes) in the receive buffer.
    public var isIdleAndOpen: Bool {
        let open = core.state.withLock { state in
            !state.closedLocally && !state.inputEnded && state.inputError == nil && !state.receiving
        }
        guard open, let fd = core.acquire() else { return false }
        defer { core.release() }
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
        return n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)
    }

    public func close(_ reason: CloseReason) async {
        let first = core.state.withLock { state -> Bool in
            defer { state.closeCalled = true; state.closedLocally = true }
            return !state.closeCalled
        }
        guard first else { return }
        core.requestClose(abortive: reason.isAbortive)
    }
}

extension BSDSocketTransport {
    /// Holds partial segments until uncorked or shut down: `TCP_NOPUSH` on Darwin, `TCP_CORK`
    /// on Linux.
    static var corkOption: Int32 {
        #if canImport(Darwin)
        TCP_NOPUSH
        #else
        Int32(TCP_CORK)
        #endif
    }

    /// `SOCK_STREAM`, whose type differs between Darwin (`Int32`) and Glibc (`__socket_type`).
    package static var streamType: Int32 {
        #if canImport(Glibc)
        Int32(SOCK_STREAM.rawValue)
        #else
        SOCK_STREAM
        #endif
    }
}
