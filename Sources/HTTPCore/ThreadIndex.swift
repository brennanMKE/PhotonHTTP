#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// A small index for the calling thread, for state kept per thread that only that thread
/// touches (docs/PRIORITY.md rule 1; #0193, #0207).
///
/// ``WorkerThread`` covers the event loops and the ngtcp2 engines. Every other thread that
/// serves requests (Network.framework's queues for TLS and QUIC on macOS, the global
/// concurrency pool, the blocking pool) has no worker index, so code that kept a row per
/// worker used to fall back to one shared, locked structure there. This index covers those
/// threads too, so a component keeps one row per index and has no shared fallback:
///
/// - Worker threads use their ``WorkerThread`` index (`0..<WorkerThread.capacity`).
/// - Any other thread is given one of ``foreignCapacity`` further indices the first time it
///   asks, keeps it for the rest of its life and returns it when it exits (a thread-specific
///   value's destructor). The allocator's lock is taken once per thread lifetime and once at
///   its exit, never per request.
///
/// An index outlives its thread: a later thread may get it again, with whatever the previous
/// owner left in per-index state. Hand-over goes through the allocator's lock, so the new
/// owner sees everything the old one wrote. While a thread lives, nobody else holds its index.
///
/// `current` is `nil` only when more than ``foreignCapacity`` non-worker threads are alive at
/// once; callers then take a path that touches no per-index state (no pooling, a fresh
/// allocation), never a shared lock.
///
/// Users: StaticFiles' front table (FileCache), Compression's encoder rows, the reverse proxy's
/// pools and rotation, the HTTP/3 connection registry, the large-file read warm table.
package enum ThreadIndex {
    /// Indices for threads that are not worker threads.
    package static let foreignCapacity = 256

    /// Indices are below this: worker indices first, then foreign ones.
    package static let capacity = WorkerThread.capacity + foreignCapacity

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
            ThreadIndex.release(Int(bitPattern: value) &- 1)
        }) == 0, "pthread_key_create failed")
        return key
    }()

    /// The calling thread's index (below ``capacity``), or `nil` when every foreign index is
    /// taken by a live thread.
    @inline(__always)
    package static var current: Int? {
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
