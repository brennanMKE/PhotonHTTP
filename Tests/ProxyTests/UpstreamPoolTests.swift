import Foundation
import HTTPCore
import NetworkTransport
@testable import Proxy
import Synchronization
import Testing

// #0120: connection limits, the bounded wait queue, idle eviction and the liveness check.

private func get(_ path: String = "/cl") -> UpstreamRequest {
    UpstreamRequest(method: .get, target: path, host: "127.0.0.1", headers: HTTPFields())
}

private func options(_ pool: UpstreamPoolPolicy) -> UpstreamSendOptions {
    UpstreamSendOptions(pool: pool)
}

private func poolEventually(_ limit: Duration = .seconds(5), _ condition: () -> Bool) async throws {
    let end = ContinuousClock.now + limit
    while !condition(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct UpstreamPoolTests {
    @Test func requestsOverTheLimitWaitForAConnection() async throws {
        let upstream = try await TinyUpstream()
        let client = UpstreamHTTP1Client()
        let target = UpstreamTarget(address: .tcp(host: "127.0.0.1", port: upstream.port))
        let pool = UpstreamPoolPolicy(maxConnections: 1, maxQueue: 4, queueTimeout: .seconds(10))
        // The first response's body is not read yet, so its connection stays checked out.
        let first = try await client.send(get(), body: .empty, to: target, options: options(pool))
        #expect(client.openCount(for: target.address) == 1)
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    let r = try await client.send(get(), body: .empty, to: target, options: options(pool))
                    return try await collect(r.body)
                }
            }
            try await eventually { client.waitingCount(for: target.address) == 2 }
            #expect(client.waitingCount(for: target.address) == 2)
            #expect(try await collect(first.body) == "hello")
            for try await body in group { #expect(body == "hello") }
        }
        #expect(client.connectionsOpened == 1)
        #expect(client.openCount(for: target.address) == 1)
        #expect(client.waitingCount(for: target.address) == 0)
        await client.shutdown()
        await upstream.stop()
    }

    @Test func fullQueueAndQueueTimeoutAreExhaustion() async throws {
        let upstream = try await TinyUpstream()
        let client = UpstreamHTTP1Client()
        let target = UpstreamTarget(address: .tcp(host: "127.0.0.1", port: upstream.port))
        let first = try await client.send(get(), body: .empty, to: target,
                                          options: options(UpstreamPoolPolicy(maxConnections: 1)))
        // No queue: refused at once.
        await #expect(throws: UpstreamError.poolExhausted) {
            _ = try await client.send(get(), body: .empty, to: target,
                                      options: options(UpstreamPoolPolicy(maxConnections: 1, maxQueue: 0)))
        }
        // A queue, but nothing is released within the timeout.
        let start = ContinuousClock.now
        await #expect(throws: UpstreamError.poolExhausted) {
            _ = try await client.send(get(), body: .empty, to: target,
                                      options: options(UpstreamPoolPolicy(maxConnections: 1, queueTimeout: .milliseconds(100))))
        }
        #expect(ContinuousClock.now - start >= .milliseconds(100))
        #expect(client.waitingCount(for: target.address) == 0)
        // The held connection still completes and is pooled; the next request reuses it.
        #expect(try await collect(first.body) == "hello")
        let next = try await client.send(get(), body: .empty, to: target,
                                         options: options(UpstreamPoolPolicy(maxConnections: 1, maxQueue: 0)))
        #expect(try await collect(next.body) == "hello")
        #expect(client.connectionsOpened == 1)
        await client.shutdown()
        await upstream.stop()
    }

    @Test func failedConnectGivesTheSlotBack() async throws {
        // A port with nothing listening: bind, read the port, close.
        let listener = try BSDSocketListener()
        let port = try await listener.start()
        await listener.close()
        let client = UpstreamHTTP1Client()
        let target = UpstreamTarget(address: .tcp(host: "127.0.0.1", port: port))
        let pool = UpstreamPoolPolicy(maxConnections: 1, maxQueue: 0)
        for _ in 0..<3 {
            await #expect(throws: UpstreamError.self) {
                _ = try await client.send(get(), body: .empty, to: target, options: options(pool))
            }
            #expect(client.openCount(for: target.address) == 0)
        }
    }

    @Test func droppedResponseGivesTheSlotBack() async throws {
        let upstream = try await TinyUpstream()
        let client = UpstreamHTTP1Client()
        let target = UpstreamTarget(address: .tcp(host: "127.0.0.1", port: upstream.port))
        let pool = UpstreamPoolPolicy(maxConnections: 1, maxQueue: 0)
        for _ in 0..<3 {
            // The body is never read or discarded (a response dropped unsent).
            _ = try await client.send(get(), body: .empty, to: target, options: options(pool))
            #expect(client.openCount(for: target.address) == 0)
        }
        #expect(client.connectionsOpened == 3)
        await client.shutdown()
        await upstream.stop()
    }

    @Test func idleConnectionsExpire() async throws {
        // One thread: pooled connections are reused per thread (#0207).
        try await ProxyTestThread.run {
            let upstream = try await TinyUpstream()
            let client = UpstreamHTTP1Client()
            let target = UpstreamTarget(address: .tcp(host: "127.0.0.1", port: upstream.port))
            let pool = UpstreamPoolPolicy(idleTimeout: .milliseconds(50))
            #expect(try await collect(client.send(get(), body: .empty, to: target, options: options(pool)).body) == "hello")
            #expect(client.idleCount(for: target.address) == 1)
            try await Task.sleep(for: .milliseconds(120))
            // Checkout skips (and closes) the expired connection.
            #expect(try await collect(client.send(get(), body: .empty, to: target, options: options(pool)).body) == "hello")
            #expect(client.connectionsOpened == 2)
            #expect(client.openCount(for: target.address) == 1)
            // The periodic sweep closes it without traffic.
            try await Task.sleep(for: .milliseconds(120))
            await client.evictIdleConnections(all: false)
            #expect(client.idleCount(for: target.address) == 0)
            #expect(client.openCount(for: target.address) == 0)
            await client.shutdown()
            await upstream.stop()
        }
    }

    @Test func sweepClosesConnectionsTheUpstreamClosed() async throws {
        let upstream = try await ScriptedUpstream { conn, _, _ in
            // Keep-alive framing, then the upstream closes the idle connection.
            await ScriptedUpstream.send(conn, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok")
        }
        let client = UpstreamHTTP1Client()
        let target = upstream.target
        let r = try await client.send(get("/"), body: .empty, to: target, options: options(UpstreamPoolPolicy(idleTimeout: nil)))
        #expect(try await collect(r.body) == "ok")
        #expect(client.idleCount(for: target.address) == 1)
        try await eventually { !(client.pools.idleConnection(target.address)?.transport.isIdleAndOpen ?? false) }
        await client.evictIdleConnections(all: false)
        #expect(client.idleCount(for: target.address) == 0)
        #expect(client.openCount(for: target.address) == 0)
        await upstream.stop()
    }

    @Test func proxyAnswers503WhenThePoolIsExhausted() async throws {
        let proxy = ReverseProxy(mounts: [ProxyMount(path: "/", upstreams: [upstream])],
                                 client: FakeUpstreamClient { throw UpstreamError.poolExhausted })
        #expect(try await send(proxy, "/x").status == .serviceUnavailable)
    }

    @Test func sweepInterval() {
        #expect(ReverseProxy.sweepInterval([]) == .seconds(30))
        #expect(ReverseProxy.sweepInterval([nil, .seconds(10)]) == .seconds(5))
        #expect(ReverseProxy.sweepInterval([.milliseconds(100)]) == .seconds(1))
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct UpstreamInterimResponseTests {
    @Test func interimResponsesAreConsumed() async throws {
        let upstream = try await ScriptedUpstream { conn, _, _ in
            await ScriptedUpstream.send(conn, "HTTP/1.1 100 Continue\r\n\r\n"
                + "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n"
                + "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nx-final: 1\r\n\r\nok")
        }
        let client = UpstreamHTTP1Client()
        let r = try await client.send(get("/"), body: .empty, to: upstream.target)
        #expect(r.status.code == 200)
        #expect(header(r.headers, "x-final") == ["1"])
        #expect(header(r.headers, "link").isEmpty)
        #expect(try await collect(r.body) == "ok")
        await client.shutdown()
        await upstream.stop()
    }
}

/// Runs jobs on one dedicated thread registered as a ``WorkerThread``, like an epoll loop.
final class ProxyTestWorker: TaskExecutor, @unchecked Sendable {
    // @unchecked: `jobs` is guarded by `condition`.
    static let index = WorkerThread.capacity - 3
    static let shared = ProxyTestWorker()

    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []

    private init() {
        let thread = Thread { [self] in
            WorkerThread.register(Self.index)
            let executor = asUnownedTaskExecutor()
            while true {
                condition.lock()
                while jobs.isEmpty { condition.wait() }
                let batch = jobs
                jobs.removeAll()
                condition.unlock()
                for job in batch { job.runSynchronously(on: executor) }
            }
        }
        thread.start()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }
}

/// #0194, #0207: per-thread upstream pools and lock-free balancing.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct UpstreamWorkerPoolTests {
    @Test func workerThreadPoolsAndReusesItsOwnConnections() async throws {
        let upstream = try await TinyUpstream()
        let client = UpstreamHTTP1Client()
        let target = UpstreamTarget(address: .tcp(host: "127.0.0.1", port: upstream.port))
        let bodies = try await withTaskExecutorPreference(ProxyTestWorker.shared) { () async throws -> [String] in
            var bodies: [String] = []
            for _ in 0..<3 {
                let response = try await client.send(get(), body: .empty, to: target, options: options(UpstreamPoolPolicy()))
                bodies.append(try await collect(response.body))
                precondition(WorkerThread.current == ProxyTestWorker.index)
            }
            return bodies
        }
        #expect(bodies == ["hello", "hello", "hello"])
        #expect(client.connectionsOpened == 1)
        // Pooled in the worker's row; nothing in the capped table.
        #expect(client.idleCount(for: target.address) == 1)
        #expect(client.pools.cappedIdleCount(target.address) == 0)
        // A request on another thread opens its own connection (rows are not shared).
        let other = try await ProxyTestThread.run {
            try await collect(client.send(get(), body: .empty, to: target, options: options(UpstreamPoolPolicy())).body)
        }
        #expect(other == "hello")
        #expect(client.connectionsOpened == 2)
        #expect(client.pools.cappedIdleCount(target.address) == 0)
        #expect(client.idleCount(for: target.address) == 2)
        // The sweep (off the worker) reaches every row.
        await client.evictIdleConnections(all: true)
        #expect(client.idleCount(for: target.address) == 0)
        await upstream.stop()
    }

    @Test func cappedPolicyOnAWorkerUsesTheCappedTable() async throws {
        let upstream = try await TinyUpstream()
        let client = UpstreamHTTP1Client()
        let target = UpstreamTarget(address: .tcp(host: "127.0.0.1", port: upstream.port))
        let pool = UpstreamPoolPolicy(maxConnections: 1, maxQueue: 0)
        try await withTaskExecutorPreference(ProxyTestWorker.shared) {
            for _ in 0..<2 {
                let response = try await client.send(get(), body: .empty, to: target, options: options(pool))
                #expect(try await collect(response.body) == "hello")
            }
        }
        #expect(client.connectionsOpened == 1)
        #expect(client.pools.cappedIdleCount(target.address) == 1)
        #expect(client.openCount(for: target.address) == 1)
        await client.shutdown()
        await upstream.stop()
    }

    @Test func everyThreadRotatesOnItsOwn() async {
        let balancer = UpstreamBalancer(count: 3, policy: UpstreamHealthPolicy(maxFailures: 1, cooldown: .seconds(10)))
        let orders = await withTaskExecutorPreference(ProxyTestWorker.shared) { () -> [[Int]] in
            (0..<4).map { _ in balancer.order() }
        }
        // The worker's rotation starts at its own index; each call moves it by one.
        let start = ProxyTestWorker.index % 3
        #expect(orders.map(\.first) == (0..<4).map { (start + $0) % 3 })
        // Another thread has a rotation of its own, starting at its own index.
        let (index, firsts) = await ProxyTestThread.run { () -> (Int, [Int?]) in
            (ThreadIndex.current!, (0..<3).map { _ in balancer.order().first })
        }
        #expect(firsts == (0..<3).map { (index + $0) % 3 })
        // The worker's position did not move.
        let next = await withTaskExecutorPreference(ProxyTestWorker.shared) { balancer.order().first }
        #expect(next == (start + 4) % 3)
        balancer.recordFailure(1)
        #expect(!balancer.isUp(1))
        let skipped = await withTaskExecutorPreference(ProxyTestWorker.shared) { balancer.order() }
        #expect(!skipped.contains(1))
        balancer.recordSuccess(1)
        #expect(balancer.isUp(1))
    }
}

/// Runs a closure on a dedicated thread (not a worker) that keeps running its jobs: like one
/// of Network.framework's queue threads, it has a ``ThreadIndex`` of its own.
final class ProxyTestThread: TaskExecutor, @unchecked Sendable {
    static let shared = ProxyTestThread()

    private let condition = NSCondition()
    private var jobs: [UnownedJob] = []

    private init() {
        Thread { [self] in
            let executor = asUnownedTaskExecutor()
            while true {
                condition.lock()
                while jobs.isEmpty { condition.wait() }
                let batch = jobs
                jobs.removeAll()
                condition.unlock()
                for job in batch { job.runSynchronously(on: executor) }
            }
        }.start()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    static func run<R: Sendable>(_ body: @Sendable () async throws -> R) async rethrows -> R {
        try await withTaskExecutorPreference(shared) { try await body() }
    }
}
