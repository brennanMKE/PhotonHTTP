/// Why a transport is being closed. Adapters use it to choose between a graceful close and a
/// reset, and observability records it.
public enum CloseReason: Sendable, Hashable {
    /// The conversation finished (for example `Connection: close`, or the peer's end of stream).
    case normal
    /// The connection was idle or a read/write deadline passed.
    case timeout
    /// The peer violated the protocol.
    case protocolError
    /// The server is draining or stopping.
    case shutdown
    /// Discard unsent bytes and reset the connection (TCP RST, QUIC stream reset).
    case abort

    /// True when accepted but undelivered bytes are discarded instead of flushed.
    public var isAbortive: Bool { self == .abort }
}
