/// A listener whose accept loop can be ended without closing it (#0144, #0208): ``detach()``
/// makes the current `connections` iterator's `next()` return `nil` (now, or the next time it
/// is called), and an iterator made afterwards continues with the connections that follow.
///
/// A graceful restart hands such a listener to the next generation directly. Listeners that
/// are not detachable go through the server's relay task instead (`AcceptRelay`), which costs
/// a hand-off per connection.
public protocol DetachableListener: Sendable {
    func detach()
}
