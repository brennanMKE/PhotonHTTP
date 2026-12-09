public import HTTPCore
import HTTP1
public import NetworkTransport
import Synchronization

/// One HTTP/1.1 client connection over TCP, TLS or a Unix socket (#0179). Requests on it run
/// one at a time; after a complete exchange the connection is kept alive for the next one
/// unless either side asked to close.
///
/// ```swift
/// let connection = try await HTTPClientConnection.connect(to: .unix(path: socketPath))
/// let response = try await connection.send(HTTPClientRequest(path: "/status"))
/// print(response.status.code, response.body.readableBytes)
/// await connection.close()
/// ```
///
/// ``HTTPClient`` keeps such connections for reuse; use a connection directly to control
/// exactly which socket a request goes out on, or to ``upgrade(_:)`` it.
///
/// A response body is read either whole (``send(_:)``) or streamed inside
/// ``stream(_:_:)``. A body left unread when that closure returns makes the connection
/// unusable (``HTTPClientError/connectionNotReusable``), and it is closed.
public final class HTTPClientConnection: @unchecked Sendable {
    // Mutable state below is used by one exchange at a time (`busy`), on the calling task or a
    // child task it awaits.
    let transport: ClientTransport
    public let endpoint: HTTPClientEndpoint
    public let configuration: HTTPClientConfiguration
    private let busy = Atomic<Bool>(false)
    private let state = Mutex(Shared())

    struct Shared {
        /// Can carry another request.
        var reusable = true
        /// Handed over by ``upgrade(_:)`` or closed.
        var detached = false
    }

    /// Received bytes not yet consumed.
    var pending: [UInt8] = []
    var eof = false
    private var readBuffer = ByteBuffer()
    private var writeBuffer = ByteBuffer()
    /// The response body being read.
    var body = BodyState.done
    /// A response byte arrived in the current exchange (so a retry would not be safe).
    var receivedResponseBytes = false

    enum BodyState {
        case length(Int)
        case chunked(ChunkedDecoder)
        case close
        case done
    }

    init(transport: ClientTransport, endpoint: HTTPClientEndpoint, configuration: HTTPClientConfiguration) {
        self.transport = transport
        self.endpoint = endpoint
        self.configuration = configuration
    }

    /// Connects to `endpoint` within ``HTTPClientConfiguration/connectTimeout``.
    public static func connect(
        to endpoint: HTTPClientEndpoint,
        configuration: HTTPClientConfiguration = HTTPClientConfiguration()
    ) async throws -> HTTPClientConnection {
        let transport = try await withTimeout(configuration.connectTimeout, .connectTimeout) {
            try await ClientTransport.connect(endpoint)
        }
        return HTTPClientConnection(transport: transport, endpoint: endpoint, configuration: configuration)
    }

    /// The connection's addresses and security properties; for a Unix socket,
    /// `peerCredentials` are the server process's.
    public var info: ConnectionInfo { transport.info }

    /// Whether the connection can carry another request now: the last exchange finished
    /// cleanly, nobody asked to close, and the peer has not closed it while idle.
    public var isReusable: Bool {
        guard state.withLock({ $0.reusable && !$0.detached }), !busy.load(ordering: .acquiring) else { return false }
        return pending.isEmpty && !eof && transport.isIdleAndOpen
    }

    /// Closes the connection. Idempotent; does nothing after ``upgrade(_:)``.
    public func close() async {
        let detached = state.withLock { state -> Bool in
            defer { state.detached = true; state.reusable = false }
            return state.detached
        }
        if !detached { await transport.close(.normal) }
    }

    // MARK: Requests

    /// Sends `request` and returns the response with its whole body (at most
    /// ``HTTPClientConfiguration/maxResponseBodySize`` bytes).
    public func send(_ request: HTTPClientRequest) async throws -> HTTPClientResponse {
        let limit = configuration.maxResponseBodySize
        return try await stream(request) { head, body in
            var collected = ByteBuffer()
            for try await chunk in body {
                guard collected.readableBytes + chunk.readableBytes <= limit else { throw HTTPClientError.responseTooLarge }
                collected.append(chunk)
            }
            return HTTPClientResponse(status: head.status, headers: head.headers, body: collected)
        }
    }

    /// Sends `request` and calls `handle` with the response head and its body, to be read
    /// inside `handle`. Returns what `handle` returns. Interim `1xx` responses are skipped.
    public func stream<Result>(
        _ request: HTTPClientRequest,
        _ handle: (HTTPResponseHead, HTTPClientResponseBody) async throws -> Result
    ) async throws -> Result {
        try begin()
        defer { end() }
        let head: HTTPResponseHead
        do {
            head = try await sendAndReadHead(request, upgrading: false)
        } catch {
            await fail()
            throw error
        }
        let closeAfter = head.closeAfter || Self.asksToClose(request)
        let result: Result
        do {
            result = try await handle(head, HTTPClientResponseBody(connection: self))
        } catch {
            await fail()
            throw error
        }
        if case .done = body, !closeAfter, head.status.code != 101 {
            return result
        }
        await fail()
        return result
    }

    /// Sends an upgrade request (with `Connection: upgrade` and `Upgrade` in its headers) and,
    /// when the server answers `101 Switching Protocols`, returns the response head and the
    /// connection, now carrying the new protocol. This connection object is then spent.
    ///
    /// - Throws: ``HTTPClientError/upgradeRefused(status:)`` for any other final status (the
    ///   connection is closed).
    public func upgrade(_ request: HTTPClientRequest) async throws -> (HTTPResponseHead, HTTPUpgradedConnection) {
        try begin()
        defer { end() }
        let head: HTTPResponseHead
        do {
            head = try await sendAndReadHead(request, upgrading: true)
        } catch {
            await fail()
            throw error
        }
        guard head.status.code == 101 else {
            await fail()
            throw HTTPClientError.upgradeRefused(status: head.status)
        }
        state.withLock { $0.detached = true; $0.reusable = false }
        let upgraded = HTTPUpgradedConnection(transport: transport, prefix: pending)
        pending = []
        return (head, upgraded)
    }

    private func begin() throws(HTTPClientError) {
        guard busy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            throw .connectionBusy
        }
        guard state.withLock({ $0.reusable && !$0.detached }) else {
            busy.store(false, ordering: .releasing)
            throw .connectionNotReusable
        }
        receivedResponseBytes = false
    }

    private func end() {
        busy.store(false, ordering: .releasing)
    }

    /// The connection cannot carry another request: close it.
    private func fail() async {
        let close = state.withLock { state -> Bool in
            state.reusable = false
            defer { state.detached = true }
            return !state.detached
        }
        body = .done
        if close { await transport.close(.normal) }
    }

    static func asksToClose(_ request: HTTPClientRequest) -> Bool {
        request.headers.containsListElement("close", in: .connection)
    }

    /// Writes the request, then reads up to the final response head, within the response
    /// timeout.
    private func sendAndReadHead(_ request: HTTPClientRequest, upgrading: Bool) async throws -> HTTPResponseHead {
        try await withTimeout(configuration.responseTimeout, .responseTimeout) { [self] in
            try await writeRequest(request)
            return try await readHead(method: request.method, upgrading: upgrading)
        }
    }

    // MARK: Writing

    private func writeRequest(_ request: HTTPClientRequest) async throws {
        var head = writeBuffer
        writeBuffer = ByteBuffer()
        head.clear()
        let framing: HTTPResponseFraming
        switch request.body {
        case .empty:
            let expectsBody = request.method == .post || request.method == .put || request.method == .patch
            framing = expectsBody ? .length(0) : .none
        case .bytes(let bytes):
            framing = .length(bytes.readableBytes)
        case .stream(let length, _):
            framing = length.map { .length($0) } ?? .chunked
        }
        writeHead(request, framing: framing, into: &head)
        switch request.body {
        case .bytes(let bytes) where bytes.readableBytes <= 16 * 1024:
            head.append(bytes)
            try await transport.send(head, endOfStream: false)
        case .bytes(let bytes):
            try await transport.send(head, endOfStream: false)
            try await transport.send(bytes, endOfStream: false)
        case .empty:
            try await transport.send(head, endOfStream: false)
        case .stream(let length, let writer):
            try await transport.send(head, endOfStream: false)
            let bodyWriter = RequestBodyWriter(transport: transport, chunked: length == nil)
            try await writer(bodyWriter)
            if let length {
                guard bodyWriter.written == length else { throw HTTPClientError.requestBodyLengthMismatch }
            } else {
                try await transport.send(ByteBuffer("0\r\n\r\n"), endOfStream: false)
            }
        }
        if head.capacity <= 64 * 1024 { writeBuffer = head }
    }

    /// The request line, `Host` unless the request has one, the request's fields (without
    /// framing fields) and the body framing.
    private func writeHead(_ request: HTTPClientRequest, framing: HTTPResponseFraming, into buffer: inout ByteBuffer) {
        request.method.append(to: &buffer)
        buffer.append(UInt8(ascii: " "))
        buffer.append(contentsOf: request.path.utf8)
        buffer.append(" HTTP/1.1\r\n")
        if !request.headers.contains(.host) {
            buffer.append("host: ")
            buffer.append(contentsOf: endpoint.defaultAuthority.utf8)
            buffer.append("\r\n")
        }
        request.headers.withFieldStorage { index, arena in
            let names = index.names
            let nameViews = index.nameViews
            let valueViews = index.valueViews
            for i in 0..<index.count {
                let name = names[i]
                switch name {
                case .contentLength, .transferEncoding: continue
                case .unknown: buffer.append(nameViews[i], from: arena)
                default: buffer.append(name.canonicalName)
                }
                buffer.append(": ")
                buffer.append(valueViews[i], from: arena)
                buffer.append("\r\n")
            }
        }
        switch framing {
        case .length(let n):
            buffer.append("content-length: ")
            buffer.append(decimal: n)
            buffer.append("\r\n")
        case .chunked:
            buffer.append("transfer-encoding: chunked\r\n")
        case .none, .close:
            break
        }
        buffer.append("\r\n")
    }

    // MARK: Reading

    /// Reads more bytes into `pending`. Returns false at end of stream.
    func fill() async throws -> Bool {
        if eof { return false }
        var buffer = readBuffer
        readBuffer = ByteBuffer()
        buffer.clear()
        _ = try await transport.receive(into: &buffer, maxLength: 16 * 1024)
        defer { readBuffer = buffer }
        if buffer.readableBytes == 0 { eof = true; return false }
        receivedResponseBytes = true
        buffer.withUnsafeReadableBytes { pending.append(contentsOf: $0) }
        return true
    }

    /// `fill()` within the read timeout.
    private func fillWithReadTimeout() async throws -> Bool {
        guard configuration.readTimeout != nil else { return try await fill() }
        return try await withTimeout(configuration.readTimeout, .readTimeout) { [self] in try await fill() }
    }

    private func readHead(method: HTTPMethod, upgrading: Bool) async throws -> HTTPResponseHead {
        let parser = HTTPResponseHeadParser(maxHeadBytes: configuration.maxResponseHeadSize,
                                            maxFields: configuration.maxResponseHeaderFields)
        while true {
            if let (head, used) = try parser.parseHead(pending, requestMethod: method) {
                pending.removeFirst(used)
                // Skip interim responses (100 Continue, 103 Early Hints); 101 is final.
                if (100..<200).contains(head.status.code) && head.status.code != 101 { continue }
                switch head.framing {
                case .none: body = .done
                case .length(let n): body = .length(n)
                case .chunked: body = .chunked(ChunkedDecoder())
                case .close: body = .close
                }
                if head.status.code == 101 { body = .done }
                return head
            }
            guard try await fill() else { throw HTTPClientError.closedEarly }
        }
    }

    /// The next piece of the response body, or nil at its end.
    func nextBodyChunk() async throws -> ByteBuffer? {
        do {
            while true {
                switch body {
                case .done:
                    return nil
                case .length(let remaining):
                    if pending.isEmpty {
                        guard try await fillWithReadTimeout() else { throw HTTPClientError.closedEarly }
                    }
                    let take = min(remaining, pending.count)
                    let out = ByteBuffer(bytes: pending[0..<take])
                    pending.removeFirst(take)
                    body = remaining - take == 0 ? .done : .length(remaining - take)
                    return out
                case .close:
                    if pending.isEmpty {
                        guard try await fillWithReadTimeout() else { body = .done; return nil }
                    }
                    let out = ByteBuffer(bytes: pending)
                    pending.removeAll(keepingCapacity: true)
                    return out
                case .chunked(var decoder):
                    if pending.isEmpty {
                        guard try await fillWithReadTimeout() else { throw HTTPClientError.closedEarly }
                    }
                    let step = pending.withUnsafeBufferPointer { decoder.decode($0.span) }
                    body = .chunked(decoder)
                    switch step.kind {
                    case .data:
                        let out = ByteBuffer(bytes: pending[step.range])
                        pending.removeFirst(step.consumed)
                        if out.readableBytes > 0 { return out }
                    case .needMoreBytes:
                        pending.removeFirst(step.consumed)
                        guard try await fillWithReadTimeout() else { throw HTTPClientError.closedEarly }
                    case .end:
                        pending.removeFirst(step.consumed)
                        body = .done
                    case .error(let e):
                        throw HTTPClientError.malformedResponse("chunked: \(e)")
                    }
                }
            }
        } catch {
            body = .done
            state.withLock { $0.reusable = false }
            throw error
        }
    }
}

/// A response body, read inside ``HTTPClientConnection/stream(_:_:)`` (or
/// ``HTTPClient/stream(_:_:)``): an `AsyncSequence` of byte chunks, in order. Iterate it once.
public struct HTTPClientResponseBody: AsyncSequence, Sendable {
    public typealias Element = ByteBuffer
    public typealias Failure = any Error
    let connection: HTTPClientConnection

    public func makeAsyncIterator() -> Iterator { Iterator(connection: connection) }

    public struct Iterator: AsyncIteratorProtocol {
        let connection: HTTPClientConnection

        public mutating func next() async throws -> ByteBuffer? {
            try await connection.nextBodyChunk()
        }
    }

    /// Reads the rest of the body, up to `limit` bytes (``HTTPClientError/responseTooLarge``
    /// beyond).
    public func collect(upTo limit: Int) async throws -> ByteBuffer {
        var collected = ByteBuffer()
        for try await chunk in self {
            guard collected.readableBytes + chunk.readableBytes <= limit else { throw HTTPClientError.responseTooLarge }
            collected.append(chunk)
        }
        return collected
    }
}

/// Writes a streamed request body: chunk-framed without a known length.
final class RequestBodyWriter: HTTPBodyWriter, @unchecked Sendable {
    let transport: ClientTransport
    let chunked: Bool
    /// Body bytes written (only from the request's own task).
    var written = 0
    private var frame = ByteBuffer()

    init(transport: ClientTransport, chunked: Bool) {
        self.transport = transport
        self.chunked = chunked
    }

    func write(_ bytes: ByteBuffer) async throws {
        let count = bytes.readableBytes
        guard count > 0 else { return }
        written += count
        guard chunked else { return try await transport.send(bytes, endOfStream: false) }
        frame.clear()
        frame.append(hex: UInt64(count))
        frame.append("\r\n")
        frame.append(bytes)
        frame.append("\r\n")
        try await transport.send(frame, endOfStream: false)
    }
}
