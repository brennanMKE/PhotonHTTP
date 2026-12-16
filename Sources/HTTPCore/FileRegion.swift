#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// An open file descriptor that is closed when the last reference goes away.
///
/// A ``FileRegion`` keeps its file alive until the response that carries it has been sent, so
/// a region can outlive the handler that opened it without leaking or double-closing the
/// descriptor. Reads use `pread`, which takes an explicit offset and never moves the shared file
/// position, so one descriptor can serve concurrent regions.
public final class OwnedFileDescriptor: Sendable {
    /// The POSIX file descriptor. Do not close it; the object does.
    public let rawValue: Int32

    /// Takes ownership of `rawValue`, which is closed on deinit.
    public init(takingOwnershipOf rawValue: Int32) {
        precondition(rawValue >= 0, "invalid file descriptor \(rawValue)")
        self.rawValue = rawValue
    }

    /// Opens `path` read-only (with `O_CLOEXEC`).
    public static func openForReading(path: String) throws(TransportError) -> OwnedFileDescriptor {
        let fd = path.withCString { open($0, O_RDONLY | O_CLOEXEC) }
        guard fd >= 0 else { throw .fileOpenFailed(errno: errno) }
        return OwnedFileDescriptor(takingOwnershipOf: fd)
    }

    /// The file's current size in bytes (`fstat`).
    public func size() throws(TransportError) -> Int64 {
        var info = stat()
        guard fstat(rawValue, &info) == 0 else { throw .fileOpenFailed(errno: errno) }
        return Int64(info.st_size)
    }

    deinit {
        _ = close(rawValue)
    }
}

/// A byte range of an open file, sent with ``ByteStreamTransport/sendFile(_:)``
/// (docs/ROADMAP.md §5.2; `HTTPResponseBody.file`).
public struct FileRegion: Sendable {
    /// The file; kept open while the region exists.
    public let file: OwnedFileDescriptor
    /// Offset of the first byte to send.
    public let offset: Int64
    /// Number of bytes to send.
    public let length: Int64

    /// Default read size for the chunked `pread` fallback: large enough to amortise a send per
    /// chunk, small enough that a large file never occupies more than one chunk of memory.
    public static let defaultChunkSize = 64 * 1024

    public init(file: OwnedFileDescriptor, offset: Int64 = 0, length: Int64) {
        precondition(offset >= 0 && length >= 0, "FileRegion offset and length must not be negative")
        self.file = file
        self.offset = offset
        self.length = length
    }

    /// The whole file, sized with `fstat`.
    public static func entireFile(_ file: OwnedFileDescriptor) throws(TransportError) -> FileRegion {
        FileRegion(file: file, offset: 0, length: try file.size())
    }
}

extension ByteStreamTransport {
    /// Default ``ByteStreamTransport/sendFile(_:)``: ``sendFileByReading(_:chunkSize:)`` with
    /// ``FileRegion/defaultChunkSize``.
    public func sendFile(_ region: FileRegion) async throws {
        try await sendFileByReading(region, chunkSize: FileRegion.defaultChunkSize)
    }

    /// Sends `region` by reading at most `chunkSize` bytes at a time with `pread` into one
    /// reusable buffer and sending each chunk with `send(_:endOfStream: false)`.
    ///
    /// A region longer than ``FileRegion/inlineReadLimit`` is read in pieces of at least
    /// ``FileRegion/blockingReadSize``, inline when the piece is in the page cache and on
    /// ``BlockingPool/shared`` only when it is not (#0205, #0207; see
    /// ``FileRegion/read(at:count:into:)``); shorter ones are read inline. Memory stays bounded by one piece regardless of the region's length, and each
    /// `send` applies the transport's backpressure. Checks for cancellation between pieces.
    ///
    /// - Throws: ``TransportError/fileReadFailed(errno:)`` if `pread` fails,
    ///   ``TransportError/unexpectedEndOfFile`` if the file is shorter than the region, any error
    ///   from `send`, or `CancellationError`.
    public func sendFileByReading(_ region: FileRegion, chunkSize: Int) async throws {
        precondition(chunkSize > 0, "chunkSize must be positive")
        var remaining = region.length
        guard remaining > 0 else { return }
        var offset = region.offset
        let pieceSize = region.readSize(chunkSize: chunkSize)
        var buffer = ByteBuffer(capacity: Int(min(Int64(pieceSize), remaining)))
        while remaining > 0 {
            try Task.checkCancellation()
            let want = Int(min(Int64(pieceSize), remaining))
            let read = try await region.read(at: offset, count: want, into: &buffer)
            try await send(buffer, endOfStream: false)
            offset += Int64(read)
            remaining -= Int64(read)
        }
    }
}

extension FileRegion {
    /// Regions up to this many bytes are read inline on the calling thread; longer ones are
    /// read on ``BlockingPool/shared`` when the data is not in the page cache (#0205, #0207).
    /// A short region is usually in the page cache (and small static files are served from
    /// memory anyway), so a hand-off would cost more than the read; a long one is where a cold
    /// disk read stalls an event loop.
    public static let inlineReadLimit: Int64 = 256 * 1024

    /// Smallest read size for a region read on the blocking pool, so a hand-off moves a
    /// reasonable amount of data.
    public static let blockingReadSize = 128 * 1024

    /// Whether reads of this region may run on the blocking pool (when not in the page cache).
    @inlinable
    public var readsOnBlockingPool: Bool { length > Self.inlineReadLimit }

    /// The size to read at a time: `chunkSize`, or at least ``blockingReadSize`` when reads go
    /// to the blocking pool.
    @inlinable
    public func readSize(chunkSize: Int) -> Int {
        readsOnBlockingPool ? Swift.max(chunkSize, Self.blockingReadSize) : chunkSize
    }

    /// Clears `buffer` and reads `count` (> 0) bytes at absolute file offset `offset` into it
    /// with `pread`. Returns the count read (> 0), which may be less than `count`.
    ///
    /// A short region is read inline. For a long one (``readsOnBlockingPool``) only a piece that
    /// may have to wait for the disk goes to ``BlockingPool/shared`` (the approved misses-only
    /// exception of #0205); a page-cache hit is read inline, with no hand-off and no shared lock
    /// (#0207):
    ///
    /// - **Linux:** `preadv2(..., RWF_NOWAIT)` first. It returns what the page cache holds
    ///   (possibly a short read) and fails with `EAGAIN` instead of waiting for I/O; only then
    ///   does the piece go to the pool. A file system without `RWF_NOWAIT` (`EOPNOTSUPP`) uses
    ///   the per-thread record below.
    /// - **Apple platforms** have no `RWF_NOWAIT`, and `mincore` needs a mapping of the file:
    ///   an `mmap` and `munmap` per piece take the process-wide VM map lock, a shared kernel
    ///   lock on every read, which is what this avoids. Instead each thread remembers, in its
    ///   own row (``ThreadIndex``), the byte ranges of the descriptors it read through the pool
    ///   in the last ``RecentReads/window``: a piece inside such a range was just read into the
    ///   page cache and is read inline. The first pass over a file on a thread goes to the
    ///   pool; repeats are inline. A range that memory pressure evicted meanwhile blocks one
    ///   inline read; correctness never depends on the guess.
    ///
    /// - Throws: ``TransportError/fileReadFailed(errno:)`` if `pread` fails,
    ///   ``TransportError/unexpectedEndOfFile`` at end of file.
    public func read(at offset: Int64, count: Int, into buffer: inout ByteBuffer) async throws(TransportError) -> Int {
        let fd = file.rawValue
        buffer.clear()
        var result: Int
        if readsOnBlockingPool {
            let file = file
            result = buffer.withUnsafeMutableWritableBytes(minimumWritableBytes: count) {
                Self.readIfCached(file, $0, count, offset)
            }
            if result == Self.wouldBlock {
                result = await buffer.withUnsafeMutableWritableBytes(minimumWritableBytes: count, on: BlockingPool.shared) {
                    tail in withExtendedLifetime(file) { Self.pread(fd, tail, count, offset) }
                }
                if result > 0 { RecentReads.record(file, offset: offset, count: result) }
            }
        } else {
            result = buffer.withUnsafeMutableWritableBytes(minimumWritableBytes: count) { Self.pread(fd, $0, count, offset) }
        }
        if result < 0 { throw .fileReadFailed(errno: Int32(-result)) }
        if result == 0 { throw .unexpectedEndOfFile }
        buffer.commitWritten(result)
        return result
    }

    /// ``readIfCached(_:_:_:_:)``'s answer when the read could wait for the disk.
    @usableFromInline
    package static let wouldBlock = Int.min

    /// Reads inline only what will not wait for the disk: the count read, `-errno`, or
    /// ``wouldBlock`` (then nothing was read).
    @usableFromInline
    package static func readIfCached(_ file: OwnedFileDescriptor, _ tail: UnsafeMutableRawBufferPointer, _ count: Int,
                             _ offset: Int64) -> Int {
        #if os(Linux)
        var vector = iovec(iov_base: tail.baseAddress, iov_len: count)
        while let preadv2 = Self.preadv2 {
            let n = preadv2(file.rawValue, &vector, 1, off_t(offset), Self.rwfNoWait)
            if n >= 0 { return n }
            switch errno {
            case EINTR: continue
            case EAGAIN: return wouldBlock
            case EOPNOTSUPP, EINVAL, ENOSYS: break   // no RWF_NOWAIT here: guess as on Darwin
            default: return -Int(errno)
            }
            break
        }
        #endif
        guard RecentReads.covers(file, offset: offset, count: count) else { return wouldBlock }
        return Self.pread(file.rawValue, tail, count, offset)
    }

    #if os(Linux)
    /// `RWF_NOWAIT` (linux/fs.h): fail with `EAGAIN` rather than wait for I/O.
    static let rwfNoWait: Int32 = 0x0000_0008

    typealias PReadV2 = @convention(c) (Int32, UnsafePointer<iovec>?, Int32, off_t, Int32) -> Int

    /// glibc's `preadv2` (2.26+), looked up once: Swift's Glibc module does not import it
    /// (it is declared only under `_GNU_SOURCE`). `nil` without it: the per-thread guess.
    nonisolated(unsafe) static let preadv2: PReadV2? = {
        guard let handle = dlopen(nil, RTLD_NOW), let symbol = dlsym(handle, "preadv2") else { return nil }
        return unsafeBitCast(symbol, to: PReadV2.self)
    }()
    #endif

    /// `pread` retried on `EINTR`; the count read, or `-errno`.
    @usableFromInline
    static func pread(_ fd: Int32, _ tail: UnsafeMutableRawBufferPointer, _ count: Int, _ offset: Int64) -> Int {
        while true {
            #if canImport(Darwin)
            let n = Darwin.pread(fd, tail.baseAddress, count, off_t(offset))
            #elseif canImport(Glibc)
            let n = Glibc.pread(fd, tail.baseAddress, count, off_t(offset))
            #else
            let n = Musl.pread(fd, tail.baseAddress, count, off_t(offset))
            #endif
            if n >= 0 { return n }
            if errno != EINTR { return -Int(errno) }
        }
    }
}

/// Byte ranges of open files that the calling thread read through the blocking pool recently,
/// so a repeat read of the same range (now in the page cache) runs inline (#0207). One small
/// row per ``ThreadIndex``, touched only by its thread: no lock, nothing shared. Used on Apple
/// platforms, and on Linux file systems without `RWF_NOWAIT`.
///
/// Keyed by the descriptor object and number. A descriptor freed and another allocated at the
/// same address with the same number within ``window`` could inherit a range: the cost is one
/// inline read that may wait for the disk, never a wrong byte.
package enum RecentReads {
    struct Entry {
        var file: UInt = 0
        var fd: Int32 = -1
        var start: Int64 = 0
        var end: Int64 = 0
        var at: UInt64 = 0
    }

    /// Files remembered per thread.
    static let ways = 8
    /// How long a range read through the pool counts as in the page cache.
    package static let window: UInt64 = 30_000_000_000

    /// One lazily allocated row per ``ThreadIndex``, written only by its thread.
    nonisolated(unsafe) private static let rows: UnsafeMutablePointer<UnsafeMutablePointer<Entry>?> = {
        let rows = UnsafeMutablePointer<UnsafeMutablePointer<Entry>?>.allocate(capacity: ThreadIndex.capacity)
        rows.initialize(repeating: nil, count: ThreadIndex.capacity)
        return rows
    }()

    @inline(__always)
    private static func row() -> UnsafeMutablePointer<Entry>? {
        guard let index = ThreadIndex.current else { return nil }
        if let row = rows[index] { return row }
        // Cache-line aligned, so rows of different threads never share a line.
        let row = UnsafeMutableRawPointer.allocate(byteCount: ways * MemoryLayout<Entry>.stride, alignment: 128)
            .bindMemory(to: Entry.self, capacity: ways)
        row.initialize(repeating: Entry(), count: ways)
        rows[index] = row
        return row
    }

    @inline(__always)
    private static func key(_ file: OwnedFileDescriptor) -> UInt {
        UInt(bitPattern: ObjectIdentifier(file))
    }

    /// Whether this thread read `offset..<offset + count` of `file` through the pool within
    /// ``window`` (and refreshes the entry when it did).
    package static func covers(_ file: OwnedFileDescriptor, offset: Int64, count: Int) -> Bool {
        guard let row = row() else { return false }
        let key = key(file), fd = file.rawValue
        let now = Libc.uptimeNanoseconds()
        for i in 0..<ways where row[i].file == key && row[i].fd == fd {
            guard now &- row[i].at < window, offset >= row[i].start, offset + Int64(count) <= row[i].end else { return false }
            row[i].at = now
            return true
        }
        return false
    }

    /// Records that this thread read `offset..<offset + count` of `file` through the pool.
    package static func record(_ file: OwnedFileDescriptor, offset: Int64, count: Int) {
        guard let row = row() else { return }
        let key = key(file), fd = file.rawValue
        let now = Libc.uptimeNanoseconds()
        let end = offset + Int64(count)
        var victim = 0
        for i in 0..<ways {
            if row[i].file == key && row[i].fd == fd {
                if now &- row[i].at < window, offset <= row[i].end, end >= row[i].start {
                    row[i].start = Swift.min(row[i].start, offset)
                    row[i].end = Swift.max(row[i].end, end)
                } else {
                    row[i].start = offset
                    row[i].end = end
                }
                row[i].at = now
                return
            }
            if row[i].at < row[victim].at { victim = i }
        }
        row[victim] = Entry(file: key, fd: fd, start: offset, end: end, at: now)
    }
}
