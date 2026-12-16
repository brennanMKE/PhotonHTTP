#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// Which hand-off ring a thread writes to (#0209): the producer side of ``InboundRings``.
///
/// A thread that hands work to another thread's loop (an event loop, a QUIC engine) per request
/// writes to a ring of its own in that loop, so no two producers share a lock, an atomic or a
/// cache line (docs/PRIORITY.md rules 1 and 3). Producers are numbered:
///
/// - `0..<WorkerThread.capacity`: the worker threads (event loops and QUIC engines), by their
///   ``WorkerThread`` index;
/// - `WorkerThread.capacity..<capacity`: threads that register with ``registerThread()``
///   (``BlockingPool``'s workers, whose completions resume connection tasks on their loops).
///
/// Any other thread (the global executor's pool, Network.framework's queues, signal handlers)
/// has no slot and uses the loop's locked remote list, which only startup, shutdown and other
/// rare work reach.
package enum HandoffProducer {
    /// Producer slots are below this.
    package static let capacity = WorkerThread.capacity * 2

    /// The calling thread's slot, or `nil` when it has none.
    @inline(__always)
    package static var current: Int? {
        if let worker = WorkerThread.current { return worker }
        let value = Int(bitPattern: pthread_getspecific(key))
        return value == 0 ? nil : value &- 1
    }

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, nil) == 0, "pthread_key_create failed")
        return key
    }()

    /// Taken once per registering thread, as it starts (a ``BlockingPool`` makes its threads
    /// when it is created).
    private static let nextSlot = Atomic<Int>(WorkerThread.capacity)

    /// Gives the calling thread a slot of its own for the rest of its life (once per thread;
    /// threads past ``capacity`` get none). Only for threads that live as long as the process.
    package static func registerThread() {
        guard WorkerThread.current == nil, pthread_getspecific(key) == nil else { return }
        let slot = nextSlot.wrappingAdd(1, ordering: .relaxed).oldValue
        guard slot < capacity else { return }
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: slot + 1))
    }
}

/// A bounded single-producer, single-consumer ring (#0209): one producer thread pushes, one
/// consumer thread pops, and they share nothing but the two cursors of this ring.
///
/// ``push(_:)`` publishes with a sequentially consistent store, so a consumer that announces it
/// is about to sleep and then looks (``hasItems``) either sees the item or is seen sleeping by
/// the producer (see ``InboundRings``).
///
/// Once the consumer has stopped for good (a QUIC engine ending), whatever is still in the ring
/// is taken under ``drainingLock`` by whichever side finds it, so the two never pop at once.
/// That lock belongs to one producer and one consumer and is taken only after the consumer
/// stopped.
package final class HandoffRing<Element>: @unchecked Sendable {
    // @unchecked: `producerHead` is touched only by the producer, `consumerTail` only by the
    // consumer; the slots between `head` and `tail` belong to the consumer, the rest to the
    // producer; the cursors are atomics.
    private let buffer: UnsafeMutablePointer<Element>
    private let mask: Int
    /// Consumer's cursor: slots before it are free.
    private let head = Atomic<Int>(0)
    private var consumerTail = 0
    private let padding1: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                           UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
        = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    /// Producer's cursor: slots before it hold items.
    private let tail = Atomic<Int>(0)
    private var producerHead = 0
    private let padding2: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                           UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
        = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    /// Serializes the two sides' pops once the consumer stopped (``drainAfterStop(_:)``).
    private let drainingLock = Mutex(())

    /// A ring of `capacity` items, rounded up to a power of two.
    package init(capacity: Int) {
        var size = 1
        while size < max(2, capacity) { size <<= 1 }
        buffer = .allocate(capacity: size)
        mask = size - 1
    }

    deinit {
        var index = head.load(ordering: .relaxed)
        let end = tail.load(ordering: .relaxed)
        while index != end {
            (buffer + (index & mask)).deinitialize(count: 1)
            index &+= 1
        }
        buffer.deallocate()
    }

    /// Producer: adds `item`, or returns it when the ring is full.
    @inline(__always)
    package func push(_ item: consuming Element) -> Element? {
        let position = tail.load(ordering: .relaxed)
        if position &- producerHead > mask {
            producerHead = head.load(ordering: .acquiring)
            if position &- producerHead > mask { return item }
        }
        (buffer + (position & mask)).initialize(to: item)
        tail.store(position &+ 1, ordering: .sequentiallyConsistent)
        return nil
    }

    /// Consumer: whether items are waiting (a sequentially consistent look, for the wake-up
    /// protocol).
    @inline(__always)
    package var hasItems: Bool {
        tail.load(ordering: .sequentiallyConsistent) != head.load(ordering: .relaxed)
    }

    /// Consumer: passes every item pushed so far to `body`, oldest first.
    @inline(__always)
    package func popAll(_ body: (consuming Element) -> Void) {
        let start = head.load(ordering: .relaxed)
        if consumerTail == start {
            consumerTail = tail.load(ordering: .acquiring)
            if consumerTail == start { return }
        }
        let end = consumerTail
        var index = start
        while index != end {
            body((buffer + (index & mask)).move())
            index &+= 1
        }
        head.store(end, ordering: .releasing)
    }

    /// Either side, once the consumer has stopped for good: passes what is left to `body`.
    package func drainAfterStop(_ body: (consuming Element) -> Void) {
        drainingLock.withLock { _ in
            var index = head.load(ordering: .acquiring)
            let end = tail.load(ordering: .acquiring)
            while index != end {
                body((buffer + (index & mask)).move())
                index &+= 1
            }
            head.store(end, ordering: .releasing)
            consumerTail = end
        }
    }
}

/// One consumer thread's inbound ``HandoffRing``s, one per producer (#0209): the cross-thread
/// side of an event loop's run queue, and of a QUIC engine's forwarded datagrams.
///
/// A producer finds its ring by its index (``HandoffProducer`` for run queues, the source
/// engine's shard for datagrams); the ring is made on its first hand-off to this consumer and
/// kept for the consumer's life, so registering is once per (producer, consumer) pair. The
/// consumer polls only the rings that exist.
///
/// Waking: the consumer announces that it is about to block (its own flag) and then looks at
/// every ring (``hasItems``); a producer pushes and then reads that flag. Both are sequentially
/// consistent, so either the consumer sees the item or the producer sees the consumer asleep
/// and wakes it. The flag belongs to the consumer: producers only read it, and the one that
/// finds it set clears it. Nothing in here is written by two producers.
package final class InboundRings<Element>: @unchecked Sendable {
    // @unchecked: `known` and `seen` are touched only by the consumer; each slot's ring
    // pointer is written once, by its producer; `registered` is an atomic.
    private final class Slot: Sendable {
        /// The ring's address (`Unmanaged`), 0 until the producer's first hand-off.
        let ring = Atomic<Int>(0)
    }

    private let slots: [Slot]
    private let ringCapacity: Int
    /// Rings made so far: the consumer looks for new ones only when this changed.
    private let registered = Atomic<Int>(0)
    private var known: [HandoffRing<Element>] = []
    private var seen: [Bool]

    /// Room for producers `0..<producers`, each ring holding `ringCapacity` items.
    package init(producers: Int, ringCapacity: Int) {
        slots = (0..<producers).map { _ in Slot() }
        seen = Array(repeating: false, count: producers)
        self.ringCapacity = ringCapacity
    }

    deinit {
        for slot in slots {
            let bits = slot.ring.load(ordering: .acquiring)
            if bits != 0 { Unmanaged<HandoffRing<Element>>.fromOpaque(UnsafeRawPointer(bitPattern: bits)!).release() }
        }
    }

    /// The number of producer slots.
    package var producers: Int { slots.count }

    /// Producer `index`: its ring in this consumer, made on first use.
    @inline(__always)
    package func ring(for index: Int) -> HandoffRing<Element> {
        let bits = slots[index].ring.load(ordering: .acquiring)
        if bits != 0 {
            return Unmanaged<HandoffRing<Element>>.fromOpaque(UnsafeRawPointer(bitPattern: bits)!).takeUnretainedValue()
        }
        return makeRing(for: index)
    }

    @inline(never)
    private func makeRing(for index: Int) -> HandoffRing<Element> {
        let ring = HandoffRing<Element>(capacity: ringCapacity)
        let bits = Int(bitPattern: Unmanaged.passRetained(ring).toOpaque())
        slots[index].ring.store(bits, ordering: .sequentiallyConsistent)
        registered.wrappingAdd(1, ordering: .sequentiallyConsistent)
        return ring
    }

    /// Consumer: picks up rings made since the last look (one relaxed load when none were).
    @inline(__always)
    private func discover() {
        guard registered.load(ordering: .sequentiallyConsistent) != known.count else { return }
        for index in slots.indices where !seen[index] {
            let bits = slots[index].ring.load(ordering: .acquiring)
            guard bits != 0 else { continue }
            seen[index] = true
            known.append(Unmanaged<HandoffRing<Element>>.fromOpaque(UnsafeRawPointer(bitPattern: bits)!).takeUnretainedValue())
        }
    }

    /// Consumer: whether any ring holds items (sequentially consistent, for the wake-up
    /// protocol).
    package var hasItems: Bool {
        discover()
        for ring in known where ring.hasItems { return true }
        return false
    }

    /// Consumer: passes every item queued so far to `body`, ring by ring.
    @inline(__always)
    package func popAll(_ body: (consuming Element) -> Void) {
        discover()
        for ring in known { ring.popAll(body) }
    }

    /// Consumer, once it has stopped for good: passes everything left to `body`.
    package func drainAfterStop(_ body: (consuming Element) -> Void) {
        discover()
        for ring in known { ring.drainAfterStop(body) }
    }
}
