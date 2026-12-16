/// A listener that accepts on every event loop, so a new connection starts on the loop that
/// accepted it with no hand-off to another thread (#0206, docs/PRIORITY.md rule 2).
///
/// The server asks for the acceptors once, after ``TransportListener/listen()``, and runs one
/// accept task per acceptor with a preference for its ``LoopAcceptor/executor``; each
/// connection's task then starts on that same loop. A listener whose acceptors are in use must
/// not also be read through ``TransportListener/connections``.
/// `NetworkTransport.BSDSocketListener` conforms.
public protocol LoopAcceptingListener: TransportListener {
    associatedtype Acceptor: LoopAcceptor where Acceptor.Transport == Transport

    /// One acceptor per event loop. Calling it again returns the same acceptors.
    func loopAcceptors() throws -> [Acceptor]
}

/// One event loop's share of a ``LoopAcceptingListener``. Used by one task at a time, which
/// runs on ``executor``.
///
/// The accept task calls ``accept()`` until it returns `nil`, then ``waitForConnection()``
/// before it tries again: `accept()` never suspends to wait for a connection, so a task that
/// must take a connection slot first (accept backpressure) can take it after the wait and
/// before the accept.
public protocol LoopAcceptor: Sendable {
    /// A byte-stream transport, or a multiplexed connection (``LoopAcceptingMultiplexedListener``).
    associatedtype Transport: Sendable

    /// The event loop this acceptor belongs to: its accept task and its connections run there.
    var executor: any TaskExecutor { get }

    /// A connection that is ready now, or `nil` when the caller should wait. Throws when the
    /// listener fails.
    func accept() async throws -> Transport?

    /// Waits until ``accept()`` may have a connection (true), or the listener closed and has
    /// nothing left to hand out (false). Throws `CancellationError` when cancelled.
    func waitForConnection() async throws -> Bool
}

/// A multiplexed listener (QUIC) that accepts on every engine thread, so a connection's task
/// tree starts on the thread that owns it with no hand-off to another thread (#0209,
/// docs/PRIORITY.md rule 2). `NetworkTransport.NGTCP2QUICListener` conforms.
///
/// The server asks for the acceptors after ``MultiplexedTransportListener/listen()`` and runs
/// one accept task per acceptor on its ``LoopAcceptor/executor``, as for a
/// ``LoopAcceptingListener``. Each call returns acceptors of a new generation:
/// ``detachLoopAcceptors()`` ends the current ones without closing the listener, which is how a
/// graceful restart hands the listener to the next generation of acceptors.
public protocol LoopAcceptingMultiplexedListener: MultiplexedTransportListener, DetachableLoopAcceptors {
    associatedtype Acceptor: LoopAcceptor where Acceptor.Transport == Connection

    /// One acceptor per engine. Throws when the listener cannot accept this way (the caller
    /// then reads ``MultiplexedTransportListener/connections``).
    func loopAcceptors() throws -> [Acceptor]
}

/// A loop-accepting listener that a graceful restart hands to the next generation without a
/// relay (#0209): ``detachLoopAcceptors()`` ends the running acceptors without closing the
/// listener, and the next `loopAcceptors()` call makes the next generation's.
/// `NetworkTransport.UnixSocketListener` and `NGTCP2QUICListener` conform.
public protocol DetachableLoopAcceptors: Sendable {
    /// Ends the acceptors made so far: their waits return false and they take nothing more.
    func detachLoopAcceptors()
}
