import Foundation
import HTTPCore
import NetworkTransport
import Testing

/// The Unix-domain socket listener (#0178): accepting with peer credentials, stale socket
/// files, refusing to replace anything else, and removing its own file on close. Every socket
/// lives in a fresh 0700 folder under `$TMPDIR`.
@Suite struct UnixSocketListenerTests {
    /// A fresh 0700 folder under `$TMPDIR` (short, so socket paths fit `sun_path`).
    static func folder() throws -> String {
        var template = Array((NSTemporaryDirectory() + "pux.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { throw TransportError.failed(code: errno) }
        let path = String(cString: made)
        chmod(path, 0o700)
        return path
    }

    static func remove(_ folder: String) {
        try? FileManager.default.removeItem(atPath: folder)
    }

    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Binds a socket at `path` and closes the descriptor without unlinking: what a listener
    /// that crashed leaves behind.
    static func leaveStaleSocket(at path: String) throws {
        #if canImport(Glibc)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes); $0[bytes.count] = 0 }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0 else { throw TransportError.failed(code: errno) }
    }

    @Test(.timeLimit(.minutes(1)))
    func acceptsWithPeerCredentialsOnBothEnds() async throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let path = folder + "/s.sock"
        let listener = try UnixSocketListener(path: path)
        let address = try await listener.listen()
        #expect(address.unixPath == path)
        #expect(address.description == "unix:\(path)")
        try await withThrowingTaskGroup(of: ConnectionInfo?.self) { group in
            group.addTask {
                var iterator = listener.connections.makeAsyncIterator()
                guard let server = try await iterator.next() else { return nil }
                var buffer = ByteBuffer()
                _ = try await server.receive(into: &buffer, maxLength: 16)
                try await server.send(buffer, endOfStream: true)
                await server.close(.normal)
                return server.info
            }
            let client = try await BSDSocketTransport.connect(unixPath: path)
            try await client.send(ByteBuffer(bytes: Array("ping".utf8)), endOfStream: false)
            var answer = ByteBuffer()
            while try await client.receive(into: &answer, maxLength: 16) > 0 {}
            #expect(answer == ByteBuffer(bytes: Array("ping".utf8)))
            // The client sees the server's credentials (this process).
            #expect(client.info.peerCredentials?.uid == getuid())
            #expect(client.info.peerCredentials?.gid == getgid())
            #expect(client.info.remoteAddress?.unixPath == path)
            await client.close(.normal)
            let serverInfo = try await group.next()!!
            #expect(serverInfo.peerCredentials?.uid == getuid())
            #expect(serverInfo.peerCredentials?.gid == getgid())
            #expect(serverInfo.peerCredentials?.pid == getpid())
            #expect(serverInfo.localAddress?.unixPath == path)
            #expect(serverInfo.remoteAddress == nil)
            #expect(serverInfo.isSecure == false)
        }
        #expect(listener.acceptedConnectionCount == 1)
        await listener.close()
        #expect(!Self.exists(path), "close removes the socket file")
    }

    /// `sendFile` over a Unix socket (StaticFiles' path): `sendfile(2)`, or the transport's
    /// read loop where the platform refuses `sendfile` on a Unix socket.
    @Test(.timeLimit(.minutes(1)))
    func sendFileDeliversTheRegion() async throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let file = folder + "/content.bin"
        let content = (0..<(1 << 20) + 4321).map { UInt8(truncatingIfNeeded: $0 &* 131) }
        try Data(content).write(to: URL(fileURLWithPath: file))
        let path = folder + "/f.sock"
        let listener = try UnixSocketListener(path: path)
        try await listener.listen()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                var iterator = listener.connections.makeAsyncIterator()
                guard let server = try await iterator.next() else { return }
                let descriptor = try OwnedFileDescriptor.openForReading(path: file)
                try await server.sendFile(FileRegion(file: descriptor, offset: 10, length: Int64(content.count - 20)))
                try await server.send(ByteBuffer(), endOfStream: true)
                await server.close(.normal)
            }
            let client = try await BSDSocketTransport.connect(unixPath: path)
            var received: [UInt8] = []
            var buffer = ByteBuffer()
            while try await client.receive(into: &buffer, maxLength: 64 * 1024) > 0 {
                buffer.withUnsafeReadableBytes { received.append(contentsOf: $0) }
                buffer.clear()
            }
            #expect(received == Array(content[10..<(content.count - 10)]))
            await client.close(.normal)
            try await group.waitForAll()
        }
        await listener.close()
    }

    @Test(.timeLimit(.minutes(1)))
    func replacesAStaleSocket() async throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let path = folder + "/stale.sock"
        try Self.leaveStaleSocket(at: path)
        #expect(Self.exists(path))
        let listener = try UnixSocketListener(path: path)
        try await listener.listen()
        let client = try await BSDSocketTransport.connect(unixPath: path)
        await client.close(.normal)
        await listener.close()
        #expect(!Self.exists(path))
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesALiveSocket() async throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let path = folder + "/live.sock"
        let first = try UnixSocketListener(path: path)
        try await first.listen()
        let second = try UnixSocketListener(path: path)
        await #expect(throws: TransportError.failed(code: EADDRINUSE)) { try await second.listen() }
        await second.close()
        #expect(Self.exists(path), "a listener that never bound leaves the live socket alone")
        // The first still accepts.
        let client = try await BSDSocketTransport.connect(unixPath: path)
        await client.close(.normal)
        await first.close()
        #expect(!Self.exists(path))
    }

    @Test(.timeLimit(.minutes(1)))
    func refusesRegularFilesFoldersAndSymbolicLinks() async throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let file = folder + "/file"
        FileManager.default.createFile(atPath: file, contents: Data("keep".utf8))
        let directory = folder + "/dir"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
        // A link to a stale socket: the listener must not follow it (nor remove the target).
        let target = folder + "/target.sock"
        try Self.leaveStaleSocket(at: target)
        let link = folder + "/link.sock"
        #expect(symlink(target, link) == 0)

        for path in [file, directory, link] {
            let listener = try UnixSocketListener(path: path)
            await #expect(throws: TransportError.failed(code: EADDRINUSE)) { try await listener.listen() }
            await listener.close()
            #expect(Self.exists(path))
        }
        #expect(try String(contentsOfFile: file, encoding: .utf8) == "keep")
        #expect(Self.exists(target))
    }

    @Test(.timeLimit(.minutes(1)))
    func closeLeavesAReplacementsFileAlone() async throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let path = folder + "/r.sock"
        let first = try UnixSocketListener(path: path)
        try await first.listen()
        // Someone removes our file and a new listener binds the path.
        unlink(path)
        let second = try UnixSocketListener(path: path)
        try await second.listen()
        await first.close()
        #expect(Self.exists(path), "the first listener's close must not remove the second's socket")
        let client = try await BSDSocketTransport.connect(unixPath: path)
        await client.close(.normal)
        await second.close()
        #expect(!Self.exists(path))
    }

    @Test func rejectsPathsThatDoNotFit() {
        #expect(throws: TransportError.self) { try UnixSocketListener(path: "") }
        #expect(throws: TransportError.self) { try UnixSocketListener(path: "/tmp/" + String(repeating: "x", count: 200)) }
    }

    @Test(.timeLimit(.minutes(1)))
    func closeEndsConnections() async throws {
        let folder = try Self.folder()
        defer { Self.remove(folder) }
        let listener = try UnixSocketListener(path: folder + "/c.sock")
        try await listener.listen()
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                var iterator = listener.connections.makeAsyncIterator()
                return try await iterator.next() == nil
            }
            try await Task.sleep(for: .milliseconds(50))
            await listener.close()
            #expect(try await group.next() == true)
        }
    }
}
