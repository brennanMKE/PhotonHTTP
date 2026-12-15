#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The index of the current thread among the server's worker threads, for state sharded per
/// worker without locks (docs/PERFORMANCE.md §1, #0173).
///
/// The BSD transport's event loops (epoll on Linux, kqueue on Apple platforms, #0192) run the
/// connection tasks (one loop per core), and each loop thread registers its index here. Code on
/// the request path can then keep a private slot per worker, touched only by the thread that
/// owns the index, instead of taking a shared lock on every request. Any other thread (the
/// global executor's pool, a timer, Network.framework's queues) gets `nil` and uses the shared
/// path.
public enum WorkerThread {
    /// Indices are below this.
    public static let capacity = 64

    private static let key: pthread_key_t = {
        var key = pthread_key_t()
        precondition(pthread_key_create(&key, nil) == 0, "pthread_key_create failed")
        return key
    }()

    /// The calling thread's worker index, or `nil` when it is not a worker thread.
    @inline(__always)
    public static var current: Int? {
        let value = Int(bitPattern: pthread_getspecific(key))
        return value == 0 ? nil : value &- 1
    }

    /// Makes the calling thread worker `index` (below ``capacity``) for the rest of its life.
    /// Each index must belong to one thread only.
    package static func register(_ index: Int) {
        precondition(index >= 0 && index < capacity, "worker index out of range")
        pthread_setspecific(key, UnsafeRawPointer(bitPattern: index + 1))
    }
}
