import HTTPWire
import HTTP1Wire

/// One connection's state and buffers, reused for one connection after another.
struct MCUSlot {
    enum Phase {
        case free
        /// Waiting for, or in the middle of, a request head.
        case reading
        /// Sending ``output`` and then ``body``.
        case sending
        /// The last response is sent; discarding input until the client closes.
        case lingering
    }

    private(set) var phase = Phase.free
    private(set) var socket = MCUSocket(rawValue: -1)
    private(set) var deadline: UInt64 = 0
    /// When the connection opened or finished its last response.
    private(set) var idleSince: UInt64 = 0

    private var parser: HTTP1Parser
    private var connection = HTTP1Connection()
    private var input: ByteBuffer
    private let inputCapacity: Int
    private var headStarted = false

    private var output = ByteBuffer()
    private var body = MCUResponse.Body.empty
    private var bodyOffset = 0

    init(_ configuration: MCUServerConfiguration) {
        // The request line's limit is one byte less than the head's, so that a URL that is too
        // long is reached first and gets 414, not 431.
        parser = HTTP1Parser(
            limits: HTTP1ParserLimits(maxRequestLineLength: configuration.maxHeadBytes - 1,
                                      maxHeaderCount: configuration.maxHeaderCount,
                                      maxHeadBytes: configuration.maxHeadBytes),
            fieldCapacity: configuration.maxHeaderCount)
        // One byte more than the limit, so that the parser rejects a head that fills the buffer.
        inputCapacity = configuration.maxHeadBytes + 1
        input = ByteBuffer(capacity: inputCapacity)
    }

    /// True when bytes after the last request are buffered and not parsed yet: the socket may
    /// never become readable again, so the server must not wait for it.
    var hasBufferedRequest: Bool { phase == .reading && !headStarted && !input.isEmpty }

    func isEvictable(now: UInt64, grace: UInt64) -> Bool {
        switch phase {
        case .free, .sending: false
        case .lingering: true
        case .reading: input.isEmpty && (connection.requestCount > 0 || now - idleSince >= grace)
        }
    }

    mutating func open(_ socket: MCUSocket, _ configuration: MCUServerConfiguration, now: UInt64) {
        self.socket = socket
        connection = HTTP1Connection()
        parser.reset()
        input.clear()
        headStarted = false
        phase = .reading
        idleSince = now
        deadline = now + configuration.idleTimeoutMilliseconds
    }

    mutating func close<Network: MCUNetwork & ~Copyable>(_ network: inout Network) {
        network.close(socket)
        phase = .free
        output.clear()
        body = .empty
    }

    /// Does what it can without blocking, up to one response.
    mutating func advance<Network: MCUNetwork & ~Copyable>(
        _ network: inout Network, _ configuration: MCUServerConfiguration,
        _ handler: MCUServer<Network>.Handler, now: UInt64
    ) {
        switch phase {
        case .free:
            return
        case .reading:
            read(&network, configuration, handler, now: now)
            if phase == .sending { flush(&network, configuration, now: now) }
        case .sending:
            flush(&network, configuration, now: now)
        case .lingering:
            discardInput(&network)
        }
        if phase != .free && now >= deadline { close(&network) }
    }

    // MARK: Reading

    private mutating func read<Network: MCUNetwork & ~Copyable>(
        _ network: inout Network, _ configuration: MCUServerConfiguration,
        _ handler: MCUServer<Network>.Handler, now: UInt64
    ) {
        if !hasBufferedRequest {
            switch receive(&network) {
            case .bytes(let count): input.commitWritten(count)
            case .wouldBlock: return
            case .endOfStream:
                _ = connection.handle(.endOfStream)
                return close(&network)
            case .failed:
                _ = connection.handle(.receiveFailed)
                return close(&network)
            }
        }
        switch parser.parseHead(&input) {
        case .needMoreBytes:
            _ = connection.handle(.needMoreBytes(headStarted: true))
            if !headStarted {
                headStarted = true
                deadline = now + configuration.headTimeoutMilliseconds
            }
        case .error(let error):
            perform(connection.handle(.parseError(error)), configuration, now: now)
        case .complete:
            headStarted = false
            let request = MCURequest(head: parser.head, fields: parser.fields, buffer: input)
            let summary = HTTP1Connection.RequestSummary(head: parser.head, fields: request)
            let action = connection.handle(.head(summary))
            guard case .callHandler = action else { return perform(action, configuration, now: now) }
            respond(handler(request), to: summary, configuration, now: now)
        }
    }

    private mutating func receive<Network: MCUNetwork & ~Copyable>(_ network: inout Network) -> MCUReceiveResult {
        let socket = socket
        return input.withUnsafeMutableWritableBytes(minimumWritableBytes: 1) { network.receive(socket, into: $0) }
    }

    /// Moves bytes after the last request to the front, so the next head has the whole buffer.
    private mutating func compactInput() {
        if input.discardReadBytes() || input.readerIndex == 0 { return }
        var compacted = ByteBuffer(capacity: inputCapacity)
        compacted.append(input)
        input = compacted
    }

    // MARK: Responding

    private mutating func respond(_ response: MCUResponse, to summary: HTTP1Connection.RequestSummary,
                                  _ configuration: MCUServerConfiguration, now: UInt64) {
        guard response.status.code >= 200,
              HTTPFieldValidation.validationError(status: response.status, headers: response.headers) == nil else {
            return perform(connection.handle(.handlerFailed), configuration, now: now)
        }
        if summary.hasBody { _ = connection.handle(.bodyUnread(drainable: false)) }
        if response.headers.containsListElement("close", in: .connection) { _ = connection.handle(.closeRequested) }
        guard case .writeResponse(let context) = connection.handle(.response(.delimited)) else { return }
        write(response, context, configuration, now: now)
    }

    /// Performs an action that ends in an error response; the others are handled where they arise.
    private mutating func perform(_ action: HTTP1Connection.Action, _ configuration: MCUServerConfiguration, now: UInt64) {
        guard case .writeError(let status, let context) = action else { return }
        write(MCUResponse(status: status), context, configuration, now: now)
    }

    private mutating func write(_ response: MCUResponse, _ context: HTTP1ResponseContext,
                                _ configuration: MCUServerConfiguration, now: UInt64) {
        output.clear()
        response.status.appendHTTP1StatusLine(to: &output)
        for i in 0..<response.headers.count {
            switch response.headers[i].name {
            case .contentLength, .transferEncoding, .connection: continue
            default: break
            }
            response.headers.withName(at: i) { output.append(contentsOf: $0) }
            output.append(": ")
            response.headers.withValue(at: i) { output.append(contentsOf: $0) }
            output.append("\r\n")
        }
        if !response.status.forbidsContent {
            output.append("content-length: ")
            output.append(decimal: response.body.count)
            output.append("\r\n")
        }
        output.append(context.persistence == .close ? "connection: close\r\n\r\n" : "connection: keep-alive\r\n\r\n")
        body = context.isHead || response.status.forbidsContent ? .empty : response.body
        bodyOffset = 0
        phase = .sending
        deadline = now + configuration.sendTimeoutMilliseconds
    }

    // MARK: Sending

    private mutating func flush<Network: MCUNetwork & ~Copyable>(
        _ network: inout Network, _ configuration: MCUServerConfiguration, now: UInt64
    ) {
        while !output.isEmpty || bodyOffset < body.count {
            switch sendNext(&network) {
            case .sent(let count):
                if output.isEmpty { bodyOffset += count } else { output.moveReaderIndex(forwardBy: count) }
                deadline = now + configuration.sendTimeoutMilliseconds
            case .wouldBlock:
                return
            case .failed:
                _ = connection.handle(.sendFailed)
                return close(&network)
            }
        }
        output.clear()
        body = .empty
        bodyOffset = 0
        idleSince = now
        if case .close = connection.handle(.responseWritten) {
            network.shutdownSending(socket)
            phase = .lingering
            deadline = now + configuration.lingerTimeoutMilliseconds
        } else {
            compactInput()
            phase = .reading
            deadline = now + configuration.idleTimeoutMilliseconds
        }
    }

    private func sendNext<Network: MCUNetwork & ~Copyable>(_ network: inout Network) -> MCUSendResult {
        if !output.isEmpty { return output.withUnsafeReadableBytes { network.send(socket, $0) } }
        switch body {
        case .empty:
            return .failed   // not reached: an empty body has nothing to send
        case .literal(let text):
            return text.withUTF8Buffer {
                network.send(socket, UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer($0)[bodyOffset...]))
            }
        case .bytes(let buffer):
            return buffer.withUnsafeReadableBytes {
                network.send(socket, UnsafeRawBufferPointer(rebasing: $0[bodyOffset...]))
            }
        }
    }

    // MARK: Lingering

    private mutating func discardInput<Network: MCUNetwork & ~Copyable>(_ network: inout Network) {
        input.clear()
        switch receive(&network) {
        case .bytes, .wouldBlock: return
        case .endOfStream, .failed: close(&network)
        }
    }
}
