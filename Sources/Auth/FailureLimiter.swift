#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// Wall-clock seconds for token expiry and failure windows; injectable for tests.
public struct AuthClock: Sendable {
    let read: @Sendable () -> Int64

    public init(_ read: @escaping @Sendable () -> Int64) {
        self.read = read
    }

    /// Seconds since 1970 from `time()`.
    public static let system = AuthClock { Int64(time(nil)) }

    /// The current time in seconds since 1970.
    @inline(__always)
    public func now() -> Int64 { read() }
}

/// Limits failed authentication attempts per peer (#0093).
///
/// A fixed table of ``capacity`` buckets (rounded up to a power of two), indexed by a hash of
/// the peer's address: each counts failures in a window of ``window`` seconds. A peer with
/// ``maximumFailures`` failures in its window is refused (`429` with `Retry-After`) until the
/// window ends, before any password is hashed. The table never grows: peers whose addresses
/// hash to the same bucket share its count (a collision can only make limiting stricter), and
/// a bucket whose window has ended starts over.
///
/// ## No lock (#0207)
///
/// Each bucket is one atomic word: the failure count (16 bits, saturating) and the window's
/// start (the low 48 bits of the second). ``retryAfter(peer:now:)``, which runs on every
/// request to a protected path that carries credentials, is one relaxed load: it writes
/// nothing, so requests from different connections never wait on each other or bounce a
/// cache line. ``recordFailure(peer:now:)`` updates the word with a compare-and-swap, only on
/// a failed attempt. The limit is exact and server-wide (not per shard): a peer's failures on
/// every thread count against the same bucket.
public final class FailureLimiter: @unchecked Sendable {
    // @unchecked: `buckets` is only accessed through its atomics.
    /// Failures allowed per window.
    public let maximumFailures: Int
    /// Window length, seconds.
    public let window: Int64
    /// Number of buckets.
    public let capacity: Int
    /// `capacity` words: failures in the high 16 bits, the window start (seconds, low 48 bits)
    /// below.
    private let buckets: UnsafeMutablePointer<Atomic<UInt64>>

    private static let startBits: UInt64 = 48
    private static let startMask: UInt64 = (1 << startBits) - 1
    private static let maximumCount: UInt64 = 0xFFFF

    public init(maximumFailures: Int = 10, window: Int64 = 60, capacity: Int = 4096) {
        precondition(maximumFailures > 0 && window > 0 && capacity > 0)
        var size = 1
        while size < capacity { size <<= 1 }
        self.maximumFailures = min(maximumFailures, Int(Self.maximumCount))
        self.window = window
        self.capacity = size
        buckets = UnsafeMutableRawPointer.allocate(byteCount: size * MemoryLayout<Atomic<UInt64>>.stride, alignment: 128)
            .bindMemory(to: Atomic<UInt64>.self, capacity: size)
        for i in 0..<size { (buckets + i).initialize(to: Atomic(0)) }
    }

    deinit {
        buckets.deinitialize(count: capacity)
        buckets.deallocate()
    }

    /// A 64-bit FNV-1a of the peer's address text (port excluded), never 0.
    static func key(_ peer: String?) -> UInt64 {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in (peer ?? "").utf8 { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        return hash | 1
    }

    @inline(__always)
    private func bucket(_ peer: String?) -> UnsafeMutablePointer<Atomic<UInt64>> {
        buckets + (Int(truncatingIfNeeded: Self.key(peer)) & (capacity - 1))
    }

    /// Seconds from the window start stored in `word` to `now` (48-bit wrapping).
    @inline(__always)
    private static func elapsed(_ word: UInt64, _ now: Int64) -> Int64 {
        Int64(bitPattern: (UInt64(bitPattern: now) &- (word & startMask)) & startMask)
    }

    /// Seconds until `peer` may try again, or 0 when it is not blocked. One relaxed load.
    public func retryAfter(peer: String?, now: Int64) -> Int64 {
        let word = bucket(peer).pointee.load(ordering: .relaxed)
        guard word >> Self.startBits >= UInt64(maximumFailures) else { return 0 }
        let elapsed = Self.elapsed(word, now)
        return elapsed < window ? window - elapsed : 0
    }

    /// Counts a failure for `peer`.
    public func recordFailure(peer: String?, now: Int64) {
        let cell = bucket(peer)
        let start = UInt64(bitPattern: now) & Self.startMask
        var word = cell.pointee.load(ordering: .relaxed)
        while true {
            let failures = word >> Self.startBits
            let next: UInt64
            if failures == 0 || Self.elapsed(word, now) >= window {
                // A fresh window for whoever fails here next.
                next = 1 << Self.startBits | start
            } else {
                // Same peer, or another peer hashing here: the count is shared, so a collision
                // only makes limiting stricter for both.
                next = min(failures + 1, Self.maximumCount) << Self.startBits | (word & Self.startMask)
            }
            let (exchanged, original) = cell.pointee.compareExchange(
                expected: word, desired: next, ordering: .relaxed)
            if exchanged { return }
            word = original
        }
    }
}
