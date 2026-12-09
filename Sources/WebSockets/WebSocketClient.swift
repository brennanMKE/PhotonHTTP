public import HTTPClient
public import HTTPCore
import Synchronization

/// Why a WebSocket client handshake failed (#0180). A refused upgrade (any status but `101`)
/// is ``HTTPClient/HTTPClientError/upgradeRefused(status:)``.
public enum WebSocketClientError: Error, Sendable, Hashable {
    /// The `101` response is not a valid WebSocket handshake answer: a missing
    /// `Upgrade: websocket` or `Connection: upgrade`, a wrong `Sec-WebSocket-Accept`, a
    /// subprotocol that was not offered, or an extension that was not offered.
    case invalidHandshakeResponse(String)
}

extension WebSocket {
    /// Opens a WebSocket to `path` on `endpoint` (TCP, TLS or a Unix socket) and runs a
    /// session with `handler` (#0180). Returns what `handler` returns, once the connection
    /// has closed; rethrows what it throws (after closing with 1011).
    ///
    /// ```swift
    /// let reply = try await WebSocket.connect(to: .unix(path: socketPath), path: "/events") { socket in
    ///     try await socket.send(text: "hello")
    ///     for await message in socket.messages { return message }
    ///     return nil
    /// }
    /// ```
    ///
    /// The session is the server's ``WebSocket`` API in the client role: outgoing frames are
    /// masked, ``messages`` delivers incoming ones, pings are answered and ``ping(_:timeout:)``
    /// and ``WebSocketConfiguration/keepalive`` work the same. When `handler` returns while
    /// the connection is open, the session closes it with 1000 and waits for the server's
    /// Close (up to ``WebSocketConfiguration/closeTimeout``).
    ///
    /// The handshake sends `Upgrade: websocket`, a random `Sec-WebSocket-Key`,
    /// `Sec-WebSocket-Version: 13`, the `subprotocols` offered in order and `headers` (such as
    /// `Origin` or `Authorization`); it requires `101` with the matching
    /// `Sec-WebSocket-Accept`. ``subprotocol`` is the server's choice. permessage-deflate is
    /// not offered (``WebSocketConfiguration/compression`` is ignored here).
    ///
    /// - Parameters:
    ///   - httpConfiguration: the connect timeout and the handshake's response timeout and
    ///     head limits.
    /// - Throws: `TransportError` or ``HTTPClient/HTTPClientError`` (connect, timeouts,
    ///   ``HTTPClient/HTTPClientError/upgradeRefused(status:)``),
    ///   ``WebSocketClientError/invalidHandshakeResponse(_:)``, or the handler's error.
    public static func connect<Result: Sendable>(
        to endpoint: HTTPClientEndpoint,
        path: String = "/",
        headers: HTTPFields = HTTPFields(),
        subprotocols: [String] = [],
        configuration: WebSocketConfiguration = WebSocketConfiguration(),
        httpConfiguration: HTTPClientConfiguration = HTTPClientConfiguration(),
        _ handler: @escaping @Sendable (WebSocket) async throws -> Result
    ) async throws -> Result {
        let key = WebSocketHandshake.makeKey()
        var fields = headers
        for name in [HTTPFieldName.upgrade, .connection, .secWebSocketKey, .secWebSocketVersion,
                     .secWebSocketProtocol, .secWebSocketExtensions] {
            fields.removeAll(name)
        }
        fields.append(.upgrade, "websocket")
        fields.append(.connection, "Upgrade")
        fields.append(.secWebSocketKey, string: key)
        fields.append(.secWebSocketVersion, "13")
        if !subprotocols.isEmpty {
            fields.append(.secWebSocketProtocol, string: subprotocols.joined(separator: ", "))
        }

        let connection = try await HTTPClientConnection.connect(to: endpoint, configuration: httpConfiguration)
        let (head, upgraded) = try await connection.upgrade(HTTPClientRequest(method: .get, path: path, headers: fields))
        let subprotocol: String?
        do {
            subprotocol = try validate(head, key: key, offered: subprotocols)
        } catch {
            await upgraded.close(.protocolError)
            throw error
        }

        var clientConfiguration = configuration
        clientConfiguration.compression = nil
        let result = Mutex<Result?>(nil)
        let failure = await runSession(over: upgraded, subprotocol: subprotocol, configuration: clientConfiguration,
                                       compression: nil, shutdown: nil, isClient: true) { socket in
            let value = try await handler(socket)
            result.withLock { $0 = value }
        }
        if let failure { throw failure }
        guard let value = result.withLock({ $0 }) else { throw CancellationError() }
        return value
    }

    /// Checks the `101` answer (RFC 6455 §4.1, client steps 2–6) and returns the agreed
    /// subprotocol.
    static func validate(_ head: HTTPResponseHead, key: String, offered: [String]) throws(WebSocketClientError) -> String? {
        guard head.headers.containsListElement("websocket", in: .upgrade) else {
            throw .invalidHandshakeResponse("missing Upgrade: websocket")
        }
        guard head.headers.containsListElement("upgrade", in: .connection) else {
            throw .invalidHandshakeResponse("missing Connection: upgrade")
        }
        guard head.headers.count(of: .secWebSocketAccept) == 1,
              head.headers.firstValueString(for: .secWebSocketAccept) == WebSocketHandshake.acceptValue(forKey: key) else {
            throw .invalidHandshakeResponse("wrong Sec-WebSocket-Accept")
        }
        guard !head.headers.contains(.secWebSocketExtensions) else {
            throw .invalidHandshakeResponse("an extension that was not offered")
        }
        guard let chosen = head.headers.firstValueString(for: .secWebSocketProtocol) else { return nil }
        guard head.headers.count(of: .secWebSocketProtocol) == 1, offered.contains(chosen) else {
            throw .invalidHandshakeResponse("a subprotocol that was not offered: \(chosen)")
        }
        return chosen
    }
}
