#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import HTTPCore
import Synchronization

/// A small index for the calling thread, so ``FileCache`` can keep a front table per thread
/// that only that thread touches (#0193).
///
/// Event-loop threads use their ``WorkerThread`` index. Any other thread that serves requests
/// (Network.framework's queues for TLS and QUIC on macOS, the ngtcp2 engine threads, the global
/// pool) is given one of ``foreignCapacity`` further indices the first time it asks, kept for
/// the rest of its life and returned when it exits (a thread-specific value's destructor). The
/// allocator's lock is taken once per thread lifetime and once at its exit, never per request.
///
/// An index outlives its thread: a later thread may get it again, with whatever the previous
/// owner left in per-index state. Hand-over goes through the allocator's lock, so the new
/// owner sees everything the old one wrote.
enum ReaderThread {
    /// Indices for threads that are not worker threads.
    static let foreignCapacity = 256

    /// Indices are below this: worker indices first, then foreign ones.
    static let capacity = WorkerThread.capacity + foreignCapacity

    /// Stored when the thread could not get an index, so it doesn't ask again.
    private static let exhausted = capacity

    private struct Allocator {
        var next = WorkerThread.capacity
        var free: [Int] = []
    }

    private static let allocator = Mutex(Allocator())

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, { value in
            ReaderThread.release(Int(bitPattern: value) &- 1)
        }) == 0, "pthread_key_create failed")
        return key
    }()

    /// The calling thread's index (below ``capacity``), or `nil` when every foreign index is
    /// taken by a live thread.
    @inline(__always)
    static var current: Int? {
        if let worker = WorkerThread.current { return worker }
        let value = Int(bitPattern: pthread_getspecific(key))
        if value != 0 {
            let index = value &- 1
            return index == exhausted ? nil : index
        }
        return assign()
    }

    @inline(never)
    private static func assign() -> Int? {
        let index = allocator.withLock { allocator -> Int in
            if let index = allocator.free.popLast() { return index }
            guard allocator.next < capacity else { return exhausted }
            defer { allocator.next += 1 }
            return allocator.next
        }
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: index &+ 1))
        return index == exhausted ? nil : index
    }

    private static func release(_ index: Int) {
        guard index >= WorkerThread.capacity, index < capacity else { return }
        allocator.withLock { $0.free.append(index) }
    }
}
