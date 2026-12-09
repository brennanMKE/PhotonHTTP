public import HTTPCore
import NetworkTransport
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// The byte stream under a client connection: a POSIX socket (cleartext TCP to a numeric
/// address, or a Unix socket) or, on Apple platforms, a Network.framework connection (TLS, or
/// a host name to resolve).
enum ClientTransport: ByteStreamTransport {
    case socket(BSDSocketTransport)
    #if canImport(Network)
    case network(TCPTransport)
    #endif

    static func connect(_ endpoint: HTTPClientEndpoint) async throws -> ClientTransport {
        switch endpoint {
        case .tcp(let host, let port):
            let numeric = host == "localhost" ? "127.0.0.1" : host
            if isNumeric(numeric) {
                return .socket(try await BSDSocketTransport.connect(host: numeric, port: port))
            }
            #if canImport(Network)
            return .network(try await TCPTransport.connect(host: host, port: port))
            #else
            throw HTTPClientError.unsupportedEndpoint("host names are not resolved on this platform: \(host)")
            #endif
        #if canImport(Network)
        case .tls(let host, let port, let configuration):
            return .network(try await TCPTransport.connect(host: host, port: port, tls: configuration))
        #endif
        case .unix(let path):
            return .socket(try await BSDSocketTransport.connect(unixPath: path))
        }
    }

    static func isNumeric(_ host: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        return inet_pton(AF_INET, bare, &v4) == 1 || inet_pton(AF_INET6, bare, &v6) == 1
    }

    /// Whether an idle connection can carry another request: nothing unread and not closed by
    /// the peer (a non-blocking peek on sockets; the connection's viability otherwise).
    var isIdleAndOpen: Bool {
        switch self {
        case .socket(let t): t.isIdleAndOpen
        #if canImport(Network)
        case .network(let t): t.isViable
        #endif
        }
    }

    func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int {
        switch self {
        case .socket(let t): try await t.receive(into: &buffer, maxLength: maxLength)
        #if canImport(Network)
        case .network(let t): try await t.receive(into: &buffer, maxLength: maxLength)
        #endif
        }
    }

    func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws {
        switch self {
        case .socket(let t): try await t.send(bytes, endOfStream: endOfStream)
        #if canImport(Network)
        case .network(let t): try await t.send(bytes, endOfStream: endOfStream)
        #endif
        }
    }

    func sendFile(_ region: FileRegion) async throws {
        switch self {
        case .socket(let t): try await t.sendFile(region)
        #if canImport(Network)
        case .network(let t): try await t.sendFile(region)
        #endif
        }
    }

    func close(_ reason: CloseReason) async {
        switch self {
        case .socket(let t): await t.close(reason)
        #if canImport(Network)
        case .network(let t): await t.close(reason)
        #endif
        }
    }

    var info: ConnectionInfo {
        switch self {
        case .socket(let t): t.info
        #if canImport(Network)
        case .network(let t): t.info
        #endif
        }
    }
}

/// Runs `operation`, or throws `error` once `limit` passes first (cancelling the operation,
/// which closes a socket waiting in it). No limit runs it directly.
func withTimeout<T: Sendable>(
    _ limit: Duration?, _ error: HTTPClientError, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    guard let limit else { return try await operation() }
    return try await withThrowingTaskGroup(of: T?.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await SharedTimer.sleep(for: limit)
            return nil
        }
        defer { group.cancelAll() }
        guard let first = try await group.next(), let value = first else { throw error }
        return value
    }
}

/// A connection after `101 Switching Protocols` (#0179, #0180): the bytes the server sent
/// after the response head come first, then the connection's own. Give it to the protocol
/// that takes over, such as a WebSocket session; it owns the connection from then on.
public final class HTTPUpgradedConnection: ByteStreamTransport {
    let transport: ClientTransport
    /// Bytes read past the response head, not yet received.
    let prefix: Mutex<[UInt8]>

    init(transport: ClientTransport, prefix: [UInt8]) {
        self.transport = transport
        self.prefix = Mutex(prefix)
    }

    public var info: ConnectionInfo { transport.info }

    public func receive(into buffer: inout ByteBuffer, maxLength: Int) async throws -> Int {
        precondition(maxLength > 0, "maxLength must be positive")
        let early = prefix.withLock { prefix -> [UInt8]? in
            guard !prefix.isEmpty else { return nil }
            let count = min(maxLength, prefix.count)
            defer { prefix.removeFirst(count) }
            return Array(prefix[0..<count])
        }
        if let early {
            buffer.append(contentsOf: early)
            return early.count
        }
        return try await transport.receive(into: &buffer, maxLength: maxLength)
    }

    public func send(_ bytes: ByteBuffer, endOfStream: Bool) async throws {
        try await transport.send(bytes, endOfStream: endOfStream)
    }

    public func sendFile(_ region: FileRegion) async throws {
        try await transport.sendFile(region)
    }

    public func close(_ reason: CloseReason) async {
        await transport.close(reason)
    }
}
