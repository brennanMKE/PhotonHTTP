import Foundation

/// What one `h3load` run does (#0218).
struct H3LoadOptions: Sendable {
    /// Numeric loopback address of the server.
    var host = "127.0.0.1"
    var port: UInt16 = 443
    var path = "/"
    /// Total connections, spread over the threads.
    var connections = 16
    /// Worker threads; 0 picks min(connections, 4).
    var threads = 0
    /// Requests in flight per connection (streams in parallel). Reuse mode only.
    var parallel = 1
    /// One request per QUIC connection: full handshake, one GET, CONNECTION_CLOSE.
    var newConnection = false
    /// Resume TLS sessions (#0223): each worker offers the newest session ticket it received
    /// on every connection it opens, as a browser does when it reconnects.
    var resume = false
    /// Seconds to issue requests. Requests still in flight at the end are not counted.
    var duration = 10.0
    /// Stop after this many requests instead (every one must finish within `grace` after
    /// `duration`, or counts as a timeout).
    var requests: Int?
    var grace = 5.0
    /// TLS key-exchange groups (OpenSSL list syntax), or OpenSSL's default (X25519MLKEM768
    /// first in OpenSSL 3.5, as current browsers send).
    var tlsGroups: String?
    /// Print one line to stderr for every request that took 900 ms or more (#0221): the
    /// client port, when the first datagram from the server arrived, datagrams sent and
    /// received, failed sends. For matching a stall against a server-side trace.
    var logSlow = false

    var effectiveThreads: Int { max(1, min(connections, threads > 0 ? threads : 4)) }
}

/// Per-worker tallies, merged once after the run.
struct H3WorkerStats: Sendable {
    /// Nanoseconds per request: from opening the stream (reuse) or from opening the connection
    /// (new connection: handshake included) to the response's FIN.
    var latencies: [Double] = []
    var requests = 0
    var bodyBytes = 0
    var connectionsOpened = 0
    var handshakes = 0
    /// Handshakes that resumed a TLS session (`--resume`).
    var resumed = 0
    /// Datagrams the client sent and received (#0223: what the server's syscalls answer).
    var datagramsSent = 0
    var datagramsReceived = 0
    var statusCounts: [Int: Int] = [:]
    var errors: [String: Int] = [:]
    var inFlightAtEnd = 0

    mutating func merge(_ other: H3WorkerStats) {
        latencies += other.latencies
        requests += other.requests
        bodyBytes += other.bodyBytes
        connectionsOpened += other.connectionsOpened
        handshakes += other.handshakes
        resumed += other.resumed
        datagramsSent += other.datagramsSent
        datagramsReceived += other.datagramsReceived
        statusCounts.merge(other.statusCounts, uniquingKeysWith: +)
        errors.merge(other.errors, uniquingKeysWith: +)
        inFlightAtEnd += other.inFlightAtEnd
    }
}

/// The result, in a JSON shape close to oha's (`summary`, `latencyPercentiles` in seconds,
/// `statusCodeDistribution`, `errorDistribution`) so scripts read both the same way, plus the
/// client's own cost (`client`).
struct H3LoadResult: Codable, Sendable {
    struct Summary: Codable, Sendable {
        var requestsPerSec: Double
        /// Seconds the requests counted were issued in.
        var total: Double
        var successRate: Double
        var sizePerRequest: Int?
    }

    struct Percentiles: Codable, Sendable {
        var p50: Double
        var p90: Double
        var p99: Double
        var p999: Double
        var max: Double
        var mean: Double
        /// Requests that took 900 ms or more: a lost first-flight datagram waits out the
        /// Initial PTO, about 1 s (#0219).
        var slow: Int

        enum CodingKeys: String, CodingKey {
            case p50, p90, p99, p999 = "p99.9", max, mean, slow
        }
    }

    struct Client: Codable, Sendable {
        var threads: Int
        var connections: Int
        var parallel: Int
        var newConnection: Bool
        var requests: Int
        var connectionsOpened: Int
        var handshakes: Int
        /// Handshakes that resumed a TLS session (`--resume`, #0223).
        var resumed: Int
        /// Datagrams the client sent and received over the run.
        var datagramsSent: Int
        var datagramsReceived: Int
        var inFlightAtEnd: Int
        /// getrusage(RUSAGE_SELF) over the run: every client thread.
        var cpuUserSeconds: Double
        var cpuSystemSeconds: Double
        var cpuMicrosPerRequest: Double
    }

    var tool = "sws-bench h3load"
    var url: String
    var summary: Summary
    var latencyPercentiles: Percentiles?
    var statusCodeDistribution: [String: Int]
    var errorDistribution: [String: Int]
    var client: Client
}

enum H3LoadClient {
    /// Whether this build has the ngtcp2 client (macOS `--traits default,NGTCP2`).
    static var isAvailable: Bool {
        #if canImport(CNGTCP2) && ((os(Linux) && HTTP3) || NGTCP2)
        true
        #else
        false
        #endif
    }

    static func makeResult(_ stats: H3WorkerStats, options: H3LoadOptions, elapsed: Double,
                           user: Double, system: Double) -> H3LoadResult {
        let latency = Summary(stats.latencies).map { summary -> H3LoadResult.Percentiles in
            let sorted = stats.latencies.sorted()
            return H3LoadResult.Percentiles(
                p50: summary.median / 1e9, p90: summary.p90 / 1e9, p99: summary.p99 / 1e9,
                p999: Stats.percentile(sorted: sorted, 99.9) / 1e9, max: summary.max / 1e9, mean: summary.mean / 1e9,
                slow: sorted.count - (sorted.firstIndex { $0 >= 900e6 } ?? sorted.count))
        }
        var statuses: [String: Int] = [:]
        for (status, count) in stats.statusCounts { statuses[String(status)] = count }
        let errors = stats.errors.values.reduce(0, +)
        let attempted = stats.requests + errors
        let host = options.host.contains(":") ? "[\(options.host)]" : options.host
        return H3LoadResult(
            url: "https://\(host):\(options.port)\(options.path)",
            summary: .init(requestsPerSec: elapsed > 0 ? Double(stats.requests) / elapsed : 0, total: elapsed,
                           successRate: attempted > 0 ? Double(stats.requests) / Double(attempted) : 0,
                           sizePerRequest: stats.requests > 0 ? stats.bodyBytes / stats.requests : nil),
            latencyPercentiles: latency,
            statusCodeDistribution: statuses,
            errorDistribution: stats.errors,
            client: .init(threads: options.effectiveThreads, connections: options.connections, parallel: options.parallel,
                          newConnection: options.newConnection, requests: stats.requests,
                          connectionsOpened: stats.connectionsOpened, handshakes: stats.handshakes,
                          resumed: stats.resumed, datagramsSent: stats.datagramsSent,
                          datagramsReceived: stats.datagramsReceived,
                          inFlightAtEnd: stats.inFlightAtEnd,
                          cpuUserSeconds: user, cpuSystemSeconds: system,
                          cpuMicrosPerRequest: stats.requests > 0 ? (user + system) * 1e6 / Double(stats.requests) : 0))
    }
}

#if canImport(CNGTCP2) && ((os(Linux) && HTTP3) || NGTCP2)
import CNGTCP2
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

extension H3LoadClient {
    enum Failure: Error, CustomStringConvertible {
        case unavailable(String)
        case address(String)

        var description: String {
            switch self {
            case .unavailable(let reason): reason
            case .address(let host): "'\(host)' is not a numeric loopback address (127.0.0.0/8 or ::1)"
            }
        }
    }

    /// Runs the load: one thread per worker, each with its own sockets, ngtcp2 connections and
    /// poll loop; nothing is shared between workers until their stats are merged at the end.
    static func run(_ options: H3LoadOptions) throws -> H3LoadResult {
        guard photon_quic_global_init() == 0 else { throw Failure.unavailable("ngtcp2/OpenSSL 3.5 QUIC is unavailable") }
        guard let remote = loopbackAddress(options.host, port: options.port) else { throw Failure.address(options.host) }
        let threads = options.effectiveThreads
        let authority = (options.host.contains(":") ? "[\(options.host)]" : options.host) + ":\(options.port)"
        let request = H3LoadWire.request(authority: authority, path: options.path)

        let now = photon_quic_now()
        let deadline = now + UInt64(options.duration * 1e9)
        let hardStop = deadline + UInt64(options.grace * 1e9)
        var workers: [H3Worker] = []
        let slotCounts = (0..<threads).map { options.connections / threads + ($0 < options.connections % threads ? 1 : 0) }
        var budgets = slotCounts.map { _ in Int.max }
        if let total = options.requests {
            budgets = slotCounts.map { total * $0 / options.connections }
            for index in 0..<(total - budgets.reduce(0, +)) { budgets[index % threads] += 1 }
        }
        for index in 0..<threads {
            let slots = slotCounts[index]
            let budget = budgets[index]
            guard let worker = H3Worker(options: options, slots: slots, remote: remote, request: request,
                                        budget: budget, deadline: deadline, hardStop: hardStop) else {
                throw Failure.unavailable("cannot create a QUIC client TLS context (check --tls-groups)")
            }
            workers.append(worker)
        }

        let before = cpuTimes()
        let started = photon_quic_now()
        var handles: [pthread_t] = []
        for worker in workers {
            guard let thread = start(worker) else {
                worker.stats.errors["thread", default: 0] += 1
                continue
            }
            handles.append(thread)
        }
        for handle in handles { pthread_join(handle, nil) }
        let ended = photon_quic_now()
        let after = cpuTimes()

        var total = H3WorkerStats()
        for worker in workers { total.merge(worker.stats) }
        let elapsed = options.requests == nil ? options.duration : Double(ended - started) / 1e9
        return makeResult(total, options: options, elapsed: elapsed,
                          user: after.user - before.user, system: after.system - before.system)
    }

    /// Runs `worker` on a new thread of its own.
    private static func start(_ worker: H3Worker) -> pthread_t? {
        let context = Unmanaged.passRetained(worker).toOpaque()
        #if canImport(Glibc)
        var thread = pthread_t()
        let rv = pthread_create(&thread, nil, { context in
            Unmanaged<H3Worker>.fromOpaque(context!).takeRetainedValue().run()
            return nil
        }, context)
        #else
        var made: pthread_t?
        let rv = pthread_create(&made, nil, { context in
            Unmanaged<H3Worker>.fromOpaque(context).takeRetainedValue().run()
            return nil
        }, context)
        let thread = made
        #endif
        guard rv == 0 else {
            Unmanaged<H3Worker>.fromOpaque(context).release()
            return nil
        }
        return thread
    }

    private static func cpuTimes() -> (user: Double, system: Double) {
        var usage = rusage()
        #if canImport(Glibc)
        getrusage(RUSAGE_SELF.rawValue, &usage)
        #else
        getrusage(RUSAGE_SELF, &usage)
        #endif
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return (seconds(usage.ru_utime), seconds(usage.ru_stime))
    }

    /// The server's address, if `host` is numeric loopback (the client never leaves it: no
    /// Local Network prompt, AGENTS.md).
    static func loopbackAddress(_ host: String, port: UInt16) -> sockaddr_storage? {
        var storage = sockaddr_storage()
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            guard UInt32(bigEndian: v4.s_addr) >> 24 == 127 else { return nil }
            withUnsafeMutableBytes(of: &storage) { raw in
                let address = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self)
                #if !canImport(Glibc)
                address.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif
                address.pointee.sin_family = sa_family_t(AF_INET)
                address.pointee.sin_port = port.bigEndian
                address.pointee.sin_addr = v4
            }
            return storage
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let loopback = withUnsafeBytes(of: &v6) { $0.elementsEqual([UInt8](repeating: 0, count: 15) + [1]) }
            guard loopback else { return nil }
            withUnsafeMutableBytes(of: &storage) { raw in
                let address = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in6.self)
                #if !canImport(Glibc)
                address.pointee.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
                #endif
                address.pointee.sin6_family = sa_family_t(AF_INET6)
                address.pointee.sin6_port = port.bigEndian
                address.pointee.sin6_addr = v6
            }
            return storage
        }
        return nil
    }
}

/// One request stream of a connection.
private struct H3RequestStream {
    var id: Int64 = -1
    var started: UInt64 = 0
    /// Bytes of the request already handed to ngtcp2.
    var sent = 0
    var parser = H3ResponseParser()
}

/// One client connection slot: a connected UDP socket and its ngtcp2 connection, reopened when
/// it ends (every request with `--new-connection`). Confined to its worker's thread.
final class H3Slot {
    unowned let worker: H3Worker
    var fd: Int32 = -1
    var quic: OpaquePointer?
    var conn: OpaquePointer?
    let local = UnsafeMutablePointer<sockaddr_storage>.allocate(capacity: 1)
    let remote = UnsafeMutablePointer<sockaddr_storage>.allocate(capacity: 1)
    var path = ngtcp2_path()
    var expiry = UInt64.max
    var opened: UInt64 = 0
    var retryAt: UInt64 = 0
    var handshakeDone = false
    var controlID: Int64 = -1
    var controlSent = 0
    /// New-connection mode: the request this connection was opened for is reserved.
    var reserved = false
    /// New-connection mode: the response arrived; close and reopen.
    var finished = false
    var wantsStream = false
    /// Received packets or granted credit that need an answer (acknowledgements, MAX_DATA).
    var needsFlush = false
    /// `--log-slow` (#0221): this connection's datagrams, when the first from the server
    /// arrived and when the handshake completed (0: not yet).
    var datagramsSent = 0
    var datagramsReceived = 0
    var sendsFailed = 0
    var lastSendError: Int32 = 0
    var firstReceived: UInt64 = 0
    var handshakeAt: UInt64 = 0
    fileprivate var streams: [H3RequestStream]

    init(worker: H3Worker, parallel: Int) {
        self.worker = worker
        streams = Array(repeating: H3RequestStream(), count: parallel)
    }

    deinit {
        local.deallocate()
        remote.deallocate()
    }

    var activeRequests: Int {
        var count = 0
        for stream in streams where stream.id >= 0 { count += 1 }
        return count
    }
}

/// One worker thread's connections and poll loop.
final class H3Worker {
    let options: H3LoadOptions
    let remoteAddress: sockaddr_storage
    let sslContext: OpaquePointer
    let request: UnsafeMutableBufferPointer<UInt8>
    let control: UnsafeMutableBufferPointer<UInt8>
    let receiveBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 65_536)
    let sendBuffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: 65_536)
    var slots: [H3Slot] = []
    var stats = H3WorkerStats()
    var statusCounts = [Int](repeating: 0, count: 600)
    var budget: Int
    var inFlight = 0
    var issuing = true
    let deadline: UInt64
    let hardStop: UInt64
    var now: UInt64 = 0

    static let alpn: [UInt8] = [2, 0x68, 0x33]   // "h3"

    init?(options: H3LoadOptions, slots count: Int, remote: sockaddr_storage, request bytes: [UInt8],
          budget: Int, deadline: UInt64, hardStop: UInt64) {
        guard let context = photon_quic_insecure_client_ssl_ctx_new(options.tlsGroups) else { return nil }
        if options.resume && photon_quic_client_enable_resumption(context) != 0 {
            photon_quic_client_ssl_ctx_free(context)
            return nil
        }
        self.options = options
        remoteAddress = remote
        sslContext = context
        request = .allocate(capacity: bytes.count)
        _ = request.initialize(from: bytes)
        control = .allocate(capacity: H3LoadWire.controlStream.count)
        _ = control.initialize(from: H3LoadWire.controlStream)
        self.budget = budget
        self.deadline = deadline
        self.hardStop = hardStop
        let parallel = options.newConnection ? 1 : max(1, min(options.parallel, 64))
        for _ in 0..<count { slots.append(H3Slot(worker: self, parallel: parallel)) }
        stats.latencies.reserveCapacity(options.requests.map { min($0, 1 << 20) } ?? 1 << 20)
    }

    deinit {
        photon_quic_client_ssl_ctx_free(sslContext)
        request.deallocate()
        control.deallocate()
        receiveBuffer.deallocate()
        sendBuffer.deallocate()
    }

    // MARK: Loop

    func run() {
        signal(SIGPIPE, SIG_IGN)
        now = photon_quic_now()
        for slot in slots { open(slot) }
        var fds = [pollfd](repeating: pollfd(fd: -1, events: Int16(POLLIN), revents: 0), count: slots.count)
        let durationMode = options.requests == nil
        while true {
            now = photon_quic_now()
            if issuing && (now >= deadline || budget == 0) {
                issuing = false
                if durationMode { break }
            }
            if !issuing && inFlight == 0 { break }
            if now >= hardStop { break }
            var next = durationMode ? deadline : hardStop
            for slot in slots {
                if slot.conn != nil { next = min(next, slot.expiry) } else if issuing { next = min(next, slot.retryAt) }
            }
            let timeout: Int32 = next <= now ? 0 : Int32(min((next - now + 999_999) / 1_000_000, 1_000))
            for index in slots.indices {
                fds[index].fd = slots[index].fd
                fds[index].revents = 0
            }
            _ = poll(&fds, nfds_t(fds.count), timeout)
            now = photon_quic_now()
            for index in slots.indices {
                let slot = slots[index]
                if fds[index].revents != 0 && slot.conn != nil { receive(slot) }
                if slot.conn != nil && slot.expiry <= now { expire(slot) }
                process(slot)
            }
        }
        finish()
    }

    private func finish() {
        for slot in slots {
            if slot.conn != nil { stats.inFlightAtEnd += slot.reserved ? 1 : slot.activeRequests }
            close(slot, notifyPeer: true)
        }
        if options.requests != nil && stats.inFlightAtEnd > 0 {
            stats.errors["timeout", default: 0] += stats.inFlightAtEnd
        }
        for (status, count) in statusCounts.enumerated() where count > 0 { stats.statusCounts[status] = count }
    }

    /// Takes one request from the budget.
    private func reserve() -> Bool {
        guard issuing, budget > 0 else { return false }
        if budget != Int.max { budget -= 1 }
        inFlight += 1
        return true
    }

    // MARK: Connections

    func open(_ slot: H3Slot) {
        guard issuing else { return }
        if options.newConnection {
            guard reserve() else { return }
            slot.reserved = true
        }
        var remote = remoteAddress
        let family = Int32(remote.ss_family)
        let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
        #if canImport(Glibc)
        let fd = socket(family, Int32(SOCK_DGRAM.rawValue), 0)
        #else
        let fd = socket(family, SOCK_DGRAM, 0)
        #endif
        guard fd >= 0 else { return fail(slot, "socket") }
        slot.fd = fd
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var localLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let connected = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { H3Worker.connectSocket(fd, $0, length) }
        }
        guard connected == 0,
              slot.local.withMemoryRebound(to: sockaddr.self, capacity: 1, { getsockname(fd, $0, &localLength) }) == 0
        else { return fail(slot, "connect") }
        slot.remote.pointee = remote
        slot.path = ngtcp2_path(
            local: ngtcp2_addr(addr: UnsafeMutableRawPointer(slot.local).assumingMemoryBound(to: sockaddr.self),
                               addrlen: ngtcp2_socklen(localLength)),
            remote: ngtcp2_addr(addr: UnsafeMutableRawPointer(slot.remote).assumingMemoryBound(to: sockaddr.self),
                                addrlen: ngtcp2_socklen(length)),
            user_data: nil)
        // Stream limits as quinn (oha) sends them: Network.framework's server stops granting
        // MAX_STREAMS after its first 100 when a client allows it no bidirectional streams.
        var params = photon_quic_client_params(
            max_streams_bidi: 100, max_streams_uni: 100, max_data: 64 << 20,
            max_stream_data_bidi_local: 16 << 20, max_stream_data_uni: 1 << 20,
            idle_timeout_ns: 30 * 1_000_000_000, handshake_timeout_ns: 10 * 1_000_000_000)
        var callbacks = Self.callbacks
        var error: Int32 = 0
        let made = Self.alpn.withUnsafeBufferPointer { alpn in
            photon_quic_client_new(sslContext, &slot.path, &callbacks, &params, "localhost",
                                   alpn.baseAddress, UInt32(alpn.count),
                                   Unmanaged.passUnretained(slot).toOpaque(), &error)
        }
        guard let made else { return fail(slot, "client-new") }
        now = photon_quic_now()   // after the connection's initial timestamp: ngtcp2 needs monotonic times
        slot.quic = made
        slot.conn = photon_quic_conn_get(made)
        slot.opened = now
        slot.handshakeDone = false
        slot.finished = false
        slot.controlID = -1
        slot.controlSent = 0
        slot.datagramsSent = 0
        slot.datagramsReceived = 0
        slot.sendsFailed = 0
        slot.lastSendError = 0
        slot.firstReceived = 0
        slot.handshakeAt = 0
        stats.connectionsOpened += 1
        flush(slot)
    }

    /// Ends the slot's connection (with CONNECTION_CLOSE, H3_NO_ERROR, when `notifyPeer`).
    func close(_ slot: H3Slot, notifyPeer: Bool) {
        if let conn = slot.conn, notifyPeer, slot.fd >= 0 {
            var ccerr = ngtcp2_ccerr()
            ngtcp2_ccerr_default(&ccerr)
            ngtcp2_ccerr_set_application_error(&ccerr, 0x100, nil, 0)
            let written = photon_conn_write_connection_close(conn, nil, nil, sendBuffer.baseAddress, sendBuffer.count,
                                                             &ccerr, now)
            if written > 0 { _ = send(slot.fd, sendBuffer.baseAddress, Int(written), 0) }
        }
        if let quic = slot.quic { photon_quic_conn_free(quic) }
        slot.quic = nil
        slot.conn = nil
        if slot.fd >= 0 { H3Worker.closeSocket(slot.fd) }
        slot.fd = -1
        slot.expiry = .max
        slot.reserved = false
        slot.finished = false
        slot.wantsStream = false
        for index in slot.streams.indices { slot.streams[index] = H3RequestStream() }
    }

    /// The connection failed: its requests count as errors of `kind`, and it reopens.
    private func fail(_ slot: H3Slot, _ kind: String) {
        let lost = slot.reserved ? 1 : slot.activeRequests
        stats.errors[kind, default: 0] += max(lost, 1)
        inFlight -= lost
        close(slot, notifyPeer: slot.handshakeDone)
        slot.retryAt = now + 10_000_000   // don't spin on a refused port
    }

    private func receive(_ slot: H3Slot) {
        guard let conn = slot.conn else { return }
        var info = ngtcp2_pkt_info()
        while true {
            let count = recv(slot.fd, receiveBuffer.baseAddress, receiveBuffer.count, 0)
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return }
                return fail(slot, "recv")
            }
            slot.datagramsReceived += 1
            stats.datagramsReceived += 1
            if slot.firstReceived == 0 { slot.firstReceived = now }
            let rv = photon_conn_read_pkt(conn, &slot.path, &info, receiveBuffer.baseAddress, count, now)
            if rv != 0 {
                switch rv {
                case NGTCP2_ERR_DRAINING, NGTCP2_ERR_CLOSING:
                    let ccerr = ngtcp2_conn_get_ccerr(conn).pointee
                    let code = "0x" + String(ccerr.error_code, radix: 16)
                    return fail(slot, ccerr.type == NGTCP2_CCERR_TYPE_APPLICATION ? "closed-by-server-h3-\(code)" : "closed-by-server-\(code)")
                case NGTCP2_ERR_CRYPTO:
                    return fail(slot, "tls")
                default:
                    return fail(slot, "quic")
                }
            }
            slot.needsFlush = true
            if slot.finished { return }   // new connection: done, don't read the rest
        }
    }

    private func expire(_ slot: H3Slot) {
        guard let conn = slot.conn else { return }
        let rv = ngtcp2_conn_handle_expiry(conn, now)
        switch rv {
        case 0: flush(slot)
        case NGTCP2_ERR_IDLE_CLOSE: fail(slot, "idle-timeout")
        case NGTCP2_ERR_HANDSHAKE_TIMEOUT: fail(slot, "handshake-timeout")
        default: fail(slot, "quic")
        }
    }

    /// After reads and timers: reopen, start requests, and send what's ready.
    private func process(_ slot: H3Slot) {
        guard let conn = slot.conn else {
            if issuing && now >= slot.retryAt { open(slot) }
            return
        }
        if slot.finished {
            close(slot, notifyPeer: true)
            if issuing { open(slot) }
            return
        }
        guard slot.handshakeDone else {
            if slot.needsFlush { flush(slot) }
            return
        }
        var changed = false
        if slot.controlID < 0 {
            var id: Int64 = -1
            if ngtcp2_conn_open_uni_stream(conn, &id, nil) == 0 {
                slot.controlID = id
                changed = true
            }
        }
        for index in slot.streams.indices where slot.streams[index].id < 0 {
            if options.newConnection {
                guard slot.reserved, slot.streams[index].started == 0 else { break }
            } else if !reserve() {
                break
            }
            var id: Int64 = -1
            let rv = ngtcp2_conn_open_bidi_stream(conn, &id, nil)
            guard rv == 0 else {
                if !options.newConnection {
                    if budget != Int.max { budget += 1 }
                    inFlight -= 1
                }
                slot.wantsStream = true
                break
            }
            slot.streams[index].id = id
            slot.streams[index].started = options.newConnection ? slot.opened : now
            slot.streams[index].sent = 0
            slot.streams[index].parser.reset()
            changed = true
        }
        if changed || slot.needsFlush { flush(slot) }
    }

    // MARK: Writing

    /// Writes every packet ngtcp2 has ready, coalescing the control stream and new requests.
    func flush(_ slot: H3Slot) {
        guard let conn = slot.conn else { return }
        slot.needsFlush = false
        let capacity = min(Int(ngtcp2_conn_get_max_tx_udp_payload_size(conn)), sendBuffer.count)
        let buffer = sendBuffer.baseAddress!
        var skipped: UInt64 = 0
        var controlSkipped = false
        var packets = 0
        while packets < 64 {
            var streamID: Int64 = -1
            var index = -1
            var vec = ngtcp2_vec()
            if !controlSkipped, slot.controlID >= 0, slot.controlSent < control.count {
                streamID = slot.controlID
                vec = ngtcp2_vec(base: control.baseAddress! + slot.controlSent, len: control.count - slot.controlSent)
            } else {
                for candidate in slot.streams.indices
                where slot.streams[candidate].id >= 0 && slot.streams[candidate].sent < request.count
                    && skipped & (1 << UInt64(candidate)) == 0 {
                    index = candidate
                    streamID = slot.streams[candidate].id
                    vec = ngtcp2_vec(base: request.baseAddress! + slot.streams[candidate].sent,
                                     len: request.count - slot.streams[candidate].sent)
                    break
                }
            }
            var dataLength: ngtcp2_ssize = -1
            let written: ngtcp2_ssize
            if streamID >= 0 {
                // A request ends with FIN; the control stream must stay open (RFC 9114 §6.2.1).
                let flags = UInt32(NGTCP2_WRITE_STREAM_FLAG_MORE) | (index < 0 ? 0 : UInt32(NGTCP2_WRITE_STREAM_FLAG_FIN))
                written = photon_conn_writev_stream(conn, nil, nil, buffer, capacity, &dataLength, flags, streamID,
                                                    &vec, 1, now)
                if dataLength >= 0 {
                    if index < 0 { slot.controlSent += Int(dataLength) } else { slot.streams[index].sent += Int(dataLength) }
                }
                if written < 0 {
                    switch Int32(written) {
                    case NGTCP2_ERR_WRITE_MORE:
                        continue
                    case NGTCP2_ERR_STREAM_DATA_BLOCKED, NGTCP2_ERR_STREAM_SHUT_WR, NGTCP2_ERR_STREAM_NOT_FOUND:
                        if index < 0 { controlSkipped = true } else { skipped |= 1 << UInt64(index) }
                        continue
                    default:
                        return fail(slot, "write")
                    }
                }
                if written == 0 {
                    if index < 0 { controlSkipped = true } else { skipped |= 1 << UInt64(index) }
                    continue
                }
            } else {
                written = photon_conn_writev_stream(conn, nil, nil, buffer, capacity, &dataLength, 0, -1, nil, 0, now)
                if written < 0 { return fail(slot, "write") }
                if written == 0 { break }
            }
            if send(slot.fd, buffer, Int(written), 0) < 0 {
                slot.sendsFailed += 1
                slot.lastSendError = errno
            }
            slot.datagramsSent += 1
            stats.datagramsSent += 1
            packets += 1
        }
        ngtcp2_conn_update_pkt_tx_time(conn, now)
        slot.expiry = ngtcp2_conn_get_expiry(conn)
    }

    // MARK: Callback work

    fileprivate func received(_ slot: H3Slot, stream streamID: Int64, data: UnsafePointer<UInt8>?, count: Int, fin: Bool) {
        if let conn = slot.conn, count > 0 {
            _ = ngtcp2_conn_extend_max_stream_offset(conn, streamID, UInt64(count))
            ngtcp2_conn_extend_max_offset(conn, UInt64(count))
            slot.needsFlush = true
        }
        guard streamID & 3 == 0 else { return }   // the server's unidirectional streams: ignored
        for index in slot.streams.indices where slot.streams[index].id == streamID {
            if let data, count > 0 { slot.streams[index].parser.consume(data, count: count) }
            if fin { complete(slot, index) }
            return
        }
    }

    private func complete(_ slot: H3Slot, _ index: Int) {
        let stream = slot.streams[index]
        let status = stream.parser.status
        stats.latencies.append(Double(now &- stream.started))
        if options.logSlow && now &- stream.started >= 900_000_000 { logSlow(slot, started: stream.started) }
        if status == 0 {
            stats.errors["no-status", default: 0] += 1
        } else {
            stats.requests += 1
            stats.bodyBytes += stream.parser.bodyBytes
            statusCounts[min(status, statusCounts.count - 1)] += 1
        }
        inFlight -= 1
        slot.streams[index].id = -1
        if options.newConnection {
            slot.reserved = false
            slot.finished = true
            slot.streams[index].started = 1   // this connection's one request is done
        }
    }

    /// `--log-slow`: one line per slow request, for matching against a server trace (#0221).
    private func logSlow(_ slot: H3Slot, started: UInt64) {
        var local = slot.local.pointee
        let port = withUnsafeBytes(of: &local) { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) }
        func ms(_ t: UInt64) -> String { t == 0 ? "-" : String(format: "%.1f", Double(t &- slot.opened) / 1e6) }
        let line = "slow port=\(port) opened=\(slot.opened) latency=\(ms(now)) firstReceived=\(ms(slot.firstReceived)) "
            + "handshake=\(ms(slot.handshakeAt)) sent=\(slot.datagramsSent) received=\(slot.datagramsReceived) "
            + "sendsFailed=\(slot.sendsFailed) lastSendError=\(slot.lastSendError)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    fileprivate func closed(_ slot: H3Slot, stream streamID: Int64) {
        for index in slot.streams.indices where slot.streams[index].id == streamID {
            // Closed before its FIN reached us: reset by the server.
            stats.errors["stream-reset", default: 0] += 1
            inFlight -= 1
            slot.streams[index].id = -1
            if options.newConnection {
                slot.reserved = false
                slot.finished = true
            }
            return
        }
    }

    // The libc calls, by a name the methods `open` and `close` don't shadow.
    static func connectSocket(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 {
        #if canImport(Glibc)
        Glibc.connect(fd, address, length)
        #else
        Darwin.connect(fd, address, length)
        #endif
    }

    static func closeSocket(_ fd: Int32) {
        #if canImport(Glibc)
        _ = Glibc.close(fd)
        #else
        _ = Darwin.close(fd)
        #endif
    }

    // MARK: ngtcp2 callbacks

    static func slot(_ userData: UnsafeMutableRawPointer?) -> H3Slot {
        Unmanaged<H3Slot>.fromOpaque(userData!).takeUnretainedValue()
    }

    static let callbacks: ngtcp2_callbacks = {
        var callbacks = ngtcp2_callbacks()
        callbacks.handshake_completed = { _, userData in
            let slot = H3Worker.slot(userData)
            slot.handshakeDone = true
            slot.handshakeAt = slot.worker.now
            slot.worker.stats.handshakes += 1
            if let quic = slot.quic, photon_quic_conn_resumed(quic) != 0 { slot.worker.stats.resumed += 1 }
            return 0
        }
        callbacks.recv_stream_data = { _, flags, streamID, _, data, length, userData, _ in
            let slot = H3Worker.slot(userData)
            let fin = flags & UInt32(NGTCP2_STREAM_DATA_FLAG_FIN) != 0
            slot.worker.received(slot, stream: streamID, data: data, count: length, fin: fin)
            return 0
        }
        callbacks.stream_close = { _, _, streamID, _, userData, _ in
            let slot = H3Worker.slot(userData)
            slot.worker.closed(slot, stream: streamID)
            return 0
        }
        callbacks.extend_max_local_streams_bidi = { _, _, userData in
            H3Worker.slot(userData).wantsStream = false
            return 0
        }
        return callbacks
    }()
}
#endif
