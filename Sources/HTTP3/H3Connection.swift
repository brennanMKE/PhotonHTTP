import HeaderCompression

/// Settings for one HTTP/3 connection. Defaults are listed next to the HTTP/2 limits in
/// `docs/HTTP2.md` ("HTTP/3 default limits").
public struct H3Configuration: Sendable, Hashable {
    /// The largest decoded request field section accepted (name + value + 32 per field,
    /// RFC 9114 §4.2.2), advertised as `SETTINGS_MAX_FIELD_SECTION_SIZE`. A larger request
    /// head is answered with `431` when its pseudo-header fields make a valid request, and
    /// reset with `H3_MESSAGE_ERROR` otherwise.
    public var maxFieldSectionSize: Int
    /// The largest encoded HEADERS frame payload accepted (the only frame we buffer whole);
    /// larger is the connection error `H3_EXCESSIVE_LOAD`.
    public var maxEncodedFieldSectionLength: Int
    /// Advertise `SETTINGS_ENABLE_CONNECT_PROTOCOL = 1` (RFC 9220), for WebSockets over HTTP/3
    /// (#0111). Off by default.
    public var enableConnectProtocol: Bool
    /// Most bytes asked for per stream receive.
    public var receiveSize: Int
    /// Request body chunks buffered between the stream reader and the handler. The reader stops
    /// reading the QUIC stream (backpressure) while this many chunks wait.
    public var bodyQueueCapacity: Int
    /// The most request streams served at once. The peer's QUIC stream credit (MAX_STREAMS) is
    /// raised to this at the start and again, in batches, as request streams finish (once half
    /// of it is used, back to this many above the finished streams, #0213), when the
    /// transport is `StreamCreditGranting`; a stream beyond it anyway (the transport granted
    /// more) is reset with `H3_REQUEST_REJECTED`.
    public var maxConcurrentRequestStreams: Int
    /// The largest request body accepted: a larger `content-length` is answered `413` before the
    /// handler runs, and a body without one that grows past it fails the handler's read with
    /// `HTTPRequestBodyError.tooLarge`, answered `413`.
    public var maxRequestBodySize: Int
    /// The most request body bytes read and discarded after the response is complete (the
    /// handler left the body unread). Past it, or past ``H3Timeouts/unreadBody``, the server
    /// sends STOP_SENDING `H3_NO_ERROR`.
    public var maxUnreadBodySize: Int
    /// Header, idle, body, unread-body, send and drain limits.
    public var timeouts: H3Timeouts
    /// Rapid reset, stream, frame and QPACK floods, slow readers and idle connections (#0104).
    public var abuseLimits: H3AbuseLimits
    /// The QPACK dynamic table capacity we let the peer's encoder use, advertised as
    /// `SETTINGS_QPACK_MAX_TABLE_CAPACITY` (RFC 9204 §5, #0106). 0 (the default) keeps request
    /// decoding static-table only, with no state shared between request streams; a non-zero
    /// value makes the connection keep a dynamic table for the peer's encoder stream.
    public var qpackMaxTableCapacity: Int
    /// The most request streams that may wait for QPACK inserts at once, advertised as
    /// `SETTINGS_QPACK_BLOCKED_STREAMS`; one more is `QPACK_DECOMPRESSION_FAILED`. Only
    /// meaningful with a non-zero ``qpackMaxTableCapacity``. Default 0.
    public var qpackBlockedStreams: Int

    public static let defaultMaxConcurrentRequestStreams = 100
    public static let defaultMaxRequestBodySize = 10 * 1024 * 1024
    public static let defaultMaxUnreadBodySize = 64 * 1024

    public init(
        maxFieldSectionSize: Int = 16 * 1024,
        maxEncodedFieldSectionLength: Int = 64 * 1024,
        enableConnectProtocol: Bool = false,
        receiveSize: Int = 16 * 1024,
        bodyQueueCapacity: Int = 4,
        maxConcurrentRequestStreams: Int = H3Configuration.defaultMaxConcurrentRequestStreams,
        maxRequestBodySize: Int = H3Configuration.defaultMaxRequestBodySize,
        maxUnreadBodySize: Int = H3Configuration.defaultMaxUnreadBodySize,
        timeouts: H3Timeouts = H3Timeouts(),
        abuseLimits: H3AbuseLimits = H3AbuseLimits(),
        qpackMaxTableCapacity: Int = 0,
        qpackBlockedStreams: Int = 0
    ) {
        precondition(maxFieldSectionSize > 0 && maxEncodedFieldSectionLength > 0,
                     "H3Configuration field section limits must be positive")
        precondition(receiveSize > 0 && bodyQueueCapacity > 0, "H3Configuration sizes must be positive")
        precondition(maxConcurrentRequestStreams > 0, "H3Configuration.maxConcurrentRequestStreams must be positive")
        precondition(maxRequestBodySize >= 0 && maxUnreadBodySize >= 0, "H3Configuration body limits must not be negative")
        // Capacity is bounded so 2 × capacity (the table's arena) and the entry ring stay small.
        precondition(qpackMaxTableCapacity >= 0 && qpackMaxTableCapacity <= 1 << 20,
                     "H3Configuration.qpackMaxTableCapacity must be in 0...1 MiB")
        precondition(qpackBlockedStreams >= 0 && qpackBlockedStreams <= 1 << 16,
                     "H3Configuration.qpackBlockedStreams must be in 0...65536")
        self.maxFieldSectionSize = maxFieldSectionSize
        self.maxEncodedFieldSectionLength = maxEncodedFieldSectionLength
        self.enableConnectProtocol = enableConnectProtocol
        self.receiveSize = receiveSize
        self.bodyQueueCapacity = bodyQueueCapacity
        self.maxConcurrentRequestStreams = maxConcurrentRequestStreams
        self.maxRequestBodySize = maxRequestBodySize
        self.maxUnreadBodySize = maxUnreadBodySize
        self.timeouts = timeouts
        self.abuseLimits = abuseLimits
        self.qpackMaxTableCapacity = qpackMaxTableCapacity
        self.qpackBlockedStreams = qpackBlockedStreams
    }

    /// Whether the connection keeps a QPACK dynamic table for the peer's encoder.
    public var usesQPACKDynamicTable: Bool { qpackMaxTableCapacity > 0 }

    /// The SETTINGS this server sends: the QPACK dynamic table capacity and blocked streams
    /// (0 and 0 by default), the field section limit, and extended CONNECT when enabled.
    public var localSettings: H3Settings {
        H3Settings(
            qpackMaxTableCapacity: UInt64(qpackMaxTableCapacity),
            maxFieldSectionSize: UInt64(maxFieldSectionSize),
            qpackBlockedStreams: UInt64(usesQPACKDynamicTable ? qpackBlockedStreams : 0),
            enableConnectProtocol: enableConnectProtocol ? true : nil)
    }
}

/// Connection-level HTTP/3 state for a server (RFC 9114 §6.2, §7.2.4; RFC 9204 §4.2).
///
/// A value type with no I/O: the runner (``HTTP3``) reads streams and frames and reports them
/// here; each ``handle(_:)`` returns the single ``Action`` to take. It decides:
///
/// - what to do with each peer stream: serve a request, read the one control stream, read the
///   one QPACK encoder and decoder stream, or ignore a reserved or unknown stream type with
///   STOP_SENDING `H3_STREAM_CREATION_ERROR`;
/// - the control-stream rules: SETTINGS first (`H3_MISSING_SETTINGS`), SETTINGS only once
///   (`H3_FRAME_UNEXPECTED`), a second control, encoder or decoder stream or a client push
///   stream (`H3_STREAM_CREATION_ERROR`), a critical stream closing
///   (`H3_CLOSED_CRITICAL_STREAM`), and push-ID bookkeeping (`H3_ID_ERROR`);
/// - that the first connection error wins: it returns ``Action/closeConnection(code:)`` once
///   and ignores everything after it;
/// - request admission and graceful shutdown (§5.2, #0102): it counts open request streams
///   against ``H3Configuration/maxConcurrentRequestStreams`` and grants stream credit as they
///   finish; ``Event/beginShutdown(final:)`` picks the GOAWAY ID (the next unprocessed client
///   bidirectional stream ID, or first the largest possible ID when a grace period is used),
///   later streams at or above it are rejected with `H3_REQUEST_REJECTED`, and
///   ``Action/drained`` reports when the last request below it finished.
///
/// Frame-level rules (frame types per stream, SETTINGS payload validation, duplicate and
/// HTTP/2-only setting identifiers) are checked by ``H3FrameParser`` and ``H3Settings``; their
/// errors arrive here as ``Event/connectionError(_:)``.
public struct H3Connection: Sendable {
    /// The peer's streams that the connection cannot live without (RFC 9114 §6.2.1,
    /// RFC 9204 §4.2).
    public enum CriticalStream: Sendable, Hashable {
        case control
        case qpackEncoder
        case qpackDecoder
    }

    /// A frame received on the peer's control stream.
    public enum ControlFrame: Sendable, Equatable {
        case settings(H3Settings)
        case goaway(id: UInt64)
        case maxPushID(UInt64)
        case cancelPush(pushID: UInt64)
    }

    public enum Event: Sendable, Equatable {
        /// The peer opened a bidirectional stream.
        case requestStream(streamID: UInt64)
        /// The type of a peer unidirectional stream was read.
        case uniStream(H3UniStreamType)
        /// A frame arrived on the peer's control stream.
        case controlFrame(ControlFrame)
        /// A critical stream ended (FIN) or was reset.
        case criticalStreamClosed(CriticalStream)
        /// A parser found a connection error; `code` is an `H3_*` or `QPACK_*` code.
        case connectionError(code: UInt64)
        /// A request stream that ``requestStream(streamID:)`` admitted (`served`) or rejected
        /// is done.
        case requestStreamClosed(served: Bool)
        /// Start (or finish) a graceful shutdown: send GOAWAY. `final: false` sends the
        /// provisional GOAWAY with the largest client stream ID; `final: true` the one with the
        /// next unprocessed stream ID.
        case beginShutdown(final: Bool)
    }

    public enum Action: Sendable, Hashable {
        case none
        /// Run the request stream's state machine and the handler.
        case serveRequest
        /// Answer the request stream with RESET_STREAM `code` without processing it.
        case rejectRequest(code: UInt64)
        /// Read the peer's control stream.
        case readControlStream
        /// Read and validate the peer's QPACK encoder stream.
        case readQPACKEncoderStream
        /// Read and validate the peer's QPACK decoder stream.
        case readQPACKDecoderStream
        /// Stop reading the stream with STOP_SENDING `code` (reserved and unknown types).
        case ignoreStream(stopSendingCode: UInt64)
        /// Close the connection with `code`. Returned once, for the first error.
        case closeConnection(code: UInt64)
        /// Raise the peer's cumulative bidirectional stream credit (MAX_STREAMS) to `total`.
        case grantStreamCredit(bidirectional: UInt64)
        /// Send GOAWAY with this stream ID on our control stream.
        case sendGoaway(id: UInt64)
        /// The final GOAWAY was sent and every request below its ID is done.
        case drained
    }

    /// The largest client-initiated bidirectional stream ID (2^62 - 4): the provisional
    /// GOAWAY's ID (RFC 9114 §5.2).
    public static let maxClientBidirectionalStreamID: UInt64 = (1 << 62) - 4

    public let configuration: H3Configuration
    /// The peer's SETTINGS, once received.
    public private(set) var peerSettings: H3Settings?
    /// The code the connection is closing with, once an error occurred.
    public private(set) var closeCode: UInt64?
    /// The largest push ID the client allows (MAX_PUSH_ID). The server never pushes; it is
    /// tracked only to validate CANCEL_PUSH and later MAX_PUSH_ID frames.
    public private(set) var maxPushID: UInt64?
    /// The push ID of the client's last GOAWAY.
    public private(set) var peerGoawayID: UInt64?
    /// Highest client bidirectional stream ID seen, for GOAWAY (#0102).
    public private(set) var largestRequestStreamID: UInt64?
    /// The ID of the last GOAWAY we sent; streams at or above it are rejected.
    public private(set) var goawayID: UInt64?
    /// True once the final GOAWAY (with the next unprocessed stream ID) was sent.
    public private(set) var sentFinalGoaway = false
    /// Request streams admitted and not yet closed.
    public private(set) var activeRequestStreams = 0
    /// Request streams (admitted or rejected) that are done, for stream credit.
    public private(set) var closedRequestStreams: UInt64 = 0
    /// The cumulative bidirectional stream credit granted so far (MAX_STREAMS), starting at
    /// ``initialStreamCredit``.
    public private(set) var grantedStreamCredit: UInt64?

    var sawControlStream = false
    var sawEncoderStream = false
    var sawDecoderStream = false

    public init(configuration: H3Configuration = H3Configuration()) {
        self.configuration = configuration
    }

    /// True once a connection error occurred.
    public var isClosing: Bool { closeCode != nil }
    /// True once a GOAWAY was sent.
    public var isDraining: Bool { goawayID != nil }
    /// True once the final GOAWAY was sent and no admitted request is open.
    public var isDrained: Bool { sentFinalGoaway && activeRequestStreams == 0 }

    /// The bidirectional stream credit to grant when the connection starts.
    public var initialStreamCredit: UInt64 { UInt64(configuration.maxConcurrentRequestStreams) }

    public mutating func handle(_ event: Event) -> Action {
        if case .requestStreamClosed(let served) = event {
            return requestStreamClosed(served: served)
        }
        guard closeCode == nil else {
            if case .requestStream = event { return .rejectRequest(code: HTTP3Error.requestRejected.rawValue) }
            return .none
        }
        switch event {
        case .requestStream(let id):
            // Only client-initiated bidirectional streams carry requests (RFC 9114 §6.1).
            guard id & 0x3 == 0 else { return fail(.streamCreationError) }
            if largestRequestStreamID.map({ id > $0 }) ?? true { largestRequestStreamID = id }
            if let goawayID, id >= goawayID {
                return .rejectRequest(code: H3Failure.rejectedAfterGoaway.signal.code)
            }
            guard activeRequestStreams < configuration.maxConcurrentRequestStreams else {
                return .rejectRequest(code: H3Failure.rejectedOverConcurrencyLimit.signal.code)
            }
            activeRequestStreams += 1
            return .serveRequest

        case .uniStream(let type):
            switch type {
            case .control:
                guard !sawControlStream else { return fail(.streamCreationError) }
                sawControlStream = true
                return .readControlStream
            case .qpackEncoder:
                guard !sawEncoderStream else { return fail(.streamCreationError) }
                sawEncoderStream = true
                return .readQPACKEncoderStream
            case .qpackDecoder:
                guard !sawDecoderStream else { return fail(.streamCreationError) }
                sawDecoderStream = true
                return .readQPACKDecoderStream
            case .push:
                // Only servers push; a client push stream is a connection error (§6.2.2).
                return fail(.streamCreationError)
            case .reserved, .unknown:
                return .ignoreStream(stopSendingCode: HTTP3Error.streamCreationError.rawValue)
            }

        case .controlFrame(let frame):
            return handleControlFrame(frame)

        case .criticalStreamClosed:
            return fail(.closedCriticalStream)

        case .connectionError(let code):
            closeCode = code
            return .closeConnection(code: code)

        case .beginShutdown(let final):
            return beginShutdown(final: final)

        case .requestStreamClosed:
            return .none   // handled above
        }
    }

    mutating func requestStreamClosed(served: Bool) -> Action {
        closedRequestStreams += 1
        if served { activeRequestStreams -= 1 }
        guard closeCode == nil else { return .none }
        if goawayID != nil {
            return served && isDrained ? .drained : .none
        }
        // Batched (#0213): raised only once the peer's unused credit fell to half the limit,
        // so a busy connection sends one MAX_STREAMS frame (and often one packet) per
        // limit / 2 requests, not one per request. Never above closed + limit, so the
        // concurrency limit holds; a limit of 1 or 2 still grants on every close.
        let granted = grantedStreamCredit ?? initialStreamCredit
        let unused = granted > closedRequestStreams ? granted - closedRequestStreams : 0
        guard unused <= initialStreamCredit / 2 else { return .none }
        let total = closedRequestStreams + initialStreamCredit
        grantedStreamCredit = total
        return .grantStreamCredit(bidirectional: total)
    }

    mutating func beginShutdown(final: Bool) -> Action {
        guard !sentFinalGoaway else { return .none }
        let id: UInt64
        if final {
            // The next stream the client could open: every request below it was seen (§5.2).
            id = largestRequestStreamID.map { $0 + 4 } ?? 0
            sentFinalGoaway = true
        } else {
            guard goawayID == nil else { return .none }
            id = Self.maxClientBidirectionalStreamID
        }
        // GOAWAY IDs never increase (§5.2); the final ID is below the provisional one.
        let sent = Swift.min(id, goawayID ?? id)
        goawayID = sent
        return .sendGoaway(id: sent)
    }

    mutating func handleControlFrame(_ frame: ControlFrame) -> Action {
        guard peerSettings != nil else {
            guard case .settings(let settings) = frame else { return fail(.missingSettings) }
            peerSettings = settings
            return .none
        }
        switch frame {
        case .settings:
            return fail(.frameUnexpected)
        case .goaway(let id):
            // A client's GOAWAY carries a push ID, which must not increase (§5.2).
            if let previous = peerGoawayID, id > previous { return fail(.idError) }
            peerGoawayID = id
            return .none
        case .maxPushID(let id):
            if let previous = maxPushID, id < previous { return fail(.idError) }
            maxPushID = id
            return .none
        case .cancelPush(let id):
            // We never push, but a push ID above the client's limit is still an error (§7.2.3).
            guard let limit = maxPushID, id <= limit else { return fail(.idError) }
            return .none
        }
    }

    mutating func fail(_ error: HTTP3Error) -> Action {
        closeCode = error.rawValue
        return .closeConnection(code: error.rawValue)
    }

    // MARK: Local streams

    /// The first bytes of our control stream: its type (0x00) and our SETTINGS.
    public func controlStreamPreface() -> [UInt8] {
        var bytes: [UInt8] = []
        // Neither the type nor any setting can exceed the varint range.
        try! H3UniStreamType.control.encode(into: &bytes)
        try! H3FrameEncoder.encodeSettings(configuration.localSettings, into: &bytes)
        return bytes
    }

    /// The first byte of our QPACK encoder stream. Our encoder never inserts (static-table
    /// responses), so the stream carries only its type.
    public static let qpackEncoderStreamPreface: [UInt8] = [0x02]
    /// The first byte of our QPACK decoder stream. With a dynamic table (#0106) Section
    /// Acknowledgments, Stream Cancellations and Insert Count Increments follow it.
    public static let qpackDecoderStreamPreface: [UInt8] = [0x03]
}
