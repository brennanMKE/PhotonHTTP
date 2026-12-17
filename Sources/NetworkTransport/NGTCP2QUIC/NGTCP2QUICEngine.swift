// ngtcp2 QUIC (#0162): on Linux with OpenSSL, and on macOS with the NGTCP2 trait next to
// Network.framework's QUIC (#0186). Both only with the HTTP3 trait.
#if HTTP3 && canImport(CNGTCP2) && ((os(Linux) && OpenSSL) || NGTCP2)
import CNGTCP2
#if canImport(CLinuxSystem)
import CLinuxSystem
#endif
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import HTTPCore
import Synchronization

/// The thread that runs an ``NGTCP2QUICListener``'s QUIC connections over ngtcp2 (M19 #0162;
/// macOS #0186), and the `TaskExecutor` their HTTP/3 tasks run on (#0191).
///
/// ## Threading
///
/// ngtcp2 is I/O-free and not thread-safe, so one thread owns the UDP socket and every
/// `ngtcp2_conn` of the listener: it receives datagrams, routes them by destination connection
/// ID, runs the connections' timers and writes their packets. It sleeps in `poll` on the socket
/// and a wake descriptor (an `eventfd` on Linux, a pipe on macOS) until the earliest connection
/// expiry (an indexed min-heap,
/// ``QUICExpiryQueue``). Like ``BSDEventLoop``'s threads, it is a Foundation `Thread`; it ends
/// once the listener is closed and its last connection is gone.
///
/// ## Task executor (#0191)
///
/// The engine is also a `TaskExecutor`, like the socket loops (#0173, #0192), with the same run
/// queue (``LoopRunQueue``). Each connection's task tree prefers it
/// (``NGTCP2QUICConnection/preferredTaskExecutor``), so HTTP/3 and the handlers run on this thread,
/// and a stream's `receive`, `send`, credit grant, close or reset calls ngtcp2 directly: no
/// lock shared with other connections, no closure, no `eventfd` write. A continuation the
/// engine resumes (data arrived, bytes were sent) is queued thread-locally and runs right after
/// the pass that resumed it. Writes and credit grants are batched: they mark the connection
/// (``NGTCP2QUICConnection/markNeedsFlush()``) and every marked connection is flushed once per pass,
/// after the jobs ran.
///
/// The thread borrows a ``WorkerThread`` index (``WorkerIndices``) while it runs, so per-worker
/// state (proxy pools, HTTP/3 abuse limits, shards) is lock-free on it too, and installs its own
/// ``LoopTimers`` wheel (#0187): `LoopTimer.sleep` from a task on the engine goes in it, and the
/// engine's `poll` timeout is the earlier of its connections' expiry and the wheel's.
///
/// Only genuinely cross-thread calls use ``perform(_:)`` (its lock is this engine's, and is
/// taken only when another thread queued work): a call from a task that does not run on the
/// engine (only an engine without a worker index has such tasks), ``NGTCP2QUICListener/close()``,
/// a restart detaching the acceptors and a cancelled accept wait. Nothing per connection.
///
/// ## Accepting on the engine (#0209)
///
/// A server takes connections through ``NGTCP2QUICListener/loopAcceptors()``: one accept task
/// per engine, running on the engine. A connection whose handshake completes is handed to that
/// task on the engine's own thread (``handOver(_:)``, a thread-local enqueue), and the task
/// starts the connection's task tree here. No queue, lock or thread is shared between engines
/// per connection. ``NGTCP2QUICListener/connections`` (one consumer for every engine) still
/// works: the engines then hand connections to the listener-wide queue instead.
///
/// Jobs enqueued from other threads (a ``BlockingPool`` completion, a socket loop resuming a
/// task that waits on an upstream) go on that thread's own ring in the run queue (#0209).
///
/// **Handler code that blocks this thread stalls every connection of the engine** (the nginx
/// worker model): run blocking work as `docs/BLOCKING-WORK.md` describes (#0205).
///
/// When the thread ends, jobs still queued and any enqueued later go to the global executor.
///
/// State marked *engine-confined* is only touched on this thread.
///
/// ## Shards (#0186)
///
/// A listener can run several engines, one thread each, all bound to the same port with
/// `SO_REUSEPORT` so the kernel spreads incoming datagrams by their address 4-tuple. Each
/// engine owns the connections it accepted. The first byte of every connection ID a server
/// issues is its engine's ``shard``, so a short-header datagram that reaches another engine
/// (the client's address changed, or the socket group changed) is copied to the engine that
/// owns it. Initial, 0-RTT and Handshake packets are never forwarded: they come from one
/// address while the handshake runs, so the kernel keeps them on one socket.
///
/// Every shard is a whole engine (M20): its own thread, run queue and `TaskExecutor`, expiry
/// heap, ``LoopTimers`` wheel and ``WorkerThread`` index, so a connection's tasks run on the
/// engine that owns it and nothing per packet, stream or request crosses shards. Only a
/// forwarded datagram does, on the source engine's own ring in the owner (``forwarded``, a
/// single-producer, single-consumer ring per pair of engines, #0209). With more engines
/// than free worker indices, an engine without one still works (every call from its tasks
/// takes the cross-thread path, and per-worker state falls back to its shared path).
final class NGTCP2QUICEngine: TaskExecutor, @unchecked Sendable {
    // @unchecked: the mutable state is engine-confined or behind `commands`.

    let fd: Int32
    /// Polled by the engine thread; ``wake()`` writes to ``wakeWriteFD`` (the same eventfd on Linux,
    /// the write end of a pipe on macOS).
    let wakeFD: Int32
    let wakeWriteFD: Int32
    let port: UInt16
    let configuration: QUICConfiguration
    let identityStore: TLSIdentityStore
    let alpnWire: [UInt8]
    /// The listener-wide queue, used once ``NGTCP2QUICListener/connections`` is read
    /// (``acceptsLocally`` false).
    let acceptQueue: BoundedAsyncQueue<NGTCP2QUICConnection>
    /// Most handed-over connections waiting here for the engine's acceptor.
    let pendingConnectionLimit: Int
    let closeApplicationError: UInt64
    let maxHandshaking: Int
    /// The ``WorkerThread`` index the engine thread runs as, if one was free.
    let workerIndex: Int?
    let runQueue: LoopRunQueue
    /// This engine's index in its listener, the first byte of the connection IDs it issues.
    let shard: UInt8
    /// Every engine of the listener, indexed by shard, for forwarding. Set before ``start()``;
    /// engine-confined after, and cleared when the thread ends (the engines refer to each other).
    var shards: [NGTCP2QUICEngine] = []
    /// Datagrams other engines forwarded here, one ring per source engine (#0209): no two
    /// engines share a lock or an atomic to forward. A full ring drops the datagram (QUIC's
    /// loss recovery sends it again).
    let forwarded: InboundRings<ForwardedDatagram>
    #if !os(Linux)
    /// macOS (#0214): this engine's kqueue (its wake pipe, the listener socket on shard 0, and
    /// its connections' connected sockets), and whether each connection gets a connected socket.
    let kq: Int32
    let connectedSockets: Bool
    /// How many ended path sockets the engine keeps for later paths (#0221): 0 closes them
    /// (``QUICConfiguration/reusePathSockets`` false).
    let freeSocketLimit: Int
    /// Engine-confined: the connected sockets, by descriptor and by path.
    var sockets: [Int32: QUICPathSocket] = [:]
    var pathSockets: [QUICPathKey: QUICPathSocket] = [:]
    /// Path sockets whose last connection ended this pass: closed at the end of the pass, after
    /// what is still queued on them is read (#0219).
    var closingSockets: [QUICPathSocket] = []
    /// Disconnected path sockets, still bound to the port and watched, kept for the next new
    /// path instead of being closed (#0221), at most ``freeSocketLimit``.
    var freeSockets: [QUICPathSocket] = []
    /// Path sockets opened and free ones reused (tests). Engine-confined.
    var pathSocketsOpened = 0
    var pathSocketsReused = 0
    /// Connections moved to a socket of their new path (#0234), and datagrams sent on the
    /// listener's socket (tests). Engine-confined.
    var pathSocketMoves = 0
    var listenerSends = 0
    let kqEvents = UnsafeMutablePointer<kevent>.allocate(capacity: Int(NGTCP2QUICEngine.kqEventCapacity))
    static let kqEventCapacity: Int32 = 256
    /// How busy this engine has been lately (#0217): written and read on the engine thread.
    let load = LoopLoad(averageTime: NGTCP2QUICEngine.loadAverage)
    /// With ``QUICConfiguration/packShortConnections`` (#0222), the time over which an engine
    /// averages its busy share for taking new paths: longer than a few handshakes (each a few
    /// hundred µs of work), so a handshake or two does not read as a busy engine.
    static let loadAverage: UInt64 = 4_000_000
    /// When this engine next looks at its own load while serving (#0224,
    /// ``reportLoadWhileServing()``). Engine-confined.
    var nextLoadReport: UInt64 = 0
    /// When it last looked (``reportLoadWhileServing()``). Engine-confined.
    var lastLoadReport: UInt64 = 0
    /// Shard 0 with several engines and packing on (#0217): the engine of each new client
    /// path. Engine-confined.
    var router: QUICPathRouter?
    #endif

    /// Work queued from other threads (``perform(_:)``, ``stopListening()``).
    struct Commands {
        var queue: [@Sendable () -> Void] = []
        var listening = true
        var stopped: [CheckedContinuation<Void, Never>] = []
        /// The engine thread has ended: every connection is terminated, so work runs at once
        /// on the caller's thread (it only finds `conn == nil` and resumes its waiters).
        var finished = false
    }
    let commands = Mutex(Commands())
    /// Set after a command is queued, so the engine takes `commands`' lock only when there is
    /// something in it.
    let commandsPending = Atomic<Bool>(false)

    /// Most rounds of jobs per pass before the engine looks for datagrams again (#0213).
    static let maxJobRounds = 16

    // Engine-confined.
    var connections: [ObjectIdentifier: NGTCP2QUICConnection] = [:]
    /// Handshakes replaced by one on the client's new path (#0235, tests).
    var handshakesRestarted = 0
    /// Connection timers that fell due and were handled (tests, #0222).
    var expiriesHandled = 0
    var routes: [QUICConnectionID: NGTCP2QUICConnection] = [:]
    var listening = true
    /// Connections whose handshake has not completed (bounded by `maxHandshaking`).
    var handshaking = 0
    /// Connection expiries, earliest first.
    var expiries = QUICExpiryQueue()
    /// Connections to flush at the end of this pass (``NGTCP2QUICConnection/markNeedsFlush()``).
    var needFlush: [NGTCP2QUICConnection] = []
    /// Work ``perform(_:)`` queued on the engine thread itself, run after the current pass's
    /// ngtcp2 calls (never from inside an ngtcp2 callback).
    var deferred: [() -> Void] = []
    /// Set when the thread ends; later work on it runs at once.
    var finishedLocally = false
    /// Connections handed over and not yet taken by the engine's acceptor (#0209).
    var acceptPending: [NGTCP2QUICConnection] = []
    var acceptPendingHead = 0
    /// The engine's acceptor waiting for a connection, and the generation it accepts for.
    var acceptWaiter: (epoch: UInt64, id: UInt64, continuation: CheckedContinuation<AcceptWait, Never>)?
    /// Acceptors of an older generation (before a restart detached them) take nothing more.
    var acceptMinimumEpoch: UInt64 = 0
    /// False once the listener-wide ``acceptQueue`` is in use.
    var acceptsLocally = true
    /// QUIC TLS contexts made from the identity's SSL_CTX, newest last. Old ones stay until the
    /// engine ends: an SSL keeps its SSL_CTX (and its ALPN list) in use after a certificate swap.
    var tlsContexts: [(identity: ObjectIdentifier, context: OpaquePointer)] = []
    let receiveBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65_536, alignment: 16)
    let sendBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65_536, alignment: 16)
    let pathStorage = UnsafeMutablePointer<ngtcp2_path_storage>.allocate(capacity: 1)
    private let started = Atomic<Bool>(false)

    static let initialized: Bool = photon_quic_global_init() == 0

    init(configuration: QUICConfiguration, host: String, port: UInt16, identityStore: TLSIdentityStore,
         acceptQueue: BoundedAsyncQueue<NGTCP2QUICConnection>, pendingConnectionLimit: Int, closeApplicationError: UInt64,
         shard: UInt8 = 0, engineCount: Int = 1, reusePort: Bool = false, listens: Bool = true,
         connectedSockets: Bool = false) throws {
        guard Self.initialized else {
            throw TransportError.failed(code: -1)
        }
        guard let address = BSDSocket.address(host: host, port: port) else {
            throw TransportError.failed(code: EINVAL)
        }
        // macOS (#0214): only shard 0 binds the port unconnected (Darwin gives every datagram to
        // the newest such socket); the other engines receive on their connections' sockets.
        let fd = listens ? Self.datagramSocket(family: Int32(address.ss_family)) : -1
        func fail(_ code: Int32) -> TransportError {
            Self.closeDescriptor(fd)
            return TransportError(errno: code)
        }
        var boundPort = port
        if listens {
            guard fd >= 0 else { throw TransportError(errno: errno) }
            _ = BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEADDR, 1)
            if reusePort && BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEPORT, 1) != 0 { throw fail(errno) }
            if Int32(address.ss_family) == AF_INET6 { _ = BSDSocket.setOption(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, 0) }
            if BSDSocket.setNonBlocking(fd) != 0 { throw fail(errno) }
            var bindAddress = address
            let bound = withUnsafePointer(to: &bindAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, BSDSocket.length(of: address)) }
            }
            if bound != 0 { throw fail(errno) }
            _ = photon_udp_enable_pktinfo(fd, Int32(address.ss_family))
            guard let local = BSDSocket.localAddress(fd) else { throw fail(errno) }
            boundPort = local.port
        }
        guard let wake = Self.wakeDescriptors() else { throw fail(errno) }
        #if !os(Linux)
        let kq = kqueue()
        guard kq >= 0 else {
            Self.closeDescriptor(wake.read)
            Self.closeDescriptor(wake.write)
            throw fail(errno)
        }
        _ = fcntl(kq, F_SETFD, FD_CLOEXEC)
        self.kq = kq
        self.connectedSockets = connectedSockets
        self.freeSocketLimit = configuration.reusePathSockets ? Self.freeSocketCapacity : 0
        if listens && engineCount > 1 && configuration.packEngines { router = QUICPathRouter(engineCount: engineCount, burstEngines: configuration.burstEngines) }
        #endif

        self.fd = fd
        self.wakeFD = wake.read
        self.wakeWriteFD = wake.write
        self.port = boundPort
        self.configuration = configuration
        self.identityStore = identityStore
        var wire: [UInt8] = []
        for token in configuration.alpn where !token.isEmpty && token.utf8.count <= 255 {
            wire.append(UInt8(token.utf8.count))
            wire.append(contentsOf: token.utf8)
        }
        self.alpnWire = wire
        self.acceptQueue = acceptQueue
        self.pendingConnectionLimit = max(1, pendingConnectionLimit)
        // macOS spreads new connections from shard 0's socket through these rings (#0214).
        self.forwarded = InboundRings(producers: max(1, engineCount), ringCapacity: listens || engineCount == 1 ? 64 : 256)
        self.closeApplicationError = closeApplicationError
        self.maxHandshaking = max(64, pendingConnectionLimit * 4)
        // No index (all taken): the run queue's owner check never matches, so every call takes
        // the cross-thread path. Correct, only slower.
        self.workerIndex = WorkerIndices.borrow()
        self.runQueue = LoopRunQueue(index: workerIndex ?? -1)
        self.shard = shard
        ngtcp2_path_storage_zero(pathStorage)
        needFlush.reserveCapacity(64)
        deferred.reserveCapacity(16)
        #if !os(Linux)
        watch(wakeFD)
        if fd >= 0 { watch(fd) }
        #endif
    }

    func start() {
        started.store(true, ordering: .relaxed)
        let thread = Thread { [self] in run() }
        thread.name = "photon-quic-\(shard)"
        thread.start()
    }

    /// Releases the socket of an engine that was made but never started (another failed to bind).
    func closeUnstarted() {
        Self.closeDescriptor(fd)
        commands.withLock { $0.finished = true }
        _ = runQueue.close()
    }

    deinit {
        // A started engine returns its index when its thread ends.
        if !started.load(ordering: .relaxed), let workerIndex { WorkerIndices.giveBack(workerIndex) }
        Self.closeDescriptor(wakeFD)
        if wakeWriteFD != wakeFD { Self.closeDescriptor(wakeWriteFD) }
        receiveBuffer.deallocate()
        sendBuffer.deallocate()
        pathStorage.deallocate()
        #if !os(Linux)
        Self.closeDescriptor(kq)
        kqEvents.deallocate()
        #endif
    }

    /// True on the engine thread (outside it, engine-confined state must not be touched).
    @inline(__always)
    var isEngineThread: Bool { runQueue.isLoopThread }

    // MARK: TaskExecutor

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        switch runQueue.enqueue(job) {
        case .queued: return
        case .wake: wake()
        case .closed: globalConcurrentExecutor.enqueue(ExecutorJob(job))
        }
    }

    // MARK: Commands

    /// Runs `work` on the engine thread, never inline: on the engine thread it runs after the
    /// ngtcp2 call in progress returns (no lock, no wake-up); from another thread it takes
    /// `commands`' lock and wakes the engine. Prefer a direct call when ``isEngineThread``.
    func perform(_ work: @escaping @Sendable () -> Void) {
        if isEngineThread && !finishedLocally {
            deferred.append(work)
            return
        }
        let runNow = commands.withLock { state -> Bool in
            if state.finished { return true }
            state.queue.append(work)
            return false
        }
        if runNow { return work() }
        commandsPending.store(true, ordering: .releasing)
        wake()
    }


    func wake() {
        var one: UInt64 = 1
        #if canImport(Glibc)
        _ = Glibc.write(wakeWriteFD, &one, 8)
        #else
        _ = Darwin.write(wakeWriteFD, &one, 1)   // a full pipe already wakes the thread
        #endif
    }

    /// Stops accepting new connections; connections already accepted keep running. Returns
    /// once the engine has stopped listening.
    func stopListening() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finished = commands.withLock { state -> Bool in
                state.listening = false
                if state.finished { return true }
                state.stopped.append(continuation)
                return false
            }
            if finished { return continuation.resume() }
            commandsPending.store(true, ordering: .releasing)
            wake()
        }
    }

    // MARK: Engine thread

    private func run() {
        if let workerIndex { WorkerThread.register(workerIndex) }
        // This thread's timeouts (#0187): HTTP/3 stream and connection timers of the tasks that
        // run here take no shard lock.
        let timers = LoopTimers()
        timers.install()
        let executor = asUnownedTaskExecutor()
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0)]
        var work: [@Sendable () -> Void] = []
        var stopped: [CheckedContinuation<Void, Never>] = []
        var flushing: [NGTCP2QUICConnection] = []
        var due: [NGTCP2QUICConnection] = []
        flushing.reserveCapacity(64)
        while true {
            // Work from other threads, only when some was queued.
            if commandsPending.load(ordering: .relaxed), commandsPending.exchange(false, ordering: .acquiringAndReleasing) {
                let stillListening = commands.withLock { state -> Bool in
                    swap(&work, &state.queue)
                    if !state.stopped.isEmpty {
                        stopped.append(contentsOf: state.stopped)
                        state.stopped.removeAll()
                    }
                    return state.listening
                }
                for item in work { item() }
                work.removeAll(keepingCapacity: true)
                if listening && !stillListening { stopAccepting() }
                for continuation in stopped { continuation.resume() }
                stopped.removeAll()
            }
            // Datagrams other engines forwarded (#0186, #0209).
            forwarded.popAll { datagram in
                #if !os(Linux)
                // #0217: an engine that took a routed path while busy; shard 0 holds it for a while.
                if case .busy(let hold) = datagram.kind {
                    return router?.engineIsBusy(Int(datagram.source), now: Libc.uptimeNanoseconds(), for: hold) ?? ()
                }
                #endif
                var remote = datagram.remote
                var local = datagram.local
                // `.route`: another engine asks shard 0 to choose the path's engine (#0217).
                // The bytes are the ring slot's (#0226): used only inside this body.
                guard datagram.bytes.count > 0 else { return }
                dispatch(datagram.bytes, remote: &remote, remoteLength: datagram.remoteLength, local: &local,
                         localLength: datagram.localLength, forwarded: datagram.kind == .datagram)
            }
            runDeferred()
            // Tasks the last pass resumed (and jobs other threads queued); they call ngtcp2
            // directly and mark connections to flush.
            runQueue.runJobs(on: executor)
            runDeferred()
            // Run to completion (#0213): jobs those jobs enqueued here (a request's task tree
            // starting, its handler, its send) run before the flush, so the response leaves in
            // the packet that acknowledges the request instead of an ACK-only packet first.
            // Bounded, so datagrams and timers are still read between rounds.
            var rounds = 1
            while rounds < Self.maxJobRounds && runQueue.hasLocalJobs {
                runQueue.runJobs(on: executor)
                runDeferred()
                rounds += 1
            }
            // Ends after the last connection, once no task sleeps on this thread's wheel (the
            // connections' tasks cancel their sleeps as they end).
            if !listening && connections.isEmpty && timers.count == 0 { break }

            // One flush per marked connection per pass (writes and credit grants batched).
            swap(&flushing, &needFlush)
            for connection in flushing {
                connection.needsFlush = false
                connection.flush()
            }
            flushing.removeAll(keepingCapacity: true)
            // #0223: the jobs that flush resumed (a response's send that ngtcp2 took: its task
            // ends the stream) run in this pass, and what they wrote is flushed, instead of in
            // a pass of their own after a `kevent` that only polls. Within the same bound.
            if rounds < Self.maxJobRounds && runQueue.hasLocalJobs {
                while rounds < Self.maxJobRounds && runQueue.hasLocalJobs {
                    runQueue.runJobs(on: executor)
                    runDeferred()
                    rounds += 1
                }
                swap(&flushing, &needFlush)
                for connection in flushing {
                    connection.needsFlush = false
                    connection.flush()
                }
                flushing.removeAll(keepingCapacity: true)
            }

            #if !os(Linux)
            closeEndedSockets()   // after the pass's work, so a datagram still queued is read (#0219)
            #endif
            // Block only when nothing is queued; otherwise only collect what is ready.
            let block = deferred.isEmpty && needFlush.isEmpty && runQueue.prepareToBlock { forwarded.hasItems }
            var timeout: Int32 = 0
            if block {
                let earliest = expiries.earliest
                let now = photon_quic_now()
                var wait: UInt64? = earliest == .max ? nil : (earliest <= now ? 0 : earliest - now)
                if let timer = timers.timeout() { wait = min(wait ?? .max, timer) }
                // Milliseconds, rounded up so a wake is never early.
                timeout = wait.map { Int32(min(($0 + 999_999) / 1_000_000, 1 << 30)) } ?? -1
            }
            #if os(Linux)
            fds[0].revents = 0
            fds[1].revents = 0
            let ready = poll(&fds, 2, timeout)
            if block { runQueue.didWake() }
            if ready < 0 && errno != EINTR { break }
            if fds[1].revents != 0 { drainWake() }
            if fds[0].revents != 0 { receiveDatagrams() }
            #else
            // kqueue (#0214): the wake pipe, the listener and the connections' own sockets.
            // A blocking wait is timed (#0217): the engine's busy share decides whether it takes
            // more client paths.
            let ready = waitForEvents(timeout: timeout, blocking: block)
            if block { runQueue.didWake() }
            if ready < 0 && errno != EINTR { break }
            reportLoadWhileServing()
            #endif
            handleExpiries(&due)
            timers.fireDue()   // resumed tasks run at the top of the next pass
        }
        for connection in Array(connections.values) { connection.terminate(nil) }
        #if !os(Linux)
        closeEndedSockets(reading: false)
        #endif
        for (_, context) in tlsContexts { photon_quic_ssl_ctx_free(context) }
        tlsContexts.removeAll()
        shards = []
        Self.closeDescriptor(fd)   // frees the port now; wakeFD stays open until deinit (wake() may still write)
        // Work queued after the last loop pass would never run: run it here, and from now on at
        // once in perform(_:). A task awaiting close() of a connection that already ended would
        // otherwise wait forever (#0162: a SIGTERM shutdown hung after load).
        finishedLocally = true
        runDeferred()
        let (lastWork, lastStopped) = commands.withLock { state -> ([@Sendable () -> Void], [CheckedContinuation<Void, Never>]) in
            state.finished = true
            defer { state.queue.removeAll(); state.stopped.removeAll() }
            return (state.queue, state.stopped)
        }
        for item in lastWork { item() }
        for continuation in lastStopped { continuation.resume() }
        // Tasks still running (draining, observers) continue on the global executor.
        for job in runQueue.close() { globalConcurrentExecutor.enqueue(ExecutorJob(job)) }
        if let workerIndex { WorkerIndices.giveBack(workerIndex) }
    }

    private func runDeferred() {
        while !deferred.isEmpty {
            let items = deferred
            deferred.removeAll(keepingCapacity: true)
            for item in items { item() }
        }
    }

    func drainWake() {
        var value: UInt64 = 0
        #if canImport(Glibc)
        _ = Glibc.read(wakeFD, &value, 8)
        #else
        while Darwin.read(wakeFD, &value, 8) > 0 {}
        #endif
    }

    // MARK: Platform

    /// A UDP socket, close-on-exec.
    static func datagramSocket(family: Int32) -> Int32 {
        #if canImport(Glibc)
        return socket(family, Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        #else
        let fd = socket(family, SOCK_DGRAM, 0)
        if fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return fd
        #endif
    }

    /// The descriptor the engine polls and the one ``wake()`` writes: an eventfd (both) on
    /// Linux, a non-blocking pipe on macOS.
    static func wakeDescriptors() -> (read: Int32, write: Int32)? {
        #if canImport(Glibc)
        let wake = eventfd(0, Int32(EFD_CLOEXEC | EFD_NONBLOCK))
        return wake >= 0 ? (wake, wake) : nil
        #else
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return nil }
        for end in ends {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
            _ = fcntl(end, F_SETFL, fcntl(end, F_GETFL) | O_NONBLOCK)
        }
        return (ends[0], ends[1])
        #endif
    }

    static func closeDescriptor(_ fd: Int32) {
        #if canImport(Glibc)
        _ = Glibc.close(fd)
        #else
        _ = Darwin.close(fd)
        #endif
    }

    private func stopAccepting() {
        listening = false
        acceptQueue.finish()
        acceptPending.removeAll()
        acceptPendingHead = 0
        if let waiter = acceptWaiter {
            acceptWaiter = nil
            waiter.continuation.resume(returning: .ended)
        }
        // Connections still in the handshake, or handed over but not taken, are closed.
        for connection in Array(connections.values) where !connection.isTaken {
            connection.closeNow(applicationError: closeApplicationError)
        }
    }

    /// Runs the timers of the connections whose expiry has passed. Each leaves the queue first
    /// and goes back in when its flush sets the next expiry.
    private func handleExpiries(_ due: inout [NGTCP2QUICConnection]) {
        let now = photon_quic_now()
        guard expiries.earliest <= now else { return }
        expiries.popDue(now: now, into: &due)
        expiriesHandled &+= due.count
        for connection in due { connection.handleExpiry(now: now) }
        due.removeAll(keepingCapacity: true)
    }

    func receiveDatagrams() {
        var remote = sockaddr_storage()
        var local = sockaddr_storage()
        for _ in 0..<64 {
            var remoteLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var localLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = photon_udp_recv(fd, receiveBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self), receiveBuffer.count,
                                        &remote, &remoteLength, &local, &localLength, port)
            if count < 0 {
                if errno == EINTR { continue }
                return   // EAGAIN: drained
            }
            dispatch(UnsafeRawBufferPointer(rebasing: receiveBuffer[0..<count]),
                     remote: &remote, remoteLength: remoteLength, local: &local, localLength: localLength)
        }
    }

    func dispatch(_ packet: UnsafeRawBufferPointer, remote: inout sockaddr_storage, remoteLength: socklen_t,
                          local: inout sockaddr_storage, localLength: socklen_t, forwarded: Bool = false, ownPath: Bool = false) {
        let bytes = packet.baseAddress!.assumingMemoryBound(to: UInt8.self)
        var versionCID = ngtcp2_version_cid()
        let decoded = ngtcp2_pkt_decode_version_cid(&versionCID, bytes, packet.count, Int(QUICConnectionID.serverLength))
        guard decoded == 0, let dcid = versionCID.dcid else { return }   // unsupported version or garbage
        let key = QUICConnectionID(dcid, count: versionCID.dcidlen)
        if !forwarded, routes[key] == nil, shards.count > 1, versionCID.dcidlen > 0 {
            #if os(Linux)
            // A short-header packet for a connection another engine issued the ID for.
            let owner = bytes[0] & 0x80 == 0 && versionCID.dcidlen == QUICConnectionID.serverLength
                && Int(dcid[0]) < shards.count ? Int(dcid[0]) : Int(shard)
            let kind = ForwardedDatagram.Kind.datagram
            #else
            // macOS (#0214, #0217): Initials too, to the engine shard 0 chooses for the path
            // (NGTCP2QUICEngine+Darwin.swift).
            let (owner, toRoute) = owner(of: bytes, versionCID: versionCID, remote: remote, local: local, ownPath: ownPath)
            let kind: ForwardedDatagram.Kind = toRoute ? .route : .datagram
            #endif
            if owner != Int(shard) {
                forward(packet, to: shards[owner], kind: kind, remote: remote, remoteLength: remoteLength,
                        local: local, localLength: localLength)
                return
            }
        }
        withUnsafeMutablePointer(to: &remote) { remotePointer in
            withUnsafeMutablePointer(to: &local) { localPointer in
                remotePointer.withMemoryRebound(to: ngtcp2_sockaddr.self, capacity: 1) { remoteAddress in
                    localPointer.withMemoryRebound(to: ngtcp2_sockaddr.self, capacity: 1) { localAddress in
                        var path = ngtcp2_path(local: ngtcp2_addr(addr: localAddress, addrlen: ngtcp2_socklen(localLength)),
                                               remote: ngtcp2_addr(addr: remoteAddress, addrlen: ngtcp2_socklen(remoteLength)),
                                               user_data: nil)
                        if let connection = routes[key] {
                            if bytes[0] & 0x80 != 0, connection.countsAsHandshaking, connection.originalDestination == key,
                               Self.isInitial(bytes[0], version: versionCID.version),
                               !connection.isOnAcceptedPath(remote: remotePointer, local: localPointer),
                               ngtcp2_accept(nil, bytes, packet.count) == 0 {
                                // #0235: the client's Initial again, still to the destination ID it
                                // chose, so it has heard nothing from the connection, and from
                                // another path than the one the connection was accepted on.
                                // ngtcp2 ignores packets from another path during the handshake,
                                // so that connection could only wait out its idle timeout (30 s)
                                // while the client's retransmissions went to it unanswered: it
                                // was accepted on a path the client cannot be reached on (its NAT
                                // rebound, or the first datagram's address was recorded wrong).
                                // A new connection on this path replaces it, if this datagram can
                                // start one (a client's Initial datagram of full size).
                                connection.terminate(nil)
                                handshakesRestarted &+= 1
                                accept(bytes, count: packet.count, path: &path, remote: remotePointer.pointee, local: localPointer.pointee)
                            } else {
                                connection.receive(bytes, count: packet.count, path: &path)
                            }
                        } else {
                            accept(bytes, count: packet.count, path: &path, remote: remotePointer.pointee, local: localPointer.pointee)
                        }
                    }
                }
            }
        }
    }

    /// Whether a long-header packet is an Initial (QUIC v1 type 0, v2 type 1, RFC 9369).
    static func isInitial(_ first: UInt8, version: UInt32) -> Bool {
        let type = (first & 0x30) >> 4
        return version == 0x6b33_43cf ? type == 1 : type == 0
    }

    /// Copies a datagram to the engine that owns its connection, on this engine's own ring in
    /// the target (#0209). The copy goes into the ring slot's own buffer (#0226), which the
    /// ring reuses lap after lap: on macOS shard 0 forwards the first two Initials of every
    /// connection it hands off, so this allocates nothing once each slot has been used. If the
    /// target has ended, the datagram is never read (its connections are gone anyway).
    private func forward(_ packet: UnsafeRawBufferPointer, to target: NGTCP2QUICEngine, kind: ForwardedDatagram.Kind,
                         remote: sockaddr_storage, remoteLength: socklen_t, local: sockaddr_storage, localLength: socklen_t) {
        guard Int(shard) < target.forwarded.producers else { return }
        let source = shard
        let pushed = target.forwarded.ring(for: Int(shard)).push(copying: packet) { bytes in
            ForwardedDatagram(kind: kind, source: source, bytes: bytes, remote: remote, remoteLength: remoteLength,
                              local: local, localLength: localLength)
        }
        guard pushed else { return }   // full: dropped
        if target.runQueue.wakeNeeded() { target.wake() }
    }

    // MARK: Accepting (#0209, engine-confined)

    /// What an acceptor's wait ended with.
    enum AcceptWait: Sendable {
        case ready
        case ended
        case cancelled
    }

    /// A connection whose handshake completed (engine thread, inside an ngtcp2 callback): for
    /// the engine's acceptor, or the listener-wide queue. False when nobody can take it (over
    /// the limit, or the listener stopped).
    func handOver(_ connection: NGTCP2QUICConnection) -> Bool {
        guard acceptsLocally else { return acceptQueue.trySend(connection) }
        guard listening, acceptPending.count - acceptPendingHead < pendingConnectionLimit else { return false }
        acceptPending.append(connection)
        if let waiter = acceptWaiter {
            acceptWaiter = nil
            waiter.continuation.resume(returning: .ready)   // a thread-local enqueue
        }
        return true
    }

    /// The acceptor of generation `epoch`: the next connection handed over, or `nil`. On the
    /// engine thread (where the server's acceptor runs) a direct call; from another thread (an
    /// engine without a worker index, or after the engine ended) through ``perform(_:)``.
    func takeAccepted(epoch: UInt64) async -> NGTCP2QUICConnection? {
        if isEngineThread && !finishedLocally { return takeAcceptedNow(epoch: epoch) }
        return await withCheckedContinuation { continuation in
            perform { [self] in continuation.resume(returning: takeAcceptedNow(epoch: epoch)) }
        }
    }

    private func takeAcceptedNow(epoch: UInt64) -> NGTCP2QUICConnection? {
        guard listening, acceptsLocally, epoch >= acceptMinimumEpoch,
              acceptPendingHead < acceptPending.count else { return nil }
        let connection = acceptPending[acceptPendingHead]
        acceptPendingHead += 1
        if acceptPendingHead == acceptPending.count {
            acceptPending.removeAll(keepingCapacity: true)
            acceptPendingHead = 0
        }
        connection.markTaken()
        return connection
    }

    /// The acceptor of generation `epoch` waits until a connection may be ready (`.ready`), or
    /// the engine stopped listening or its generation was detached (`.ended`). Like
    /// ``takeAccepted(epoch:)``, direct on the engine thread, through ``perform(_:)`` elsewhere.
    func waitForAccepted(epoch: UInt64) async -> AcceptWait {
        let id = UInt64.random(in: 0 ... .max)   // tells this wait apart for its cancellation
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<AcceptWait, Never>) in
                if Task.isCancelled { return continuation.resume(returning: .cancelled) }
                if isEngineThread && !finishedLocally {
                    registerAcceptWait(epoch: epoch, id: id, continuation)
                } else {
                    perform { [self] in registerAcceptWait(epoch: epoch, id: id, continuation) }
                }
            }
        } onCancel: {
            perform { [self] in
                guard let waiter = acceptWaiter, waiter.id == id else { return }
                acceptWaiter = nil
                waiter.continuation.resume(returning: .cancelled)
            }
        }
    }

    /// Engine thread (or after it ended): answers at once, or parks the acceptor until a
    /// connection is handed over, the engine stops listening or a restart detaches it.
    private func registerAcceptWait(epoch: UInt64, id: UInt64, _ continuation: CheckedContinuation<AcceptWait, Never>) {
        guard !finishedLocally, listening, acceptsLocally, epoch >= acceptMinimumEpoch else {
            return continuation.resume(returning: .ended)
        }
        if acceptPendingHead < acceptPending.count { return continuation.resume(returning: .ready) }
        if let superseded = acceptWaiter {
            // Another generation's acceptor (a restart in progress): the newer one waits.
            guard superseded.epoch < epoch else { return continuation.resume(returning: .ended) }
            superseded.continuation.resume(returning: .ended)
        }
        acceptWaiter = (epoch, id, continuation)
    }

    /// Ends acceptors older than `epoch` (a restart handed the listener to a new generation).
    /// Engine thread.
    func detachAcceptors(before epoch: UInt64) {
        acceptMinimumEpoch = max(acceptMinimumEpoch, epoch)
        if let waiter = acceptWaiter, waiter.epoch < epoch {
            acceptWaiter = nil
            waiter.continuation.resume(returning: .ended)
        }
    }

    /// From now on connections go to the listener-wide queue, with those waiting here.
    /// Engine thread.
    func useSharedAcceptQueue() {
        guard acceptsLocally else { return }
        acceptsLocally = false
        for connection in acceptPending[acceptPendingHead...] where !acceptQueue.trySend(connection) {
            connection.closeNow(applicationError: closeApplicationError)
        }
        acceptPending.removeAll()
        acceptPendingHead = 0
        if let waiter = acceptWaiter {
            acceptWaiter = nil
            waiter.continuation.resume(returning: .ended)
        }
    }

    private func accept(_ bytes: UnsafePointer<UInt8>, count: Int, path: inout ngtcp2_path,
                        remote: sockaddr_storage, local: sockaddr_storage) {
        guard listening else { return }
        guard handshaking < maxHandshaking else { return }
        var header = ngtcp2_pkt_hd()
        guard ngtcp2_accept(&header, bytes, count) == 0 else { return }
        guard let context = currentTLSContext() else { return }
        let connection = NGTCP2QUICConnection(engine: self, remote: remote, local: local)
        guard connection.open(context: context, header: &header, path: &path) else { return }
        connections[ObjectIdentifier(connection)] = connection
        #if !os(Linux)
        if connectedSockets { attachSocket(connection) }
        #endif
        handshaking += 1
        connection.countsAsHandshaking = true
        connection.addInitialRoutes(original: QUICConnectionID(header.dcid))
        connection.receive(bytes, count: count, path: &path, accepting: true)
        #if !os(Linux)
        reportLoadAfterAccepting()
        #endif
    }

    /// The QUIC TLS context for the store's current identity (made on first use).
    private func currentTLSContext() -> OpaquePointer? {
        let identity = identityStore.identity
        #if os(Linux)
        let id = ObjectIdentifier(identity.context)
        #else
        let id = ObjectIdentifier(identity.secIdentity)
        #endif
        if let last = tlsContexts.last, last.identity == id { return last.context }
        #if os(Linux)
        let base = identity.context.pointer
        #else
        // macOS (#0186): the Security.framework identity's PKCS#12 bytes, loaded into OpenSSL
        // in memory. An identity built in memory (ACME) has none: no QUIC handshake.
        guard let source = identity.pkcs12Source,
              let base = source.bytes.withUnsafeBufferPointer({ bytes in
                  photon_quic_identity_from_pkcs12(bytes.baseAddress, bytes.count, source.password)
              }) else { return nil }
        defer { photon_quic_identity_free(base) }
        #endif
        // One ticket key per identity, copied into each engine's context (#0223).
        let made = alpnWire.withUnsafeBufferPointer { alpn in
            identity.sessionTicketKey.withUnsafeBufferPointer { key in
                photon_quic_ssl_ctx_new(base, alpn.baseAddress, UInt32(alpn.count), key.baseAddress, key.count)
            }
        }
        guard let made else { return nil }
        tlsContexts.append((id, made))
        return made
    }

    // MARK: Routing (engine-confined)

    func addRoute(_ id: QUICConnectionID, to connection: NGTCP2QUICConnection) { routes[id] = connection }
    func removeRoute(_ id: QUICConnectionID, of connection: NGTCP2QUICConnection) {
        if routes[id] === connection { routes.removeValue(forKey: id) }
    }

    func remove(_ connection: NGTCP2QUICConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        connection.handshakeEnded()
        expiries.remove(connection)
        for id in connection.routeIDs where routes[id] === connection { routes.removeValue(forKey: id) }
        #if !os(Linux)
        detachSocket(connection)
        #endif
    }

    /// Sends one datagram on `path` (the addresses ngtcp2 chose). A full socket buffer drops it;
    /// QUIC's loss recovery sends it again.
    func send(_ count: Int, path: ngtcp2_path, for connection: NGTCP2QUICConnection) {
        #if !os(Linux)
        // On the connection's own socket while the path is still its peer (#0214).
        if connection.socket >= 0, connection.sendsOnSocket(path) { return sendConnected(count, on: connection.socket) }
        // The connection's current path changed (the client's NAT rebound it, or it migrated):
        // the connection moves to a socket of its own for the new path (#0234), as a new
        // connection on that path would get, instead of sending every packet through shard 0's
        // socket, which other engines then share (and Darwin refuses a non-blocking send on a
        // socket another thread is sending on: EWOULDBLOCK, the datagram lost).
        if connectedSockets, !connection.sendsOnSocket(path), connection.isCurrentPath(path) {
            moveSocket(connection, to: path)
            if connection.socket >= 0 { return sendConnected(count, on: connection.socket) }
        }
        // A probe of another path (a client's probing path, or the old path after a rebinding),
        // or no socket of its own: the listener's socket.
        let fd = self.fd >= 0 ? self.fd : (shards.first?.fd ?? -1)
        listenerSends &+= 1
        // Another engine may be sending on it at the same moment: Darwin then fails this
        // non-blocking send with EWOULDBLOCK instead of waiting for the socket's lock (#0234).
        // Rare once paths have their own sockets; tried again a few times instead of lost.
        for _ in 0..<4 {
            let sent = photon_udp_send(fd, sendBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count,
                                       path.remote.addr, socklen_t(path.remote.addrlen),
                                       path.local.addr, socklen_t(path.local.addrlen))
            if sent >= 0 || (errno != EWOULDBLOCK && errno != EAGAIN) { return }
        }
        #else
        _ = photon_udp_send(fd, sendBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count,
                            path.remote.addr, socklen_t(path.remote.addrlen),
                            path.local.addr, socklen_t(path.local.addrlen))
        #endif
    }
}

/// The engine's connection expiries: an indexed binary min-heap (engine-confined). Each
/// connection keeps its own position (``NGTCP2QUICConnection/expiryIndex``), so a connection whose
/// expiry changes after every flush moves in O(log n), and the engine finds the next timeout
/// without scanning every connection on each pass (#0191).
struct QUICExpiryQueue {
    private var heap: [NGTCP2QUICConnection] = []

    /// The earliest expiry, or `.max` when no connection has one.
    var earliest: UInt64 { heap.first?.expiry ?? .max }

    var count: Int { heap.count }

    /// Puts `connection` where its current ``NGTCP2QUICConnection/expiry`` belongs (out of the queue
    /// when it has none).
    mutating func update(_ connection: NGTCP2QUICConnection) {
        if connection.expiry == .max { return remove(connection) }
        let index = connection.expiryIndex
        if index < 0 {
            connection.expiryIndex = heap.count
            heap.append(connection)
            siftUp(heap.count - 1)
        } else {
            siftUp(index)
            siftDown(connection.expiryIndex)
        }
    }

    mutating func remove(_ connection: NGTCP2QUICConnection) {
        let index = connection.expiryIndex
        guard index >= 0 else { return }
        connection.expiryIndex = -1
        let last = heap.removeLast()
        guard index < heap.count else { return }
        heap[index] = last
        last.expiryIndex = index
        siftUp(index)
        siftDown(last.expiryIndex)
    }

    /// Moves every connection whose expiry is at or before `now` out of the queue into `due`.
    mutating func popDue(now: UInt64, into due: inout [NGTCP2QUICConnection]) {
        while let first = heap.first, first.expiry <= now {
            remove(first)
            due.append(first)
        }
    }

    private mutating func siftUp(_ start: Int) {
        var index = start
        let item = heap[index]
        while index > 0 {
            let parent = (index - 1) / 2
            guard heap[parent].expiry > item.expiry else { break }
            heap[index] = heap[parent]
            heap[index].expiryIndex = index
            index = parent
        }
        heap[index] = item
        item.expiryIndex = index
    }

    private mutating func siftDown(_ start: Int) {
        var index = start
        let item = heap[index]
        let count = heap.count
        while true {
            let left = 2 * index + 1
            guard left < count else { break }
            let right = left + 1
            let child = right < count && heap[right].expiry < heap[left].expiry ? right : left
            guard heap[child].expiry < item.expiry else { break }
            heap[index] = heap[child]
            heap[index].expiryIndex = index
            index = child
        }
        heap[index] = item
        item.expiryIndex = index
    }
}

/// A datagram copied to the engine that owns its connection (#0186), or a note from one engine
/// to shard 0 (#0217), on the source engine's own ring in the target.
struct ForwardedDatagram: @unchecked Sendable {
    // @unchecked: sockaddr_storage is a plain C value.
    enum Kind: Equatable {
        /// For the target's connections (or to accept): not routed again.
        case datagram
        /// macOS: for shard 0 to route, a datagram that may start a connection on a path the
        /// source engine does not know (#0217).
        case route
        /// macOS: the source engine accepted a connection while busy, or found itself busy
        /// (#0224); shard 0 gives new paths to the next engine for `hold` ns (#0217). No bytes.
        case busy(hold: UInt64)
    }
    let kind: Kind
    /// The engine that sent it.
    let source: UInt8
    /// The datagram, in the ring slot's own buffer (``HandoffRing/push(copying:_:)``, #0226):
    /// valid only inside the `popAll` body that receives it. Empty for `.busy`.
    let bytes: UnsafeRawBufferPointer
    let remote: sockaddr_storage
    let remoteLength: socklen_t
    let local: sockaddr_storage
    let localLength: socklen_t

    init(kind: Kind = .datagram, source: UInt8 = 0, bytes: UnsafeRawBufferPointer, remote: sockaddr_storage, remoteLength: socklen_t,
         local: sockaddr_storage, localLength: socklen_t) {
        self.kind = kind
        self.source = source
        self.bytes = bytes
        self.remote = remote
        self.remoteLength = remoteLength
        self.local = local
        self.localLength = localLength
    }

    /// The note that engine `source` is busy: shard 0 holds it for `hold` ns.
    init(busyFrom source: UInt8, hold: UInt64) {
        self.init(kind: .busy(hold: hold), source: source, bytes: UnsafeRawBufferPointer(start: nil, count: 0), remote: sockaddr_storage(), remoteLength: 0,
                  local: sockaddr_storage(), localLength: 0)
    }
}

/// A QUIC connection ID as a fixed-size, allocation-free dictionary key.
struct QUICConnectionID: Hashable, Sendable {
    /// The length of the connection IDs this server issues (photon_quic.c).
    static let serverLength = 18
    var length: UInt8
    var a: UInt64 = 0, b: UInt64 = 0, c: UInt32 = 0

    init(_ bytes: UnsafePointer<UInt8>, count: Int) {
        length = UInt8(min(count, 20))
        var raw = (UInt64(0), UInt64(0), UInt32(0))
        withUnsafeMutableBytes(of: &raw) { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(start: bytes, count: Int(length)))
        }
        (a, b, c) = raw
    }

    init(_ cid: ngtcp2_cid) {
        var cid = cid
        let count = cid.datalen
        self = withUnsafeBytes(of: &cid.data) { raw in
            QUICConnectionID(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: count)
        }
    }
}
#endif
