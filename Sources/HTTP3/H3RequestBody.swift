public import HTTPCore
import Synchronization

/// The ``HTTPRequestBodySource`` behind an HTTP/3 request's ``HTTPRequestBody``: DATA frame
/// payloads of one request stream (RFC 9114 §4.1).
///
/// The stream's reader (``H3ConnectionDriver``) parses frames and sends each DATA payload
/// piece into a ``BoundedAsyncQueue`` of ``H3Configuration/bodyQueueCapacity`` chunks; it
/// stops reading the QUIC stream while the queue is full, so a handler that does not read
/// applies QUIC flow control to the client. The handler's `next()` takes from the queue.
///
/// Errors, after any chunks already queued:
/// - a malformed body (DATA that disagrees with `content-length`, trailers with pseudo-header
///   fields, a frame out of order) is ``HTTPRequestBodyError/malformed``; a stream ending inside
///   a frame is ``HTTPRequestBodyError/truncated``;
/// - a body larger than ``H3Configuration/maxRequestBodySize`` is
///   ``HTTPRequestBodyError/tooLarge`` (answered `413`);
/// - a peer reset is ``TransportError/connectionReset`` (the handler task is also cancelled);
/// - after the handler returned, ``HTTPRequestBodyError/expired``.
final class H3BodyChannel: HTTPRequestBodySource {
    struct State {
        var failure: (any Error)?
        var trailers: HTTPFields?
        var reading = false
        var expired = false
        var tunnelling = false
    }

    let queue: BoundedAsyncQueue<ByteBuffer>
    /// The request stream's ID; the `request` that ``HTTPRequestBody`` passes back.
    let streamID: UInt64
    /// Limits the handler's waits for body bytes (``H3Timeouts/body``), when set.
    let watch: H3StreamWatch?
    /// Counts live channels (#0104 leak checks).
    let record: H3ConnectionRecord?
    private let state = Mutex(State())

    init(capacity: Int, streamID: UInt64, watch: H3StreamWatch? = nil, record: H3ConnectionRecord? = nil) {
        queue = BoundedAsyncQueue(capacity: capacity)
        self.streamID = streamID
        self.watch = watch
        self.record = record
        record?.bodyChannelCreated()
    }

    deinit {
        record?.bodyChannelReleased()
    }

    /// True when the body ended with an error.
    var failed: Bool { state.withLock { $0.failure != nil } }

    /// The error the body ended with, if any.
    var failure: (any Error)? { state.withLock { $0.failure } }

    /// The stream's DATA now feeds a tunnel (an extended CONNECT answered `2xx`, #0111): a
    /// peer abort reaches the tunnel through its receive instead of cancelling it.
    func beginTunnel() {
        state.withLock { $0.tunnelling = true }
    }

    var isTunnelling: Bool { state.withLock { $0.tunnelling } }

    /// True when the body ended because it grew past ``H3Configuration/maxRequestBodySize``.
    var isTooLarge: Bool {
        state.withLock { ($0.failure as? HTTPRequestBodyError) == .tooLarge }
    }

    // MARK: Reader side

    /// Ends the body normally (FIN), with the request's trailers if it had any.
    func finish(trailers: HTTPFields?) {
        state.withLock { $0.trailers = trailers }
        queue.finish()
    }

    /// Ends the body with `error`; the handler sees it after the chunks already queued.
    func fail(_ error: any Error) {
        state.withLock { if $0.failure == nil { $0.failure = error } }
        queue.finish()
    }

    /// The handler returned: later reads throw ``HTTPRequestBodyError/expired``.
    func expire() {
        state.withLock { $0.expired = true }
    }

    // MARK: HTTPRequestBodySource

    func nextChunk(request: UInt64) async throws -> ByteBuffer? {
        try state.withLock { state throws(HTTPRequestBodyError) in
            guard request == streamID, !state.expired else { throw .expired }
            guard !state.reading else { throw .concurrentRead }
            state.reading = true
        }
        defer { state.withLock { $0.reading = false } }
        watch?.armBody()
        let chunk = await queue.next()
        watch?.disarmBody()
        if let chunk { return chunk }
        // The reader records why the body ended before the handler task is cancelled, so the
        // specific error wins over the cancellation.
        if let failure = state.withLock({ $0.failure }) { throw failure }
        try Task.checkCancellation()
        return nil
    }

    func trailers(request: UInt64) -> HTTPFields? {
        state.withLock { $0.trailers }
    }
}
