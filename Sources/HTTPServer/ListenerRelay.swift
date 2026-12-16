public import HTTPCore

/// How a restart hands a running listener to its next generation (#0144): ends the current
/// generation's accept loop on it without closing it.
///
/// A listener that cannot share its port (Network.framework's, a Unix socket, the ngtcp2 QUIC
/// engines' sockets) is handed to the new generation instead of bound again. Each such
/// listener ends its own accept loop: ``DetachableListener`` makes the current `connections`
/// iterator end (#0208), ``DetachableLoopAcceptors`` ends the current per-loop acceptors
/// (#0209). Nothing sits between the listener and its accept loop, so there is no hand-off
/// per connection. A restartable listener that can do neither is replaced on restart: closed,
/// then bound again.
protocol ListenerRelay: Sendable {
    /// Ends the current accept loop's iteration without closing the listener; the next
    /// generation's accept loop continues with the connections that follow.
    func detach()
}

/// The hand-over of a ``DetachableListener`` (#0208).
struct DetachableHandOver: ListenerRelay {
    let listener: any DetachableListener
    func detach() { listener.detach() }
}

/// The hand-over of a listener that accepts on every loop or engine (#0209): ``detach()``
/// ends the current generation's acceptors; the next generation makes its own.
struct LoopAcceptorHandOver: ListenerRelay {
    let listener: any DetachableLoopAcceptors
    func detach() { listener.detachLoopAcceptors() }
}

extension ServerListener.Bound {
    /// How this listener is handed to a restart's next generation, when it can be.
    var handOver: (any ListenerRelay)? {
        let listener: Any = switch self {
        case .byteStream(let listener): listener
        case .multiplexed(let listener, _): listener
        }
        if let looping = listener as? any DetachableLoopAcceptors { return LoopAcceptorHandOver(listener: looping) }
        if let detachable = listener as? any DetachableListener { return DetachableHandOver(listener: detachable) }
        return nil
    }
}
