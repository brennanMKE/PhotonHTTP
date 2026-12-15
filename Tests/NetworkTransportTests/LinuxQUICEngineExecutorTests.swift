#if os(Linux) && OpenSSL // the ngtcp2 QUIC engine (#0162); macOS QUIC is Network.framework
import Foundation
import HTTPCore
import HTTPTestSupport
@testable import NetworkTransport
import Glibc
import Testing

/// The ngtcp2 engine as its connections' `TaskExecutor` (#0191): tasks that prefer it run on
/// its thread (a worker thread with its own timer wheel), it keeps serving them after it ends,
/// and its expiry queue orders connections without a scan.
@Suite struct LinuxQUICEngineExecutorTests {
    static func makeListener() throws -> QUICListener {
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        return try QUICListener(configuration: .init(host: "127.0.0.1", port: 0), identity: identity)
    }

    @Test(.enabled(if: QUICListener.isAvailable), .timeLimit(.minutes(1)))
    func tasksRunOnTheEngineThread() async throws {
        let listener = try Self.makeListener()
        _ = try await listener.start()
        let engine = try #require(listener.engines.withLock { $0.first })
        let index = engine.workerIndex
        let (onEngine, before, hasWheel, after, stillOnEngine) = try await Task(executorPreference: engine) {
            let onEngine = engine.isEngineThread
            let before = WorkerThread.current
            let hasWheel = LoopTimers.current != nil
            try await LoopTimer.sleep(for: .milliseconds(20))   // fires from the engine's poll timeout
            return (onEngine, before, hasWheel, WorkerThread.current, engine.isEngineThread)
        }.value
        #expect(onEngine)
        #expect(stillOnEngine)
        #expect(hasWheel)
        #expect(before == index)
        #expect(after == index)
        if let index { #expect(index >= WorkerIndices.loopCount) }
        await listener.close()
    }

    /// After the listener closed and the engine thread ended, a task that prefers the engine
    /// still runs (on the global executor).
    @Test(.enabled(if: QUICListener.isAvailable), .timeLimit(.minutes(1)))
    func tasksOutliveTheEngineThread() async throws {
        let listener = try Self.makeListener()
        _ = try await listener.start()
        let engine = try #require(listener.engines.withLock { $0.first })
        await listener.close()
        // The thread ends right after it stopped listening (no connections, no timers).
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.commands.withLock({ !$0.finished }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(engine.commands.withLock { $0.finished })
        let ran = await Task(executorPreference: engine) {
            await Task.yield()
            return engine.isEngineThread
        }.value
        #expect(ran == false)
    }

    @Test(.enabled(if: QUICListener.isAvailable), .timeLimit(.minutes(1)))
    func expiryQueueOrdersConnections() async throws {
        let listener = try Self.makeListener()
        _ = try await listener.start()
        let engine = try #require(listener.engines.withLock { $0.first })
        // Engine-confined state is only touched on the engine thread.
        let ok = await Task(executorPreference: engine) { () -> Bool in
            var queue = QUICExpiryQueue()
            let connections = (0..<200).map { _ in
                QUICConnection(engine: engine, remote: sockaddr_storage(), local: sockaddr_storage())
            }
            var generator = SystemRandomNumberGenerator()
            for round in 0..<2_000 {
                let connection = connections[Int.random(in: 0..<connections.count, using: &generator)]
                if round % 7 == 0 {
                    queue.remove(connection)
                    connection.expiry = .max
                } else {
                    connection.expiry = UInt64.random(in: 1...1_000_000, using: &generator)
                    queue.update(connection)
                }
                let expected = connections.map(\.expiry).min() ?? .max
                if queue.earliest != expected { return false }
            }
            var due: [QUICConnection] = []
            queue.popDue(now: 500_000, into: &due)
            let duePart = due.allSatisfy { $0.expiry <= 500_000 && $0.expiryIndex == -1 }
            let rest = connections.filter { $0.expiry <= 500_000 }.count == due.count
            return duePart && rest && queue.earliest > 500_000
        }.value
        #expect(ok)
        await listener.close()
    }
}
#endif
