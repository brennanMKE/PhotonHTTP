#if canImport(Darwin)
package import Darwin
#elseif canImport(Glibc)
package import Glibc
#elseif canImport(Musl)
package import Musl
#endif

/// C library calls whose names collide with methods on our own types (`open`, `write`,
/// `close`, `accept`, …), so call sites cannot use the bare name and would otherwise spell
/// `Darwin.close`. One place picks Darwin, Glibc or Musl (#0154).
package enum Libc {
    @inline(__always) package static func open(_ path: UnsafePointer<CChar>, _ flags: Int32, _ mode: mode_t) -> Int32 {
        #if canImport(Darwin)
        Darwin.open(path, flags, mode)
        #elseif canImport(Glibc)
        Glibc.open(path, flags, mode)
        #else
        Musl.open(path, flags, mode)
        #endif
    }

    @inline(__always) package static func write(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(fd, buffer, count)
        #elseif canImport(Glibc)
        Glibc.write(fd, buffer, count)
        #else
        Musl.write(fd, buffer, count)
        #endif
    }

    @discardableResult
    @inline(__always) package static func close(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.close(fd)
        #elseif canImport(Glibc)
        Glibc.close(fd)
        #else
        Musl.close(fd)
        #endif
    }

    @inline(__always) package static func accept(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>?, _ length: UnsafeMutablePointer<socklen_t>?) -> Int32 {
        #if canImport(Darwin)
        Darwin.accept(fd, address, length)
        #elseif canImport(Glibc)
        Glibc.accept(fd, address, length)
        #else
        Musl.accept(fd, address, length)
        #endif
    }

    @inline(__always) package static func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
        #if canImport(Darwin)
        Darwin.connect(fd, address, length)
        #elseif canImport(Glibc)
        Glibc.connect(fd, address, length)
        #else
        Musl.connect(fd, address, length)
        #endif
    }

    @inline(__always) package static func listen(_ fd: Int32, _ backlog: Int32) -> Int32 {
        #if canImport(Darwin)
        Darwin.listen(fd, backlog)
        #elseif canImport(Glibc)
        Glibc.listen(fd, backlog)
        #else
        Musl.listen(fd, backlog)
        #endif
    }

    /// `SO_LINGER` value.
    package static func linger(seconds: Int32) -> linger {
        #if canImport(Darwin)
        Darwin.linger(l_onoff: 1, l_linger: seconds)
        #elseif canImport(Glibc)
        Glibc.linger(l_onoff: 1, l_linger: seconds)
        #else
        Musl.linger(l_onoff: 1, l_linger: seconds)
        #endif
    }

    /// Flags for `send`: `MSG_NOSIGNAL` where the platform has it (Linux), else 0 (Darwin uses
    /// the `SO_NOSIGPIPE` socket option instead).
    package static var sendNoSignal: Int32 {
        #if canImport(Darwin)
        0
        #else
        Int32(MSG_NOSIGNAL)
        #endif
    }

    /// Monotonic nanoseconds that do not advance while the machine sleeps
    /// (`CLOCK_UPTIME_RAW` on Darwin, `CLOCK_MONOTONIC` on Linux).
    @inline(__always) package static func uptimeNanoseconds() -> UInt64 {
        #if canImport(Darwin)
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        #else
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return UInt64(ts.tv_sec) &* 1_000_000_000 &+ UInt64(ts.tv_nsec)
        #endif
    }
}
