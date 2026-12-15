#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// The shard of the calling thread, for state kept per shard and merged when read
/// (docs/PRIORITY.md rule 1, #0190).
///
/// A worker thread (an event loop that runs connection tasks, ``WorkerThread``) is its own shard:
/// indices `0..<WorkerThread.capacity`. Any other thread (the global executor's pool, macOS
/// today, Network.framework connections) gets a shard of its own the first time it asks, from
/// `WorkerThread.capacity..<count`, handed out in turn; past that many threads two threads
/// share a shard. A shard is therefore touched by one thread, plus rarely by the code that
/// merges or resets all shards (a reload, a shutdown, a statistics read).
///
/// A task can move between threads at a suspension point, so state that a connection adds to
/// on one shard and removes from on another must be summed, not compared per shard.
package enum ShardIndex {
    /// Shard indices are below this.
    package static let count = WorkerThread.capacity * 2

    /// The calling thread's shard.
    @inline(__always)
    package static var current: Int {
        if let worker = WorkerThread.current { return worker }
        let value = Int(bitPattern: pthread_getspecific(fallbackKey))
        return value != 0 ? value &- 1 : assignFallback()
    }

    private static let fallbackKey: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, nil) == 0, "pthread_key_create failed")
        return key
    }()

    /// Taken once per thread, the first time it asks for its shard.
    private static let nextFallback = Atomic<Int>(0)

    @inline(never)
    private static func assignFallback() -> Int {
        let n = nextFallback.wrappingAdd(1, ordering: .relaxed).oldValue
        let index = WorkerThread.capacity + n % WorkerThread.capacity
        pthread_setspecific(fallbackKey, UnsafeRawPointer(bitPattern: index + 1))
        return index
    }
}

/// One `Mutex`-guarded value per shard (``ShardIndex``): per-shard state that its own thread
/// takes without contention, and that a merge (statistics, a drain check, a reload) reads by
/// taking every shard's lock in turn, never two at once.
///
/// Each shard's lock sits on its own cache lines, so two shards never share a line.
package final class PerShard<Value: Sendable>: Sendable {
    final class Slot: Sendable {
        let lock: Mutex<Value>
        /// Keeps the next shard's lock off this one's cache line (128 bytes on Apple silicon).
        private let padding: (UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64,
                              UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64)
            = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

        init(_ value: consuming sending Value) {
            lock = Mutex(value)
        }
    }

    private let slots: [Slot]

    /// Every shard starts with `initial()`.
    package init(_ initial: () -> Value) {
        var slots: [Slot] = []
        slots.reserveCapacity(ShardIndex.count)
        for _ in 0..<ShardIndex.count { slots.append(Slot(initial())) }
        self.slots = slots
    }

    /// Runs `body` on the calling thread's shard.
    @inline(__always)
    package func withCurrent<R, E: Error>(_ body: (inout sending Value) throws(E) -> sending R) throws(E) -> sending R {
        try slots[ShardIndex.current].lock.withLock(body)
    }

    /// Runs `body` on shard `index` (one the caller remembered, such as where it registered).
    @inline(__always)
    package func with<R, E: Error>(_ index: Int, _ body: (inout sending Value) throws(E) -> sending R) throws(E) -> sending R {
        try slots[index].lock.withLock(body)
    }

    /// Runs `body` on every shard in turn, one lock at a time: for merges and resets.
    package func forEach(_ body: (inout Value) -> Void) {
        for slot in slots { slot.lock.withLock { body(&$0) } }
    }

    /// Folds every shard into one value, one lock at a time.
    package func reduce<R>(_ initial: R, _ combine: (inout R, borrowing Value) -> Void) -> R {
        var result = initial
        for slot in slots {
            slot.lock.withLock { value in combine(&result, value) }
        }
        return result
    }
}
