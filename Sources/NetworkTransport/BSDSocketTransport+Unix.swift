public import HTTPCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

extension BSDSocketTransport {
    /// Opens a stream connection to the Unix-domain socket at `path` on the shared kqueue
    /// event loop. A missing or refusing socket throws. Cancelling the calling task cancels
    /// the attempt.
    ///
    /// The connection's ``ConnectionInfo/remoteAddress`` is the socket path and its
    /// ``ConnectionInfo/peerCredentials`` are the listening process's (#0178), so a client can
    /// check that the server runs as the expected user.
    public static func connect(unixPath path: String) async throws -> BSDSocketTransport {
        let (address, length) = try UnixSocket.address(path)
        let fd = socket(AF_UNIX, Self.streamType, 0)
        guard fd >= 0 else { throw TransportError(errno: errno) }
        if BSDSocket.setNonBlocking(fd) != 0 {
            let code = errno
            Libc.close(fd)
            throw TransportError(errno: code)
        }
        UnixSocket.configureConnection(fd)
        let core = SocketCore(fd: fd, loop: BSDEventLoop.next(), closesOnCancel: true)
        var target = address
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Libc.connect(fd, $0, length) }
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
            var errorLength = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &errorLength)
            if error != 0 {
                core.requestClose(abortive: false)
                throw TransportError(errno: error)
            }
        }
        let info = ConnectionInfo(remoteAddress: TransportAddress(unixPath: path),
                                  peerCredentials: UnixSocket.peerCredentials(fd))
        return BSDSocketTransport(core: core, info: info)
    }
}

/// Unix-domain socket helpers shared by ``UnixSocketListener`` and
/// ``BSDSocketTransport/connect(unixPath:)`` (#0178).
enum UnixSocket {
    /// The `sockaddr_un` for `path` and its length. Throws `ENAMETOOLONG` for an empty path or
    /// one that does not fit `sun_path` (104 bytes on macOS, 108 on Linux, with the NUL).
    static func address(_ path: String) throws(TransportError) -> (sockaddr_un, socklen_t) {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !pathBytes.isEmpty, pathBytes.count < capacity, !pathBytes.contains(0) else {
            throw TransportError.failed(code: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
            raw[pathBytes.count] = 0
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        #if canImport(Darwin)
        address.sun_len = UInt8(truncatingIfNeeded: length)
        #endif
        return (address, length)
    }

    /// Per-connection options: no `SIGPIPE` (Darwin; Linux ignores the signal process-wide).
    static func configureConnection(_ fd: Int32) {
        #if canImport(Darwin)
        BSDSocket.setOption(fd, SOL_SOCKET, SO_NOSIGPIPE, 1)
        #endif
    }

    /// The peer's credentials as the kernel recorded them at `connect`/`listen` time, or `nil`
    /// if the call fails.
    static func peerCredentials(_ fd: Int32) -> PeerCredentials? {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        let hasPID = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0
        return PeerCredentials(uid: UInt32(uid), gid: UInt32(gid), pid: hasPID ? Int32(pid) : nil)
        #else
        // struct ucred { pid_t pid; uid_t uid; gid_t gid; } (socket(7)); declared here because
        // Glibc exports it only with _GNU_SOURCE.
        var credentials: (pid: Int32, uid: UInt32, gid: UInt32) = (0, 0, 0)
        var length = socklen_t(MemoryLayout<(Int32, UInt32, UInt32)>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0,
              Int(length) == MemoryLayout<(Int32, UInt32, UInt32)>.size else { return nil }
        return PeerCredentials(uid: credentials.uid, gid: credentials.gid,
                               pid: credentials.pid > 0 ? credentials.pid : nil)
        #endif
    }

    /// The file's identity, without following a symbolic link; `nil` when it does not exist
    /// (or cannot be inspected). `isSocket` is false for anything that is not a socket,
    /// symbolic links included.
    static func fileIdentity(_ path: String) -> (isSocket: Bool, device: UInt64, inode: UInt64)? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return ((info.st_mode & S_IFMT) == S_IFSOCK, UInt64(truncatingIfNeeded: info.st_dev),
                UInt64(truncatingIfNeeded: info.st_ino))
    }

    /// Whether a process is accepting on the socket at `path`: a non-blocking connect that is
    /// not refused. A stale socket file (its listener exited) refuses.
    static func isLive(_ path: String) -> Bool {
        guard let (address, length) = try? address(path) else { return false }
        let fd = socket(AF_UNIX, BSDSocketTransport.streamType, 0)
        guard fd >= 0 else { return false }
        defer { Libc.close(fd) }
        _ = BSDSocket.setNonBlocking(fd)
        var target = address
        let result = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Libc.connect(fd, $0, length) }
        }
        if result == 0 { return true }
        let code = errno
        return code != ECONNREFUSED && code != ENOENT
    }
}
