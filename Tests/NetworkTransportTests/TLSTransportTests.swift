#if canImport(Network) // Network.framework, Security.framework or URLSession WebSockets: Apple platforms only (#0154)
import Foundation
import HTTPCore
import HTTPTestSupport
import Network
@testable import NetworkTransport
import Security
import Synchronization
import Testing

/// The TLS listener (#0087) and ALPN in `ConnectionInfo` (#0088). Every test binds 127.0.0.1
/// port 0 and uses the in-memory test identity; clients pin the test certificate in-process,
/// so nothing touches the keychain or trust settings (AGENTS.md).
@Suite struct TLSTransportTests {
    static func tlsConfiguration(
        alpn: [String] = ["http/1.1"], handshakeTimeout: Duration = .seconds(10)
    ) throws -> TLSConfiguration {
        let (identity, _) = try quicTestIdentity()
        return TLSConfiguration(identity: identity, alpn: alpn, handshakeTimeout: handshakeTimeout)
    }

    static func client(alpn: [String] = ["http/1.1"], maximumVersion: TLSVersion? = nil) throws -> TLSClientConfiguration {
        let (_, certificate) = try quicTestIdentity()
        return TLSClientConfiguration(alpn: alpn, pinnedCertificate: certificate, maximumVersion: maximumVersion)
    }

    static func makeListener(_ tls: TLSConfiguration) async throws -> TCPListener {
        let listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0), tls: tls)
        try await listener.start()
        return listener
    }

    static func accept(_ listener: TCPListener) async throws -> TCPTransport {
        var iterator = listener.connections.makeAsyncIterator()
        guard let transport = try await iterator.next() else { throw TransportError.closed }
        return transport
    }

    @Test(.timeLimit(.minutes(1)))
    func identityLoadsFromConfiguration() throws {
        let material = try TestIdentity.load()
        let path = material.directory + "/server.p12"
        let tls = try TLSConfiguration(pkcs12Path: path, password: TestIdentity.password)
        #expect(tls.identity.certificateDER == material.certificateDER)
        #expect(tls.minimumVersion == .v1_2)
        #expect(tls.alpn == ["http/1.1"])
        #expect(tls.clientAuthentication == nil)
        #expect(throws: TLSIdentityError.importFailed(status: errSecAuthFailed)) {
            _ = try TLSConfiguration(pkcs12Path: path, password: "wrong password")
        }
        #expect(throws: TLSIdentityError.fileUnreadable(path: "/nonexistent/server.p12")) {
            _ = try TLSConfiguration(pkcs12Path: "/nonexistent/server.p12", password: "x")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func echoOverTLSReportsALPNAndVersion() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration(alpn: ["x-test", "http/1.1"]))
        defer { Task { await listener.close() } }
        async let accepted = Self.accept(listener)
        let client = try await TCPTransport.connect(
            host: "127.0.0.1", port: listener.port, tls: try Self.client(alpn: ["x-test"]))
        let server = try await accepted

        #expect(server.info.isSecure)
        #expect(server.info.negotiatedALPN == "x-test")
        #expect(server.info.tlsVersion == .v1_3)
        #expect(client.info.isSecure)
        #expect(client.info.negotiatedALPN == "x-test")
        #expect(server.info.remoteAddress?.host == "127.0.0.1")

        var out = ByteBuffer()
        out.append(contentsOf: Array("hello over tls".utf8))
        try await client.send(out, endOfStream: false)
        let received = try await receive(server, exactly: out.readableBytes)
        #expect(received.bytes == Array("hello over tls".utf8))
        try await server.send(received, endOfStream: true)
        let echoed = try await receive(client, exactly: out.readableBytes)
        #expect(echoed.bytes == Array("hello over tls".utf8))

        await client.close(.normal)
        await server.close(.normal)
    }

    @Test(.timeLimit(.minutes(1)))
    func tls12IsAcceptedAndNoALPNIsReportedAsNil() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration())
        defer { Task { await listener.close() } }
        async let accepted = Self.accept(listener)
        let client = try await TCPTransport.connect(
            host: "127.0.0.1", port: listener.port, tls: try Self.client(alpn: [], maximumVersion: .v1_2))
        let server = try await accepted
        #expect(server.info.isSecure)
        #expect(server.info.tlsVersion == .v1_2)
        #expect(server.info.negotiatedALPN == nil)
        await client.close(.normal)
        await server.close(.normal)
    }

    /// A cleartext client on the TLS port: the handshake fails, the connection is closed and
    /// never handed over, and the listener keeps serving.
    @Test(.timeLimit(.minutes(1)))
    func garbageHandshakeIsClosedAndListenerSurvives() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration())
        defer { Task { await listener.close() } }

        let raw = RawClient(port: listener.port)
        try await raw.start()
        try await raw.send(Array("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8) + [UInt8](repeating: 0x16, count: 64))
        // The server answers with a TLS alert at most, then closes.
        var ended = false
        for _ in 0..<8 {
            let (_, isComplete, error) = await raw.receive()
            if isComplete || error != nil { ended = true; break }
        }
        #expect(ended)
        raw.cancel()
        try await waitFor { listener.failedHandshakeCount == 1 }
        #expect(listener.pendingConnectionCount == 0)

        try await expectGoodHandshake(listener)
    }

    /// A client offering only an ALPN token the server does not accept: Network.framework
    /// ends the handshake with a `no_application_protocol` alert (RFC 7301 §3.2). The server
    /// counts the failure, hands nothing over, and serves the next client.
    @Test(.timeLimit(.minutes(1)))
    func wrongALPNSurvives() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration())
        defer { Task { await listener.close() } }

        await #expect(throws: (any Error).self) {
            _ = try await TCPTransport.connect(
                host: "127.0.0.1", port: listener.port, tls: try Self.client(alpn: ["x-unknown"]))
        }
        try await waitFor { listener.failedHandshakeCount == 1 }
        #expect(listener.pendingConnectionCount == 0)
        try await expectGoodHandshake(listener)
    }

    /// A client that connects and sends nothing is reset after the handshake timeout and does
    /// not hold a pending slot. The timeout is 1 s so the good handshake that follows, under the
    /// same timeout, completes on a loaded machine too (#0243).
    @Test(.timeLimit(.minutes(1)))
    func silentClientHitsHandshakeTimeout() async throws {
        let listener = try await Self.makeListener(
            try Self.tlsConfiguration(handshakeTimeout: .seconds(1)))
        defer { Task { await listener.close() } }

        let raw = RawClient(port: listener.port)
        // Timed from before the connect (#0249): the server's timer starts when it accepts,
        // which under load can be well before `start()` returns here.
        let start = ContinuousClock.now
        try await raw.start()
        let (_, isComplete, error) = await raw.receive()
        let elapsed = ContinuousClock.now - start
        #expect(isComplete || error != nil)
        #expect(elapsed >= .milliseconds(900) && elapsed < .seconds(5), "closed after \(elapsed)")
        raw.cancel()
        try await waitFor { listener.failedHandshakeCount == 1 }
        #expect(listener.pendingConnectionCount == 0)
        try await expectGoodHandshake(listener)
    }

    /// A handshake timer outlives its connection: it must not reset a later connection whose
    /// transport happens to live at the freed one's address (#0233). TLS connections opened one
    /// after another for several timeouts: none may be reset much sooner than the timeout (a
    /// stale timer reset its victim a few milliseconds into the handshake). A handshake that
    /// really takes the timeout under a loaded machine is not counted.
    @Test(.timeLimit(.minutes(1)))
    func staleHandshakeTimerLeavesLaterConnectionsAlone() async throws {
        let timeout = Duration.milliseconds(100)
        let listener = try await Self.makeListener(try Self.tlsConfiguration(handshakeTimeout: timeout))
        let client = try Self.client()
        let port = listener.port
        let (connections, early) = try await withThrowingTaskGroup(of: (Int, Int).self) { group in
            // The server side: every connection that completes its handshake is closed.
            group.addTask {
                for try await server in listener.connections { await server.close(.normal) }
                return (0, 0)
            }
            group.addTask {
                var connections = 0
                var early = 0
                // At least 3 s and more than 20 connections: a loaded machine times out slow
                // handshakes, which are not counted but take time, so it may need longer (#0243).
                let start = ContinuousClock.now
                while ContinuousClock.now - start < .seconds(3)
                    || (connections <= 20 && ContinuousClock.now - start < .seconds(20)) {
                    connections += 1
                    let started = ContinuousClock.now
                    let connected = await withTaskGroup(of: Bool.self) { attempt in
                        attempt.addTask {
                            guard let transport = try? await TCPTransport.connect(host: "127.0.0.1", port: port, tls: client) else {
                                return false
                            }
                            await transport.close(.normal)
                            return true
                        }
                        attempt.addTask {
                            try? await Task.sleep(for: .seconds(2))
                            return true   // still waiting: slow, not reset early
                        }
                        let first = await attempt.next() ?? true
                        attempt.cancelAll()
                        return first
                    }
                    if !connected && ContinuousClock.now - started < timeout / 2 { early += 1 }
                }
                return (connections, early)
            }
            let result = try await group.next() ?? (0, 0)
            await listener.close()
            group.cancelAll()
            return result
        }
        #expect(connections > 20, "only \(connections) connections in 20 s")
        #expect(early == 0, "\(early) of \(connections) connections reset early in the handshake")
    }

    /// A client whose verify block rejects the server: the server sees a failed handshake.
    @Test(.timeLimit(.minutes(1)))
    func rejectedCertificateFailsOnBothSides() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration())
        defer { Task { await listener.close() } }
        let wrongPin = TLSClientConfiguration(pinnedCertificate: [0x30, 0x00])
        await #expect(throws: (any Error).self) {
            _ = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port, tls: wrongPin)
        }
        try await waitFor { listener.failedHandshakeCount == 1 }
        try await expectGoodHandshake(listener)
    }

    @Test(.timeLimit(.minutes(1)))
    func clientAuthenticationHookRuns() async throws {
        let (identity, _) = try quicTestIdentity()
        let seen = Mutex<Int>(0)
        let tls = TLSConfiguration(
            identity: identity,
            clientAuthentication: .init(required: true) { _ in
                seen.withLock { $0 += 1 }
                return true
            })
        let listener = try await Self.makeListener(tls)
        defer { Task { await listener.close() } }
        // A client without a certificate is refused when one is required.
        var refused = false
        do {
            let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port, tls: try Self.client())
            // In TLS 1.3 the client is ready before the server checks its (missing)
            // certificate, so the refusal shows up as the connection ending.
            var buffer = ByteBuffer()
            refused = try await client.receive(into: &buffer, maxLength: 1) == 0
            await client.close(.normal)
        } catch {
            refused = true
        }
        #expect(refused)
        try await waitFor { listener.failedHandshakeCount == 1 }
        #expect(seen.withLock { $0 } == 0)
    }

    // MARK: Peer certificate chain (#0177)

    /// A client identity of its own (`.test-identity/NAME/`), loaded in memory only.
    static func clientIdentity(_ name: String) throws -> TLSIdentity {
        let material = try TestIdentity.load(name: name)
        return try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
    }

    /// Two clients with different certificates each show up in `info.peerCertificateChain`
    /// with their own leaf, the same chain the verify block accepted.
    @Test(.timeLimit(.minutes(1)))
    func mutualTLSReportsEachClientsCertificateChain() async throws {
        let (identity, serverCertificate) = try quicTestIdentity()
        let clientA = try Self.clientIdentity("mtls-client-a")
        let clientB = try Self.clientIdentity("mtls-client-b")
        #expect(clientA.certificateDER != clientB.certificateDER)
        let verified = Mutex<[[[UInt8]]]>([])
        let tls = TLSConfiguration(identity: identity, clientAuthentication: .init(required: true) { chain in
            verified.withLock { $0.append(chain) }
            return true
        })
        let listener = try await Self.makeListener(tls)
        defer { Task { await listener.close() } }
        var connections = listener.connections.makeAsyncIterator()

        for client in [clientA, clientB] {
            var configuration = try Self.client()
            configuration.identity = client
            let transport = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port, tls: configuration)
            guard let server = try await connections.next() else { throw TransportError.closed }
            let chain = try #require(server.info.peerCertificateChain)
            #expect(chain.first == client.certificateDER)
            #expect(verified.withLock { $0.last } == chain)
            // The client side reports the server's chain.
            #expect(transport.info.peerCertificateChain?.first == serverCertificate)
            await transport.close(.normal)
            await server.close(.normal)
        }
        #expect(verified.withLock { $0.count } == 2)
    }

    /// No client certificate means no chain: neither when the server does not ask for one nor
    /// when it asks but does not require one.
    @Test(.timeLimit(.minutes(1)))
    func tlsWithoutClientCertificateHasNoPeerChain() async throws {
        let (identity, _) = try quicTestIdentity()
        let configurations = [
            TLSConfiguration(identity: identity),
            TLSConfiguration(identity: identity, clientAuthentication: .init(required: false) { _ in true }),
        ]
        for tls in configurations {
            let listener = try await Self.makeListener(tls)
            async let accepted = Self.accept(listener)
            let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port, tls: try Self.client())
            let server = try await accepted
            #expect(server.info.isSecure)
            #expect(server.info.peerCertificateChain == nil)
            await client.close(.normal)
            await server.close(.normal)
            await listener.close()
        }
    }

    /// On macOS `required: false` does not make the server ask for a certificate at all
    /// (Security.framework's `sec_protocol_options_set_peer_authentication_optional` is
    /// unavailable there), so a client's identity is never sent, the verify block never runs
    /// and there is no chain. If this starts failing, a macOS release began requesting
    /// optional client certificates: update the ``TLSConfiguration/ClientAuthentication``
    /// docs.
    @Test(.timeLimit(.minutes(1)))
    func optionalClientAuthenticationRequestsNoCertificateOnMacOS() async throws {
        let (identity, _) = try quicTestIdentity()
        let verified = Mutex(0)
        let tls = TLSConfiguration(identity: identity, clientAuthentication: .init(required: false) { _ in
            verified.withLock { $0 += 1 }
            return true
        })
        let listener = try await Self.makeListener(tls)
        defer { Task { await listener.close() } }
        async let accepted = Self.accept(listener)
        var configuration = try Self.client()
        configuration.identity = try Self.clientIdentity("mtls-client-a")
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port, tls: configuration)
        let server = try await accepted
        #expect(server.info.peerCertificateChain == nil)
        #expect(verified.withLock { $0 } == 0)
        await client.close(.normal)
        await server.close(.normal)
    }

    @Test(.timeLimit(.minutes(1)))
    func cleartextHasNoPeerChain() async throws {
        let listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0))
        try await listener.start()
        defer { Task { await listener.close() } }
        async let accepted = Self.accept(listener)
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port)
        let server = try await accepted
        #expect(!server.info.isSecure)
        #expect(server.info.peerCertificateChain == nil)
        #expect(client.info.peerCertificateChain == nil)
        await client.close(.normal)
        await server.close(.normal)
    }

    // MARK: End of stream (#0118)

    /// Network.framework cannot half-close a TLS connection: a final-message send puts neither
    /// close_notify nor a TCP FIN on the wire, so the peer does not read end of stream. The
    /// server's own side still behaves as half-closed (no more sends; receiving continues),
    /// and `close(.normal)` then ends the connection at once with close_notify. If a macOS
    /// release starts delivering the EOF, the first expectation fails: update
    /// `TCPTransport.supportsHalfClose` and docs/notes/nw-transport.md.
    @Test(.timeLimit(.minutes(1)))
    func endOfStreamOverTLSReachesThePeerOnlyOnClose() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration())
        defer { Task { await listener.close() } }
        async let accepted = Self.accept(listener)
        let client = RawClient(port: listener.port, tls: try Self.client().makeOptions())
        try await client.start()
        let server = try await accepted
        #expect(!server.supportsHalfClose)

        try await server.send(ByteBuffer("response"), endOfStream: true)
        #expect(await client.receive(exactly: 8) == Array("response".utf8))
        await #expect(throws: TransportError.outputShutdown) {
            try await server.send(ByteBuffer("x"), endOfStream: false)
        }

        // The client's next receive stays pending: no EOF after the final-message send.
        let ended = Mutex<ContinuousClock.Instant?>(nil)
        let pending = Task {
            let result = await client.receive()
            ended.withLock { $0 = .now }
            return result
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(ended.withLock { $0 } == nil, "Network.framework now signals TLS end of stream")

        // The client can still send, and the server still receives.
        try await client.send(Array("more".utf8))
        #expect(try await receive(server, exactly: 4).bytes == Array("more".utf8))

        // close(.normal) is the full close: the pending receive ends promptly and cleanly.
        let closing = ContinuousClock.now
        await server.close(.normal)
        let (bytes, isComplete, error) = await pending.value
        #expect(bytes.isEmpty)
        #expect(isComplete && error == nil)
        let elapsed = try #require(ended.withLock { $0 }) - closing
        #expect(elapsed < .seconds(1), "EOF \(elapsed) after close")
        client.cancel()
    }

    /// The same, seen by OpenSSL: after a final-message send `s_client` gets the bytes but
    /// neither close_notify nor a bare FIN (LibreSSL prints `closed` for close_notify and
    /// `read:errno=0` for a FIN without it); `close(.normal)` sends close_notify.
    @Test(.timeLimit(.minutes(1)))
    func opensslSeesCloseNotifyOnlyOnClose() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration())
        defer { Task { await listener.close() } }
        async let accepted = Self.accept(listener)
        // s_client needs a pollable stdin that stays open (it fails with "poll error" on
        // /dev/null): a FIFO opened read-write never reports EOF. `exec` leaves one process,
        // so killing the child leaves nothing behind.
        let fifo = NSTemporaryDirectory() + "sws-sclient-\(getpid())-\(listener.port).fifo"
        unlink(fifo)
        #expect(mkfifo(fifo, 0o600) == 0)
        defer { unlink(fifo) }
        let child = try ChildProcess(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "exec /usr/bin/openssl s_client -connect 127.0.0.1:\(listener.port) -ign_eof -alpn http/1.1 0<>\"$0\"", fifo],
            mergeStandardError: true)
        defer { child.kill() }
        let server = try await accepted

        try await server.send(ByteBuffer("eos-marker\n"), endOfStream: true)
        _ = try await child.waitForLine { $0 == "eos-marker" ? true : nil }
        try await Task.sleep(for: .milliseconds(300))
        let ending: @Sendable (Substring) -> Substring? = {
            $0 == "closed" || $0.hasPrefix("read:errno") ? $0 : nil
        }
        #expect(child.stdout.split(separator: "\n").compactMap(ending).isEmpty,
                "s_client saw the end of stream before close: \(child.stdout.suffix(200))")

        await server.close(.normal)
        let end = try await child.waitForLine(timeout: .seconds(5), ending)
        #expect(end == "closed")
    }

    /// `close(.normal)` over TLS returns at once, delivers every byte already accepted, then
    /// close_notify, even when the peer is not reading yet.
    @Test(.timeLimit(.minutes(1)))
    func normalCloseOverTLSIsImmediateAndKeepsAcceptedBytes() async throws {
        let listener = try await Self.makeListener(try Self.tlsConfiguration())
        defer { Task { await listener.close() } }
        async let accepted = Self.accept(listener)
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port, tls: try Self.client())
        let server = try await accepted

        var chunk = ByteBuffer()
        chunk.append(contentsOf: [UInt8](repeating: 0x5A, count: 64 * 1024))
        for index in 0..<8 { try await server.send(chunk, endOfStream: index == 7) }
        let start = ContinuousClock.now
        await server.close(.normal)
        let elapsed = ContinuousClock.now - start
        #expect(elapsed < .milliseconds(500), "close took \(elapsed)")

        var total = 0
        var buffer = ByteBuffer()
        while true {
            buffer.clear()
            let count = try await client.receive(into: &buffer, maxLength: 64 * 1024)
            if count == 0 { break }
            #expect(buffer.bytes.allSatisfy { $0 == 0x5A })
            total += count
        }
        #expect(total == 8 * 64 * 1024)
        await client.close(.normal)
    }

    // MARK: Helpers

    /// A well-behaved client still completes a handshake and exchanges bytes.
    func expectGoodHandshake(_ listener: TCPListener) async throws {
        async let accepted = Self.accept(listener)
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: listener.port, tls: try Self.client())
        let server = try await accepted
        #expect(server.info.negotiatedALPN == "http/1.1")
        var out = ByteBuffer()
        out.append(contentsOf: [1, 2, 3])
        try await client.send(out, endOfStream: false)
        #expect(try await receive(server, exactly: 3).bytes == [1, 2, 3])
        await client.close(.normal)
        await server.close(.normal)
    }

    func waitFor(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("condition not met within \(timeout)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
