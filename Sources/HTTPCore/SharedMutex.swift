#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// A lock for state that every core touches, where contention is normal (#0173): the shared
/// timer and the event loop's run queue. M20 removes these uses; the shutdown signal, reload
/// counts and listener slots are per shard now (#0190, ``PerShard``).
///
/// On Linux, Swift's `Mutex` waits for a contended lock by spinning in `wfe` on arm64; with no
/// armed monitor each `wfe` lasts until the 100 µs timer event, so one contended acquisition
/// can burn milliseconds of CPU. On a Raspberry Pi 5 two such locks taken per connection were
/// over half the server's CPU with `Connection: close`. There this type is a glibc adaptive
/// `pthread_mutex_t` (a short spin, then the kernel). On Apple platforms it is a `Mutex`.
///
/// Like `Mutex`: critical sections must be short and must not suspend.
package final class SharedMutex<Value: ~Copyable>: @unchecked Sendable {
    // @unchecked: `value` is only touched with `mutex` held.
    #if canImport(Darwin)
    private let mutex: Mutex<Value>

    package init(_ value: consuming sending Value) {
        mutex = Mutex(value)
    }

    @inline(__always)
    package func withLock<Result: ~Copyable, E: Error>(
        _ body: (inout sending Value) throws(E) -> sending Result
    ) throws(E) -> sending Result {
        try mutex.withLock(body)
    }
    #else
    private let mutex: UnsafeMutablePointer<pthread_mutex_t>
    private var value: Value

    package init(_ value: consuming sending Value) {
        self.value = value
        mutex = .allocate(capacity: 1)
        var attributes = pthread_mutexattr_t()
        pthread_mutexattr_init(&attributes)
        #if canImport(Glibc)
        pthread_mutexattr_settype(&attributes, Int32(PTHREAD_MUTEX_ADAPTIVE_NP))
        #endif
        pthread_mutex_init(mutex, &attributes)
        pthread_mutexattr_destroy(&attributes)
    }

    deinit {
        pthread_mutex_destroy(mutex)
        mutex.deallocate()
    }

    @inline(__always)
    package func withLock<Result: ~Copyable, E: Error>(
        _ body: (inout sending Value) throws(E) -> sending Result
    ) throws(E) -> sending Result {
        pthread_mutex_lock(mutex)
        defer { pthread_mutex_unlock(mutex) }
        return try body(&value)
    }
    #endif
}
