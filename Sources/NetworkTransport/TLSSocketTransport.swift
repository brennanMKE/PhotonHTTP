#if canImport(COpenSSL) && !canImport(Network)
public import HTTPCore
import COpenSSL
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// The server's ALPN tokens in wire format, at a stable address that every `SSL` of a listener
/// points to (ex_data 0, read by the selection callback in the COpenSSL shim).
final class ALPNWireList: @unchecked Sendable {
    // @unchecked: written once at init, then only read (by OpenSSL, during handshakes).
    let list: UnsafeMutablePointer<photon_alpn_list>
    private let bytes: UnsafeMutablePointer<UInt8>

    init(_ tokens: [String]) {
        var wire: [UInt8] = []
        for token in tokens where !token.isEmpty && token.utf8.count <= 255 {
            wire.append(UInt8(token.utf8.count))
            wire.append(contentsOf: token.utf8)
        }
        bytes = .allocate(capacity: max(wire.count, 1))
        bytes.initialize(from: wire, count: wire.count)
        list = .allocate(capacity: 1)
        list.initialize(to: photon_alpn_list(wire: UnsafePointer(bytes), length: UInt32(wire.count)))
    }

    deinit {
        list.deallocate()
        bytes.deallocate()
    }
}

/// A cleartext TCP listener (``BSDSocketListener``, epoll) whose connections speak TLS over
/// the system OpenSSL: Linux's counterpart of ``TCPListener`` with TLS (M19 #0159).
///
/// Accepting does no TLS work: each ``TLSSocketTransport`` runs its handshake in the
/// connection's own task (``TLSSocketTransport/handshake()``, called by the server before it
/// picks a protocol by ALPN), bounded by ``TLSConfiguration/handshakeTimeout``.
public final class TLSSocketListener: Sendable {
    public let base: BSDSocketListener
    public let tls: TLSConfiguration
    let alpn: ALPNWireList

    public init(configuration: BSDSocketListener.Configuration = .init(), tls: TLSConfiguration) throws {
        try tls.validate()
        self.base = try BSDSocketListener(configuration: configuration)
        self.tls = tls
        self.alpn = ALPNWireList(tls.alpn)
    }

    /// Binds and listens; returns the bound port.
    public func start() async throws -> UInt16 {
        try await base.start()
    }

    public var port: UInt16 { base.port }

    public var connections: Connections { Connections(listener: self) }

    public func close() async {
        await base.close()
    }

    public struct Connections: AsyncSequence, Sendable {
        let listener: TLSSocketListener

        public func makeAsyncIterator() -> Iterator { Iterator(listener: listener) }

        public struct Iterator: AsyncIteratorProtocol {
            let listener: TLSSocketListener

            public mutating func next() async throws -> TLSSocketTransport? {
                guard let connection = try await listener.base.next() else { return nil }
                return TLSSocketTransport(base: connection, tls: listener.tls, alpn: listener.alpn)
            }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> TLSSocketTransport? {
                guard let connection = try await listener.base.next() else { return nil }
                return TLSSocketTransport(base: connection, tls: listener.tls, alpn: listener.alpn)
            }
        }
    }
}

extension TLSSocketListener: TransportListener {
    public func listen() async throws -> TransportAddress {
        try await base.listen()
    }
}

extension TLSSocketListener: LoopAcceptingListener {
    /// The base listener's acceptors, wrapping each connection in TLS (#0206).
    public func loopAcceptors() throws -> [Acceptor] {
        try base.loopAcceptors().map { Acceptor(base: $0, listener: self) }
    }

    public struct Acceptor: LoopAcceptor {
        let base: BSDLoopAcceptor
        let listener: TLSSocketListener

        public var executor: any TaskExecutor { base.executor }

        public func accept() async throws -> TLSSocketTransport? {
            guard let connection = try await base.accept() else { return nil }
            return TLSSocketTransport(base: connection, tls: listener.tls, alpn: listener.alpn)
        }

        public func waitForConnection() async throws -> Bool {
            try await base.waitForConnection()
        }
    }
}

extension TLSSocketListener: PortSharingListener {
    public func setPortSharing(_ enabled: Bool) {
        base.setPortSharing(enabled)
    }

    public func closeAfterPending() async {
        await base.closeAfterPending()
    }
}

/// One OpenSSL `SSL`, freed with its last reference.
final class OpenSSLConnection: @unchecked Sendable {
    // @unchecked: used only under TLSSocketTransport's lock.
    let pointer: OpaquePointer
    /// The client-certificate verifier the `SSL`'s ex_data points to (#0181); released after
    /// the `SSL` is freed.
    let verifier: ClientCertificateVerifier?

    init(_ pointer: OpaquePointer, verifier: ClientCertificateVerifier? = nil) {
        self.pointer = pointer
        self.verifier = verifier
    }

    deinit {
        SSL_free(pointer)
    }
}

/// A TLS connection over a non-blocking socket (M19 #0159).
///
/// OpenSSL reads and writes the socket itself (`SSL_set_fd`); when it needs the socket to be
/// readable or writable it says so (`SSL_ERROR_WANT_READ`/`WANT_WRITE`) and the call waits on
/// the epoll loop like ``BSDSocketTransport`` does. Every OpenSSL call on the connection runs
/// under one lock (an `SSL` is not safe to use from two threads at once) without suspending, so
/// a receive and a send can still wait at the same time.
public final class TLSSocketTransport: HandshakingTransport {
    let base: BSDSocketTransport
    let tls: TLSConfiguration
    let alpn: ALPNWireList

    struct State {
        var connection: OpenSSLConnection?
        var negotiatedALPN: String?
        var version: TLSVersion?
        var peerCertificateChain: [[UInt8]]?
        var inputEnded = false
        var outputShutdown = false
    }

    private let state = Mutex(State())

    init(base: BSDSocketTransport, tls: TLSConfiguration, alpn: ALPNWireList) {
        self.base = base
        self.tls = tls
        self.alpn = alpn
    }

    /// The event loop that owns the socket (#0173, #0192): the server runs the connection's
    /// task there, so the handshake and every record resume on that loop's thread.
    public var preferredTaskExecutor: (any TaskExecutor)? { base.preferredTaskExecutor }

    public var info: ConnectionInfo {
        let (alpn, version, chain) = state.withLock { ($0.negotiatedALPN, $0.version, $0.peerCertificateChain) }
        var info = base.info
        info.isSecure = true
        info.negotiatedALPN = alpn
        info.tlsVersion = version
        info.peerCertificateChain = chain
        return info
    }

    // MARK: OpenSSL calls

    enum Step {
        case done(Int)
        case wantRead
        case wantWrite
        case endOfStream
        case failed(TransportError)
    }

    /// Runs one OpenSSL call (`body` returns its result and the byte count) on the socket and
    /// classifies the outcome.
    private func call(_ body: (OpaquePointer) -> (Int32, Int)) -> Step {
        guard base.core.acquire() != nil else { return .failed(.closed) }
        defer { base.core.release() }
        return state.withLock { state -> Step in
            guard let connection = state.connection else { return .failed(.closed) }
            ERR_clear_error()
            errno = 0
            let (result, count) = body(connection.pointer)
            if result == 1 { return .done(count) }
            let code = SSL_get_error(connection.pointer, result)
            switch code {
            case SSL_ERROR_WANT_READ: return .wantRead
            case SSL_ERROR_WANT_WRITE: return .wantWrite
            case SSL_ERROR_ZERO_RETURN: return .endOfStream
            case SSL_ERROR_SYSCALL:
                let error = errno
                ERR_clear_error()
                if error == 0 { return .endOfStream }
                if error == ECONNRESET || error == EPIPE { return .failed(.connectionReset) }
                return .failed(TransportError(errno: error))
            default:
                ERR_clear_error()
                return .failed(.failed(code: -Int32(code)))
            }
        }
    }

    private func wait(_ direction: SocketCore.Direction) async throws {
        switch await base.core.wait(direction) {
        case .ready: return
        case .cancelled: throw CancellationError()
        case .closed: throw TransportError.closed
        }
    }

    /// OpenSSL asked for the other direction than the one this call waits on (a TLS 1.3 key
    /// update or session ticket in the middle of a read): retry shortly rather than share the
    /// other direction's single wait slot.
    private func pause() async throws {
        try await Task.sleep(for: .milliseconds(1))
    }

    // MARK: Handshake

    public func handshake() async throws {
        let timeout = tls.handshakeTimeout
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await self.runHandshake() }
            group.addTask {
                try await LoopTimer.sleep(for: timeout)   // #0169, #0187
                throw TransportError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private func runHandshake() async throws {
        let identity = tls.identityStore.identity
        let clientAuthentication = tls.clientAuthentication
        let created = state.withLock { state -> Bool in
            guard state.connection == nil else { return true }
            guard let fd = base.core.acquire() else { return false }
            defer { base.core.release() }
            guard let ssl = SSL_new(identity.context.pointer) else { return false }
            let verifier = clientAuthentication.map { ClientCertificateVerifier($0.verify) }
            let connection = OpenSSLConnection(ssl, verifier: verifier)
            guard SSL_set_fd(ssl, fd) == 1 else { return false }
            if let clientAuthentication, let verifier {
                // Mutual TLS (#0181): ask for a certificate; the context's certificate callback
                // hands it to `verifier` instead of checking it against a CA.
                guard SSL_set_ex_data(ssl, ClientCertificateVerifier.index, Unmanaged.passUnretained(verifier).toOpaque()) == 1 else {
                    return false
                }
                let mode = SSL_VERIFY_PEER | (clientAuthentication.required ? SSL_VERIFY_FAIL_IF_NO_PEER_CERT : 0)
                SSL_set_verify(ssl, Int32(mode), nil)
            }
            SSL_set_accept_state(ssl)
            _ = photon_ssl_set_min_version(ssl, Int32(tls.minimumVersion.rawValue))
            if let maximum = tls.maximumVersion { _ = photon_ssl_set_max_version(ssl, Int32(maximum.rawValue)) }
            _ = photon_ssl_set_alpn_list(ssl, alpn.list)
            state.connection = connection
            return true
        }
        guard created else { throw TransportError.closed }
        while true {
            switch call({ ssl in (SSL_do_handshake(ssl), 0) }) {
            case .done:
                state.withLock { state in
                    guard let ssl = state.connection?.pointer else { return }
                    var data: UnsafePointer<UInt8>?
                    var length: UInt32 = 0
                    SSL_get0_alpn_selected(ssl, &data, &length)
                    if let data, length > 0 {
                        state.negotiatedALPN = String(decoding: UnsafeBufferPointer(start: data, count: Int(length)), as: UTF8.self)
                    }
                    state.version = TLSVersion(rawValue: UInt16(truncatingIfNeeded: SSL_version(ssl)))
                    if state.connection?.verifier != nil {
                        state.peerCertificateChain = peerCertificateChain(of: ssl)
                    }
                }
                return
            case .wantRead: try await wait(.read)
            case .wantWrite: try await wait(.write)
            case .endOfStream: throw TransportError.connectionReset
            case .failed(let error): throw error
            }
        }
    }

    // MARK: ByteStreamTransport

    public func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int {
        precondition(maxLength > 0, "maxLength must be positive")
        if state.withLock({ $0.inputEnded }) { return 0 }
        while true {
            let step: Step = buffer.withUnsafeMutableWritableBytes(minimumWritableBytes: maxLength) { tail in
                call { ssl in
                    var count = 0
                    let result = SSL_read_ex(ssl, tail.baseAddress, maxLength, &count)
                    return (result, count)
                }
            }
            switch step {
            case .done(let count):
                buffer.commitWritten(count)
                return count
            case .endOfStream:
                state.withLock { $0.inputEnded = true }
                return 0
            case .wantRead: try await wait(.read)
            case .wantWrite: try await pause()
            case .failed(let error): throw error
            }
        }
    }

    public func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws {
        try state.withLock { state throws(TransportError) in
            if state.outputShutdown { throw .outputShutdown }
            if endOfStream { state.outputShutdown = true }
        }
        let total = bytes.readableBytes
        var offset = 0
        while offset < total {
            let step: Step = bytes.withUnsafeReadableBytes { raw in
                call { ssl in
                    var count = 0
                    let result = SSL_write_ex(ssl, raw.baseAddress! + offset, total - offset, &count)
                    return (result, count)
                }
            }
            switch step {
            case .done(let count): offset += count
            case .wantWrite: try await wait(.write)
            case .wantRead: try await pause()
            case .endOfStream: throw TransportError.connectionReset
            case .failed(let error): throw error
            }
        }
        if endOfStream {
            try await shutdownTLS()
            try await base.send(ByteBuffer(), endOfStream: true)
        }
    }

    /// Sends `close_notify`; does not wait for the peer's.
    private func shutdownTLS() async throws {
        while true {
            switch call({ ssl in
                let result = SSL_shutdown(ssl)
                return (result >= 0 ? 1 : result, 0)   // 0: sent, peer's not yet received
            }) {
            case .done, .endOfStream: return
            case .wantWrite: try await wait(.write)
            case .wantRead: return
            case .failed(let error): throw error
            }
        }
    }

    public var isIdleAndOpen: Bool {
        base.isIdleAndOpen
    }

    public func close(_ reason: CloseReason) async {
        if !reason.isAbortive {
            // Best effort, without waiting: a peer that cannot take the alert gets the FIN.
            _ = call { ssl in (SSL_shutdown(ssl) >= 0 ? 1 : 0, 0) }
        }
        await base.close(reason)
    }
}
#endif
