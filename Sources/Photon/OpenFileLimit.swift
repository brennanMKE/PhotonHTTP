#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The process's limit on open descriptors (#0261). Every connection holds one and a proxied
/// one holds two, so the usual soft limit (1024 on Linux, 256 in many macOS launches) is
/// reached well before `maxConnections`.
enum OpenFileLimit {
    /// Enough for `maxConnections` in the tens of thousands, proxied.
    static let target: UInt64 = 65536

    /// The soft limit to ask for, or `nil` when the current one is already as high as it can or
    /// needs to be.
    static func wanted(soft: UInt64, hard: UInt64) -> UInt64? {
        let limit = min(hard, target)
        return limit > soft ? limit : nil
    }

    /// Raises the soft limit to ``target``, or to the hard limit when that is lower. Not an
    /// error when the system refuses: the server runs with the limit it was given.
    static func raise() {
        var limits = rlimit()
        #if canImport(Glibc)
        let resource = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        #else
        let resource = RLIMIT_NOFILE
        #endif
        guard getrlimit(resource, &limits) == 0,
              let wanted = wanted(soft: UInt64(limits.rlim_cur), hard: UInt64(limits.rlim_max)) else { return }
        limits.rlim_cur = rlim_t(wanted)
        if setrlimit(resource, &limits) == 0 { return }
        #if canImport(Darwin)
        // macOS refuses more than `kern.maxfilesperproc`; OPEN_MAX always works.
        guard wanted > UInt64(OPEN_MAX) else { return }
        limits.rlim_cur = rlim_t(OPEN_MAX)
        _ = setrlimit(resource, &limits)
        #endif
    }
}
