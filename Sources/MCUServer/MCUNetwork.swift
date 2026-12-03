/// A connected socket, named by whatever integer the network stack uses for it.
public struct MCUSocket: Sendable, Hashable {
    public var rawValue: Int32

    @inlinable
    public init(rawValue: Int32) { self.rawValue = rawValue }
}

/// The result of ``MCUNetwork/receive(_:into:)``.
public enum MCUReceiveResult: Sendable, Hashable {
    /// This many bytes (at least one) were received.
    case bytes(Int)
    /// Nothing has arrived yet.
    case wouldBlock
    /// The peer finished sending.
    case endOfStream
    case failed
}

/// The result of ``MCUNetwork/send(_:_:)``.
public enum MCUSendResult: Sendable, Hashable {
    /// This many bytes (at least one) were accepted; possibly fewer than offered.
    case sent(Int)
    /// The send buffer is full.
    case wouldBlock
    case failed
}

/// What ``MCUServer`` waits for on one connection.
public struct MCUInterest: Sendable, Hashable {
    public var socket: MCUSocket
    /// True to wait until the socket can be written, false until it can be read.
    public var wantsWrite: Bool

    @inlinable
    public init(socket: MCUSocket, wantsWrite: Bool) {
        self.socket = socket
        self.wantsWrite = wantsWrite
    }
}

/// The network stack under ``MCUServer``: a listening socket, its connections and a clock.
///
/// Only ``wait(for:acceptingConnections:timeoutMilliseconds:)`` may block; every other call
/// returns at once. `POSIXNetwork` implements it over BSD sockets.
public protocol MCUNetwork: ~Copyable {
    /// The next waiting connection, in non-blocking mode, or `nil`.
    mutating func accept() -> MCUSocket?
    /// Receives into `buffer`, which is never empty.
    mutating func receive(_ socket: MCUSocket, into buffer: UnsafeMutableRawBufferPointer) -> MCUReceiveResult
    /// Sends from `bytes`, which is never empty.
    mutating func send(_ socket: MCUSocket, _ bytes: UnsafeRawBufferPointer) -> MCUSendResult
    /// Tells the peer that no more bytes follow; receiving still works.
    mutating func shutdownSending(_ socket: MCUSocket)
    mutating func close(_ socket: MCUSocket)
    /// Blocks until an interest is ready, a connection is waiting (if `acceptingConnections`),
    /// or the timeout passes. Returns whether a connection is waiting. May return early.
    mutating func wait(for interests: [MCUInterest], acceptingConnections: Bool, timeoutMilliseconds: Int32) -> Bool
    /// Milliseconds on a clock that never goes backwards.
    mutating func nowMilliseconds() -> UInt64
}
