public import HTTPCore
public import NetworkTransport
import Synchronization

/// An HTTP/1.1 client for one endpoint: TCP, TLS or a Unix-domain socket (#0179). Zero
/// dependencies beyond Photon's own targets; HTTP/1.1 only.
///
/// ```swift
/// let client = HTTPClient(endpoint: .unix(path: socketPath))
/// let response = try await client.send(HTTPClientRequest(path: "/status"))
/// let text = response.body.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
///
/// var headers = HTTPFields()
/// headers.append(.contentType, "application/json")
/// _ = try await client.send(HTTPClientRequest(method: .post, path: "/jobs", headers: headers,
///                                             body: .bytes(ByteBuffer(bytes: json))))
/// await client.close()
/// ```
///
/// Requests may run concurrently; each takes an idle keep-alive connection or opens a new one,
/// and gives it back after a complete exchange (up to
/// ``HTTPClientConfiguration/maxIdleConnections`` are kept). A request that fails on a reused
/// connection before any response byte arrived (the server closed it while it was idle) is
/// sent again once on a new connection, if its method is idempotent and its body is not a
/// stream.
public final class HTTPClient: Sendable {
    public let endpoint: HTTPClientEndpoint
    public let configuration: HTTPClientConfiguration
    private let idle = Mutex<[HTTPClientConnection]>([])
    private let opened = Atomic<Int>(0)

    public init(endpoint: HTTPClientEndpoint, configuration: HTTPClientConfiguration = HTTPClientConfiguration()) {
        self.endpoint = endpoint
        self.configuration = configuration
    }

    /// Connections this client has opened so far (for tests and statistics).
    public var connectionsOpened: Int { opened.load(ordering: .relaxed) }

    /// Opens a new connection to the endpoint, not shared with other requests: for an
    /// ``HTTPClientConnection/upgrade(_:)`` or to pin requests to one socket.
    public func connect() async throws -> HTTPClientConnection {
        let connection = try await HTTPClientConnection.connect(to: endpoint, configuration: configuration)
        opened.add(1, ordering: .relaxed)
        return connection
    }

    /// Sends `request` and returns the response with its whole body (at most
    /// ``HTTPClientConfiguration/maxResponseBodySize`` bytes).
    public func send(_ request: HTTPClientRequest) async throws -> HTTPClientResponse {
        let limit = configuration.maxResponseBodySize
        return try await stream(request) { head, body in
            HTTPClientResponse(status: head.status, headers: head.headers, body: try await body.collect(upTo: limit))
        }
    }

    /// Sends `request` and calls `handle` with the response head and its body, to be read
    /// inside `handle`. A body left unread closes the connection instead of reusing it.
    public func stream<Result>(
        _ request: HTTPClientRequest,
        _ handle: (HTTPResponseHead, HTTPClientResponseBody) async throws -> Result
    ) async throws -> Result {
        if let pooled = await takeIdle() {
            do {
                let result = try await pooled.stream(request, handle)
                await giveBack(pooled)
                return result
            } catch {
                await pooled.close()
                guard !pooled.receivedResponseBytes, Self.mayRetry(request, after: error) else { throw error }
            }
        }
        let connection = try await connect()
        do {
            let result = try await connection.stream(request, handle)
            await giveBack(connection)
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Closes the idle connections. Requests in progress finish; their connections are closed
    /// instead of kept.
    public func close() async {
        let connections = idle.withLock { idle -> [HTTPClientConnection] in
            defer { idle = [] }
            return idle
        }
        for connection in connections { await connection.close() }
    }

    /// Idle connections kept now.
    public var idleConnectionCount: Int { idle.withLock { $0.count } }

    private func takeIdle() async -> HTTPClientConnection? {
        while let connection = idle.withLock({ $0.popLast() }) {
            if connection.isReusable { return connection }
            // Closed by the server while idle.
            await connection.close()
        }
        return nil
    }

    private func giveBack(_ connection: HTTPClientConnection) async {
        guard connection.isReusable else { return await connection.close() }
        let kept = idle.withLock { idle -> Bool in
            guard idle.count < configuration.maxIdleConnections else { return false }
            idle.append(connection)
            return true
        }
        if !kept { await connection.close() }
    }

    /// A stale pooled connection fails with a transport error or an early close; a timeout or
    /// a malformed response is not retried.
    static func mayRetry(_ request: HTTPClientRequest, after error: any Error) -> Bool {
        if case .stream = request.body { return false }
        switch request.method {
        case .get, .head, .options, .put, .delete, .trace: break
        default: return false
        }
        if error is TransportError { return true }
        if let error = error as? HTTPClientError, error == .closedEarly { return true }
        return false
    }
}
