/// A listener whose accept loop can be ended without closing it (#0144, #0208): ``detach()``
/// makes the current `connections` iterator's `next()` return `nil` (now, or the next time it
/// is called), and an iterator made afterwards continues with the connections that follow.
///
/// A graceful restart hands such a listener to the next generation directly. A listener that
/// accepts per loop does the same with ``DetachableLoopAcceptors`` (#0209); one that does
/// neither and cannot share its port is closed and bound again on restart.
public protocol DetachableListener: Sendable {
    func detach()
}
