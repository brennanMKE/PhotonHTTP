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
    /// NAT rebinding (#0227): after every this many responses on a connection, the client moves
    /// it to a new UDP socket (a new client port) and tells only its own ngtcp2 connection
    /// (`ngtcp2_conn_set_local_addr`), as a NAT that rebinds would. 0: never. Reuse mode only.
    var rebindEvery = 0
    /// Active migration (#0227): after every this many responses, the connection moves to a new
    /// client port with path validation (`ngtcp2_conn_initiate_migration`). 0: never.
    var migrateEvery = 0
    /// Percent of datagrams dropped on send and on receive (#0227): loss without netem.
    var dropPercent = 0.0
    /// Percent of sent datagrams held back and sent after the next one of the same flush.
    var reorderPercent = 0.0
    /// Every response body must equal these bytes, with status 200 (#0227), or counts as the
    /// error `body-mismatch`.
    var expectedBody: [UInt8]?
    /// Linux only: a server address that is not loopback (#0227).
    var allowRemote = false
    /// Requests per second over all threads (#0227: soak runs at a moderate rate); 0: as fast
    /// as the connections allow.
    var rate = 0.0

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
    /// `--drop-percent` / `--reorder-percent` (#0227).
    var datagramsDropped = 0
    var datagramsReordered = 0
    /// Connections moved to a new client port (`--rebind-every`, `--migrate-every`).
    var rebinds = 0
    /// Idle keep-alive connections closed without a request in flight (not errors).
    var idleCloses = 0
    /// `--migrate-every`: moves put off, the server had no spare connection ID for the client.
    var migrationsBlocked = 0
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
        datagramsDropped += other.datagramsDropped
        datagramsReordered += other.datagramsReordered
        rebinds += other.rebinds
        migrationsBlocked += other.migrationsBlocked
        idleCloses += other.idleCloses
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
        /// `--drop-percent` / `--reorder-percent`, and connection moves (#0227).
        var datagramsDropped: Int = 0
        var datagramsReordered: Int = 0
        var rebinds: Int = 0
        var migrationsBlocked: Int = 0
        var idleCloses: Int = 0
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
                          datagramsDropped: stats.datagramsDropped, datagramsReordered: stats.datagramsReordered,
                          rebinds: stats.rebinds, migrationsBlocked: stats.migrationsBlocked,
                          idleCloses: stats.idleCloses,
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
                + (H3LoadClient.remoteAllowed ? "; add --remote for another host" : "")
            }
        }
    }

    /// Runs the load: one thread per worker, each with its own sockets, ngtcp2 connections and
    /// poll loop; nothing is shared between workers until their stats are merged at the end.
    static func run(_ options: H3LoadOptions) throws -> H3LoadResult {
        guard photon_quic_global_init() == 0 else { throw Failure.unavailable("ngtcp2/OpenSSL 3.5 QUIC is unavailable") }
        guard let remote = loopbackAddress(options.host, port: options.port, allowRemote: options.allowRemote && remoteAllowed)
        else { throw Failure.address(options.host) }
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

    /// Whether `--remote` may reach another host: Linux only. On macOS the client stays on
    /// loopback (no Local Network prompt, AGENTS.md).
    static var remoteAllowed: Bool {
        #if os(Linux)
        true
        #else
        false
        #endif
    }

    /// The server's address, if `host` is numeric loopback (the client never leaves it: no
    /// Local Network prompt, AGENTS.md), or any numeric address with `allowRemote` (#0227).
    static func loopbackAddress(_ host: String, port: UInt16, allowRemote: Bool = false) -> sockaddr_storage? {
        var storage = sockaddr_storage()
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            guard allowRemote || UInt32(bigEndian: v4.s_addr) >> 24 == 127 else { return nil }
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
            guard loopback || allowRemote else { return nil }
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
    /// Responses completed on this connection (`--rebind-every`, `--migrate-every`, #0227).
    var responses = 0
    /// A move to a new client port is due (made in `process`, outside ngtcp2's callbacks).
    var moveDue = false
    /// `--migrate-every`: the socket of the path being validated, and its address; the old
    /// socket stays open (and read) until validation ends.
    var migratingFD: Int32 = -1
    let migratingLocal = UnsafeMutablePointer<sockaddr_storage>.allocate(capacity: 1)
    /// `--reorder-percent`: a datagram held back until the next one of the flush was sent.
    var held: UnsafeMutableBufferPointer<UInt8>?
    var heldCount = 0
    /// The packet being sent is for the path being validated (`--migrate-every`).
    var sendOnMigrating = false
    /// ngtcp2 reported the migrating path's validation failed: drop that socket.
    var migrationFailed = false
    fileprivate var streams: [H3RequestStream]

    init(worker: H3Worker, parallel: Int) {
        self.worker = worker
        streams = Array(repeating: H3RequestStream(), count: parallel)
    }

    deinit {
        local.deallocate()
        remote.deallocate()
        migratingLocal.deallocate()
        held?.deallocate()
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
    /// `--drop-percent` / `--reorder-percent` (#0227): thresholds out of 2^32 and a private
    /// xorshift generator (per worker: nothing shared).
    let dropThreshold: UInt64
    let reorderThreshold: UInt64
    var random: UInt64
    let expected: UnsafeMutableBufferPointer<UInt8>?
    /// `--rate`: nanoseconds between this worker's requests (0: no limit), and when the next
    /// one may start.
    let interval: UInt64
    var nextStart: UInt64 = 0
    /// The slot `process` starts from on this pass (rotates).
    var firstSlot = 0
    /// The path ngtcp2 wrote each packet for (`--migrate-every`: probes of the new path).
    let written = UnsafeMutablePointer<ngtcp2_path_storage>.allocate(capacity: 1)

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
        ngtcp2_path_storage_zero(written)
        interval = options.rate > 0 ? UInt64(1e9 * Double(options.effectiveThreads) / options.rate) : 0
        dropThreshold = UInt64(options.dropPercent / 100 * 4_294_967_296)
        reorderThreshold = UInt64(options.reorderPercent / 100 * 4_294_967_296)
        random = 0x9E37_79B9_7F4A_7C15 ^ UInt64(UInt(bitPattern: ObjectIdentifier(H3Worker.self).hashValue)) ^ photon_quic_now()
        if random == 0 { random = 1 }
        if let body = options.expectedBody {
            let copy = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: max(body.count, 1))
            _ = copy.initialize(from: body)
            expected = UnsafeMutableBufferPointer(rebasing: copy[0..<body.count])
        } else {
            expected = nil
        }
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
        written.deallocate()
        if let expected { UnsafeMutableBufferPointer(start: expected.baseAddress, count: max(expected.count, 1)).deallocate() }
    }

    /// Whether this datagram is chosen, with probability `threshold` / 2^32.
    private func chance(_ threshold: UInt64) -> Bool {
        guard threshold > 0 else { return false }
        random ^= random << 13
        random ^= random >> 7
        random ^= random << 17
        return (random >> 32) < threshold
    }

    // MARK: Loop

    func run() {
        signal(SIGPIPE, SIG_IGN)
        now = photon_quic_now()
        for slot in slots { open(slot) }
        // Each slot's socket, then (at `slots.count + index`) the socket of a path it migrates to.
        var fds = [pollfd](repeating: pollfd(fd: -1, events: Int16(POLLIN), revents: 0), count: 2 * slots.count)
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
            if interval > 0 && issuing { next = min(next, max(nextStart, now)) }
            let timeout: Int32 = next <= now ? 0 : Int32(min((next - now + 999_999) / 1_000_000, 1_000))
            for index in slots.indices {
                fds[index].fd = slots[index].fd
                fds[index].revents = 0
                fds[slots.count + index].fd = slots[index].migratingFD
                fds[slots.count + index].revents = 0
            }
            _ = poll(&fds, nfds_t(fds.count), timeout)
            now = photon_quic_now()
            for index in slots.indices {
                let slot = slots[index]
                if fds[index].revents != 0 && slot.conn != nil { receive(slot, on: slot.fd) }
                if fds[slots.count + index].revents != 0 && slot.conn != nil && slot.migratingFD >= 0 {
                    receive(slot, on: slot.migratingFD)
                }
                if slot.conn != nil && slot.expiry <= now { expire(slot) }
            }
            // Requests start from a rotating slot (#0227): with --rate, the first slots would
            // otherwise take every start, and the others sit idle until the server closes them.
            for offset in slots.indices { process(slots[(offset + firstSlot) % slots.count]) }
            firstSlot = (firstSlot + 1) % slots.count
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
        if interval > 0 {
            guard now >= nextStart else { return false }
            // A late start does not bank credit for a burst.
            nextStart = max(nextStart &+ interval, now &- interval)
        }
        if budget != Int.max { budget -= 1 }
        inFlight += 1
        return true
    }

    // MARK: Connections

    func open(_ slot: H3Slot) {
        guard issuing else { return }
        if options.newConnection {
            guard reserve() else {
                if interval > 0 { slot.retryAt = nextStart }   // --rate: wait for the next start
                return
            }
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
        if slot.migratingFD >= 0 { H3Worker.closeSocket(slot.migratingFD) }
        slot.migratingFD = -1
        slot.moveDue = false
        slot.responses = 0
        slot.heldCount = 0
        slot.sendOnMigrating = false
        slot.migrationFailed = false
        slot.expiry = .max
        slot.reserved = false
        slot.finished = false
        slot.wantsStream = false
        for index in slot.streams.indices { slot.streams[index] = H3RequestStream() }
    }

    /// The connection failed: its requests count as errors of `kind`, and it reopens.
    private func fail(_ slot: H3Slot, _ kind: String) {
        let lost = slot.reserved ? 1 : slot.activeRequests
        if lost == 0 && slot.handshakeDone && !options.newConnection
            && (kind == "idle-timeout" || kind == "closed-by-server-h3-0x100") {
            // An idle keep-alive connection the server (or the idle timer) closed: no request
            // lost; it reopens (#0227).
            stats.idleCloses += 1
        } else {
            stats.errors[kind, default: 0] += max(lost, 1)
        }
        inFlight -= lost
        close(slot, notifyPeer: slot.handshakeDone)
        slot.retryAt = now + 10_000_000   // don't spin on a refused port
    }

    private func receive(_ slot: H3Slot, on fd: Int32) {
        guard let conn = slot.conn else { return }
        var info = ngtcp2_pkt_info()
        // A datagram on the socket of a path being validated arrives on that path (#0227).
        var path = slot.path
        var migratingLocal = slot.migratingLocal.pointee
        while true {
            let count = recv(fd, receiveBuffer.baseAddress, receiveBuffer.count, 0)
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return }
                if errno == ECONNREFUSED { return }   // an ICMP error for an earlier send
                return fail(slot, "recv")
            }
            slot.datagramsReceived += 1
            stats.datagramsReceived += 1
            if chance(dropThreshold) {
                stats.datagramsDropped += 1
                continue
            }
            if slot.firstReceived == 0 { slot.firstReceived = now }
            let rv: Int32
            if fd == slot.migratingFD {
                rv = withUnsafeMutablePointer(to: &migratingLocal) { local in
                    path.local.addr = UnsafeMutableRawPointer(local).assumingMemoryBound(to: sockaddr.self)
                    return photon_conn_read_pkt(conn, &path, &info, receiveBuffer.baseAddress, count, now)
                }
                if slot.conn == nil { return }
                if rv == 0 { finishMigrationIfValidated(slot) }
            } else {
                rv = photon_conn_read_pkt(conn, &slot.path, &info, receiveBuffer.baseAddress, count, now)
            }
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
        if slot.migrationFailed {
            slot.migrationFailed = false
            if slot.migratingFD >= 0 { H3Worker.closeSocket(slot.migratingFD) }
            slot.migratingFD = -1
            stats.errors["migrate-validation-failed", default: 0] += 1
        }
        if slot.moveDue {
            slot.moveDue = false
            if !move(slot) { return }
            guard slot.conn != nil else { return }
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
            if let expected { slot.streams[index].parser.expected = UnsafeBufferPointer(expected) }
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
        let writtenPath: UnsafeMutablePointer<ngtcp2_path>? = slot.migratingFD >= 0
            ? UnsafeMutableRawPointer(written).assumingMemoryBound(to: ngtcp2_path.self) : nil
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
                written = photon_conn_writev_stream(conn, writtenPath, nil, buffer, capacity, &dataLength, flags, streamID,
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
                written = photon_conn_writev_stream(conn, writtenPath, nil, buffer, capacity, &dataLength, 0, -1, nil, 0, now)
                if written < 0 { return fail(slot, "write") }
                if written == 0 { break }
            }
            slot.sendOnMigrating = slot.migratingFD >= 0 && writesOnMigratingPath(slot)
            transmit(slot, buffer, Int(written))
            packets += 1
        }
        if slot.heldCount > 0 { sendNow(slot, slot.held!.baseAddress!, slot.heldCount) }
        slot.heldCount = 0
        slot.sendOnMigrating = false
        ngtcp2_conn_update_pkt_tx_time(conn, now)
        slot.expiry = ngtcp2_conn_get_expiry(conn)
    }

    /// Sends one datagram, or drops or holds it back (`--drop-percent`, `--reorder-percent`).
    private func transmit(_ slot: H3Slot, _ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) {
        slot.datagramsSent += 1
        stats.datagramsSent += 1
        if chance(dropThreshold) {
            stats.datagramsDropped += 1
            return
        }
        if slot.heldCount == 0 && chance(reorderThreshold) && count <= 2048 {
            if slot.held == nil { slot.held = .allocate(capacity: 2048) }
            slot.held!.baseAddress!.update(from: buffer, count: count)
            slot.heldCount = count
            stats.datagramsReordered += 1
            return
        }
        sendNow(slot, buffer, count)
        if slot.heldCount > 0 {
            sendNow(slot, slot.held!.baseAddress!, slot.heldCount)
            slot.heldCount = 0
        }
    }

    private func sendNow(_ slot: H3Slot, _ buffer: UnsafeMutablePointer<UInt8>, _ count: Int) {
        // While a path is validated (#0227), ngtcp2 writes its probes for that path: they leave on
        // its socket. `lastPathMigrating` is set by `flush` for the packet being sent.
        let fd = slot.sendOnMigrating && slot.migratingFD >= 0 ? slot.migratingFD : slot.fd
        if send(fd, buffer, count, 0) < 0 {
            slot.sendsFailed += 1
            slot.lastSendError = errno
        }
    }

    // MARK: Moving to a new client port (#0227)

    /// A new UDP socket connected to the server, and its local address, or -1.
    private func newSocket(_ slot: H3Slot, local: UnsafeMutablePointer<sockaddr_storage>) -> Int32 {
        var remote = slot.remote.pointee
        let family = Int32(remote.ss_family)
        let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
        #if canImport(Glibc)
        let fd = socket(family, Int32(SOCK_DGRAM.rawValue), 0)
        #else
        let fd = socket(family, SOCK_DGRAM, 0)
        #endif
        guard fd >= 0 else { return -1 }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var localLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let connected = withUnsafePointer(to: &remote) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { H3Worker.connectSocket(fd, $0, length) }
        }
        guard connected == 0, local.withMemoryRebound(to: sockaddr.self, capacity: 1, { getsockname(fd, $0, &localLength) }) == 0 else {
            H3Worker.closeSocket(fd)
            return -1
        }
        return fd
    }

    /// Moves the slot's connection to a new client port. NAT rebinding (`--rebind-every`): the
    /// old socket closes at once and the connection only learns its new local address, as the
    /// server sees a NAT rebind. Active migration (`--migrate-every`): the new path is validated
    /// first; the old socket stays until then. False if the connection failed.
    private func move(_ slot: H3Slot) -> Bool {
        guard let conn = slot.conn, slot.migratingFD < 0 else { return true }
        if options.rebindEvery > 0 {
            var local = sockaddr_storage()
            let fd = newSocket(slot, local: &local)
            guard fd >= 0 else { fail(slot, "rebind-socket"); return false }
            H3Worker.closeSocket(slot.fd)
            slot.fd = fd
            slot.local.pointee = local
            var address = ngtcp2_addr(addr: UnsafeMutableRawPointer(slot.local).assumingMemoryBound(to: sockaddr.self),
                                      addrlen: slot.path.local.addrlen)
            ngtcp2_conn_set_local_addr(conn, &address)
            stats.rebinds += 1
            slot.needsFlush = true
            // Nothing tells the server: the next packet (an ACK or a request) shows the new port.
            return true
        }
        let fd = newSocket(slot, local: slot.migratingLocal)
        guard fd >= 0 else { fail(slot, "migrate-socket"); return false }
        var path = ngtcp2_path(
            local: ngtcp2_addr(addr: UnsafeMutableRawPointer(slot.migratingLocal).assumingMemoryBound(to: sockaddr.self),
                               addrlen: slot.path.local.addrlen),
            remote: slot.path.remote, user_data: nil)
        let rv = ngtcp2_conn_initiate_migration(conn, &path, now)
        guard rv == 0 else {
            H3Worker.closeSocket(fd)
            // No spare connection ID from the server yet: try again after the next response.
            if rv == NGTCP2_ERR_CONN_ID_BLOCKED {
                stats.migrationsBlocked += 1
                return true
            }
            fail(slot, "migrate-\(rv)")
            return false
        }
        slot.migratingFD = fd
        slot.needsFlush = true
        return true
    }

    /// Whether the packet just written is for the path being validated.
    private func writesOnMigratingPath(_ slot: H3Slot) -> Bool {
        guard let address = written.pointee.path.local.addr else { return false }
        return photon_sockaddr_equal(address, UnsafeRawPointer(slot.migratingLocal).assumingMemoryBound(to: sockaddr.self)) != 0
    }

    /// After a packet on the migrating path: once ngtcp2's current path is the new one (its
    /// validation succeeded), the new socket becomes the slot's and the old one closes.
    private func finishMigrationIfValidated(_ slot: H3Slot) {
        guard let conn = slot.conn, slot.migratingFD >= 0 else { return }
        let current = ngtcp2_conn_get_path(conn)!.pointee
        guard let address = current.local.addr,
              photon_sockaddr_equal(address, UnsafeRawPointer(slot.migratingLocal).assumingMemoryBound(to: sockaddr.self)) != 0
        else { return }
        H3Worker.closeSocket(slot.fd)
        slot.fd = slot.migratingFD
        slot.migratingFD = -1
        slot.local.pointee = slot.migratingLocal.pointee
        stats.rebinds += 1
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
        } else if let expected, status != 200 || stream.parser.mismatch || stream.parser.bodyBytes != expected.count {
            stats.errors["body-mismatch", default: 0] += 1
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
        } else {
            slot.responses += 1
            let every = options.rebindEvery > 0 ? options.rebindEvery : options.migrateEvery
            if every > 0 && slot.responses % every == 0 { slot.moveDue = true }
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
        callbacks.path_validation = { _, _, path, _, result, userData in
            let slot = H3Worker.slot(userData)
            guard slot.migratingFD >= 0, let address = path?.pointee.local.addr,
                  photon_sockaddr_equal(address, UnsafeRawPointer(slot.migratingLocal).assumingMemoryBound(to: sockaddr.self)) != 0
            else { return 0 }
            if result != NGTCP2_PATH_VALIDATION_RESULT_SUCCESS { slot.migrationFailed = true }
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
