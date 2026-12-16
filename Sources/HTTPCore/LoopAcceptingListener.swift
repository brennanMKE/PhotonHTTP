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
    associatedtype Transport: ByteStreamTransport

    /// The event loop this acceptor belongs to: its accept task and its connections run there.
    var executor: any TaskExecutor { get }

    /// A connection that is ready now, or `nil` when the caller should wait. Throws when the
    /// listener fails.
    func accept() async throws -> Transport?

    /// Waits until ``accept()`` may have a connection (true), or the listener closed and has
    /// nothing left to hand out (false). Throws `CancellationError` when cancelled.
    func waitForConnection() async throws -> Bool
}
