#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import HTTPCore
import Synchronization

/// Resolved files by raw request path, bounded and sharded (docs/ROADMAP.md §7, "memory-map
/// the file").
///
/// The shared table is a set of `Mutex`-guarded shards around dictionaries keyed by the 64-bit
/// FNV-1a hash of the path, so a lookup hashes the borrowed path bytes and allocates nothing; the
/// entry's own key is compared by the caller. An entry is served without touching the file system
/// for ``revalidationInterval``; the first request after that re-checks it (others keep getting
/// the cached entry meanwhile). When a shard is full, inserting evicts a random entry.
///
/// ## Per-thread front tables (#0173, #0193)
///
/// A popular file lives in one shard, so if every request took the shard's lock, every core
/// serving it would queue on that one lock (on Linux arm64 a contended `Mutex` spun in `wfe`
/// and was a third of the server's CPU time). So every thread that looks something up first
/// looks in its own front table (a row, ``ReaderThread``), which only that thread touches:
/// a hit takes no lock and writes nothing shared. That covers the event loops (``WorkerThread``,
/// epoll and kqueue) and every other thread too: Network.framework's queues (TLS and QUIC on
/// macOS), the ngtcp2 engine threads and the global pool.
///
/// A front entry keeps the `validatedAt` of the shard entry it was copied from, so it is never
/// served past the revalidation interval, exactly like the shard entry; after that the thread
/// goes to the shard once, which either refreshes the front entry or makes this thread the one
/// that revalidates. The shard lock is therefore taken on a miss, on a front-table eviction and
/// at most about once per interval per thread per file, never per request.
///
/// Why not a table published through an atomic pointer: a reader that loads a class reference
/// and retains it races with the writer releasing it, so it needs hazard pointers or epochs,
/// and a per-entry atomic `validatedAt` is itself a cache line every reader writes. Per-thread
/// rows need neither.
final class FileCache: @unchecked Sendable {
    // @unchecked: the shards are Mutexes; row `i` (and `rows[i]`) is touched only by the thread
    // that holds reader index `i` (``ReaderThread``), and by `deinit`.
    struct Slot {
        var validatedAt: UInt64
        let file: CachedFile
    }

    struct FrontSlot {
        var hash: UInt64 = 0
        var validatedAt: UInt64 = 0
        var file: CachedFile?
    }

    struct ShardState {
        var slots: [UInt64: Slot] = [:]
        /// Lookups that took this shard's lock (for tests: a front hit never counts).
        var lockedLookups = 0
    }

    /// Slots a front lookup probes from the hashed position.
    static let probe = 4

    final class Shard: Sendable {
        let state = Mutex(ShardState())
    }

    enum Lookup {
        case hit(CachedFile)
        /// Due for revalidation; this caller does it.
        case stale(CachedFile)
        case miss
    }

    let shards: [Shard]
    let shardMask: UInt64
    let capacityPerShard: Int
    let revalidationInterval: UInt64
    /// Front slots per row (a power of two).
    let rowSize: Int
    /// One lazily allocated row per ``ReaderThread`` index.
    private let rows: UnsafeMutablePointer<UnsafeMutablePointer<FrontSlot>?>

    init(maxEntries: Int, revalidationInterval interval: Duration) {
        let count = maxEntries >= 64 ? 16 : 1
        shards = (0..<count).map { _ in Shard() }
        shardMask = UInt64(count - 1)
        capacityPerShard = max(1, maxEntries / count)
        let (seconds, attoseconds) = interval.components
        revalidationInterval = UInt64(clamping: seconds) &* 1_000_000_000 &+ UInt64(clamping: attoseconds / 1_000_000_000)
        var size = 16
        while size < min(maxEntries, 1024) { size &<<= 1 }
        rowSize = size
        rows = .allocate(capacity: ReaderThread.capacity)
        rows.initialize(repeating: nil, count: ReaderThread.capacity)
    }

    @inline(__always)
    func shard(_ hash: UInt64) -> Shard {
        shards[Int(truncatingIfNeeded: (hash ^ (hash >> 32)) & shardMask)]
    }

    deinit {
        for i in 0..<ReaderThread.capacity {
            guard let row = rows[i] else { continue }
            row.deinitialize(count: rowSize)
            UnsafeMutableRawPointer(row).deallocate()
        }
        rows.deinitialize(count: ReaderThread.capacity)
        rows.deallocate()
    }

    /// The calling thread's row, allocated on its first lookup; `nil` only when the thread has
    /// no reader index (more live threads than ``ReaderThread/capacity``).
    @inline(__always)
    private func row() -> UnsafeMutablePointer<FrontSlot>? {
        guard let index = ReaderThread.current else { return nil }
        if let row = rows[index] { return row }
        return allocateRow(index)
    }

    @inline(never)
    private func allocateRow(_ index: Int) -> UnsafeMutablePointer<FrontSlot> {
        // Cache-line aligned, so rows of different threads never share a line.
        let raw = UnsafeMutableRawPointer.allocate(byteCount: rowSize * MemoryLayout<FrontSlot>.stride,
                                                   alignment: 128)
        let row = raw.bindMemory(to: FrontSlot.self, capacity: rowSize)
        row.initialize(repeating: FrontSlot(), count: rowSize)
        rows[index] = row
        return row
    }

    func lookup(_ hash: UInt64, now: UInt64) -> Lookup {
        let interval = revalidationInterval
        guard let row = row() else { return lockedLookup(hash, now: now).lookup }
        let mask = rowSize &- 1
        let base = Int(truncatingIfNeeded: hash) & mask
        // The slot to refill on a front miss: this hash's own expired slot, else an empty one,
        // else the one validated longest ago.
        var victim = base
        var victimAge = UInt64.max
        for i in 0..<Self.probe {
            let index = (base &+ i) & mask
            let slot = row + index
            guard let file = slot.pointee.file else {
                if victimAge != 0 { victim = index; victimAge = 0 }
                continue
            }
            if slot.pointee.hash == hash {
                if now &- slot.pointee.validatedAt < interval { return .hit(file) }
                victim = index
                break
            }
            if victimAge != 0, slot.pointee.validatedAt < victimAge {
                victim = index
                victimAge = slot.pointee.validatedAt
            }
        }
        let (lookup, validatedAt) = lockedLookup(hash, now: now)
        switch lookup {
        case .hit(let file):
            row[victim] = FrontSlot(hash: hash, validatedAt: validatedAt, file: file)
        case .stale, .miss:
            if row[victim].hash == hash { row[victim] = FrontSlot() }
        }
        return lookup
    }

    /// The shard lookup; also returns the entry's `validatedAt` for a hit.
    @inline(__always)
    private func lockedLookup(_ hash: UInt64, now: UInt64) -> (lookup: Lookup, validatedAt: UInt64) {
        let interval = revalidationInterval
        return shard(hash).state.withLock { state in
            state.lockedLookups &+= 1
            guard let slot = state.slots[hash] else { return (.miss, 0) }
            if now &- slot.validatedAt < interval { return (.hit(slot.file), slot.validatedAt) }
            state.slots[hash]!.validatedAt = now
            return (.stale(slot.file), 0)
        }
    }

    func insert(_ hash: UInt64, _ file: CachedFile, now: UInt64) {
        let capacity = capacityPerShard
        shard(hash).state.withLock { state in
            if state.slots[hash] == nil, state.slots.count >= capacity,
               let victim = state.slots.keys.randomElement() {
                state.slots.removeValue(forKey: victim)
            }
            state.slots[hash] = Slot(validatedAt: now, file: file)
        }
    }

    func remove(_ hash: UInt64) {
        shard(hash).state.withLock { _ = $0.slots.removeValue(forKey: hash) }
    }

    var count: Int {
        shards.reduce(0) { total, shard in total + shard.state.withLock { $0.slots.count } }
    }

    /// Lookups so far that took a shard lock (tests and diagnostics; not on the hit path).
    var lockedLookups: Int {
        shards.reduce(0) { total, shard in total + shard.state.withLock { $0.lockedLookups } }
    }

    /// 64-bit FNV-1a of `bytes`.
    @inline(__always)
    static func hash(_ bytes: Span<UInt8>) -> UInt64 {
        var value: UInt64 = 0xCBF2_9CE4_8422_2325
        for i in 0..<bytes.count {
            value = (value ^ UInt64(bytes[i])) &* 0x0000_0100_0000_01B3
        }
        return value
    }

    /// A cheap monotonic clock in nanoseconds (the coarse uptime clock on Darwin).
    @inline(__always)
    static func now() -> UInt64 {
        #if canImport(Darwin)
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW_APPROX)
        #else
        var time = timespec()
        clock_gettime(CLOCK_MONOTONIC_COARSE, &time)
        return UInt64(time.tv_sec) &* 1_000_000_000 &+ UInt64(time.tv_nsec)
        #endif
    }
}
