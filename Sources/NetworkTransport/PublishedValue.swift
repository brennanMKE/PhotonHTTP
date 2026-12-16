import Synchronization

/// A value that is replaced rarely (a reload, a certificate renewal) and read on every
/// handshake without a lock (#0208): one acquiring load of a word nobody writes per handshake.
///
/// Every published value stays alive until the `PublishedValue` itself is freed: the newest
/// node holds the one before it, and so on. That is what makes the lock-free read safe (#0193):
/// a reader may load the pointer of a value that was just replaced and retain it afterwards,
/// and it is still there. The cost is one node per ``replace(with:)`` for the life of the
/// store, which is bounded by the number of reloads and renewals (a TLS identity is a few KiB).
final class PublishedValue<Value: Sendable>: Sendable {
    private final class Node: Sendable {
        let value: Value
        /// The value this one replaced, kept alive for readers that still hold its pointer.
        let previous: Node?

        init(value: Value, previous: Node?) {
            self.value = value
            self.previous = previous
        }
    }

    /// The newest node, retained once (`passRetained`); an `Unmanaged` pointer's bits.
    private let head: Atomic<UInt>

    init(_ value: Value) {
        head = Atomic(Self.bits(Unmanaged.passRetained(Node(value: value, previous: nil))))
    }

    deinit {
        // Releasing the newest node frees the chain.
        Self.node(head.load(ordering: .acquiring)).release()
    }

    /// The current value. Lock-free: one acquiring load.
    var value: Value {
        Self.node(head.load(ordering: .acquiring)).takeUnretainedValue().value
    }

    /// Publishes `value` for every later read. Concurrent replaces are ordered by the CAS.
    func replace(with value: Value) {
        var current = head.load(ordering: .acquiring)
        while true {
            let node = Unmanaged.passRetained(Node(value: value, previous: Self.node(current).takeUnretainedValue()))
            let (exchanged, original) = head.compareExchange(
                expected: current, desired: Self.bits(node), ordering: .acquiringAndReleasing)
            if exchanged {
                // The new node holds the old one now: drop the head's own retain of it.
                Self.node(current).release()
                return
            }
            node.release()
            current = original
        }
    }

    private static func bits(_ node: Unmanaged<Node>) -> UInt {
        UInt(bitPattern: node.toOpaque())
    }

    private static func node(_ bits: UInt) -> Unmanaged<Node> {
        Unmanaged.fromOpaque(UnsafeRawPointer(bitPattern: bits)!)
    }
}
