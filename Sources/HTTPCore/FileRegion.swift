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
    /// A region longer than ``FileRegion/inlineReadLimit`` is read on ``BlockingPool/shared``
    /// in pieces of at least ``FileRegion/blockingReadSize`` (#0205); shorter ones are read
    /// inline. Memory stays bounded by one piece regardless of the region's length, and each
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
    /// read on ``BlockingPool/shared`` (#0205). A short region is usually in the page cache
    /// (and small static files are served from memory anyway), so a hand-off would cost more
    /// than the read; a long one is where a cold disk read stalls an event loop.
    public static let inlineReadLimit: Int64 = 256 * 1024

    /// Smallest read size for a region read on the blocking pool, so a hand-off moves a
    /// reasonable amount of data.
    public static let blockingReadSize = 128 * 1024

    /// Whether reads of this region run on the blocking pool.
    @inlinable
    public var readsOnBlockingPool: Bool { length > Self.inlineReadLimit }

    /// The size to read at a time: `chunkSize`, or at least ``blockingReadSize`` when reads go
    /// to the blocking pool.
    @inlinable
    public func readSize(chunkSize: Int) -> Int {
        readsOnBlockingPool ? Swift.max(chunkSize, Self.blockingReadSize) : chunkSize
    }

    /// Clears `buffer` and reads `count` (> 0) bytes at absolute file offset `offset` into it
    /// with `pread`: inline for a short region, on ``BlockingPool/shared`` for a long one
    /// (``readsOnBlockingPool``). Returns the count read (> 0).
    ///
    /// - Throws: ``TransportError/fileReadFailed(errno:)`` if `pread` fails,
    ///   ``TransportError/unexpectedEndOfFile`` at end of file.
    public func read(at offset: Int64, count: Int, into buffer: inout ByteBuffer) async throws(TransportError) -> Int {
        let fd = file.rawValue
        buffer.clear()
        let result: Int
        if readsOnBlockingPool {
            result = await buffer.withUnsafeMutableWritableBytes(minimumWritableBytes: count, on: BlockingPool.shared) {
                tail in withExtendedLifetime(file) { Self.pread(fd, tail, count, offset) }
            }
        } else {
            result = buffer.withUnsafeMutableWritableBytes(minimumWritableBytes: count) { Self.pread(fd, $0, count, offset) }
        }
        if result < 0 { throw .fileReadFailed(errno: Int32(-result)) }
        if result == 0 { throw .unexpectedEndOfFile }
        buffer.commitWritten(result)
        return result
    }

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
