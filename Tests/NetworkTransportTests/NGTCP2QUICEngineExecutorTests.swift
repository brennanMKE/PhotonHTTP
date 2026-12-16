// The ngtcp2 QUIC engine (#0162): Linux, and macOS builds with the NGTCP2 trait (#0186).
#if HTTP3 && ((os(Linux) && OpenSSL) || NGTCP2)
import Foundation
import HTTPCore
import HTTPTestSupport
@testable import NetworkTransport
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif
import Testing

/// The ngtcp2 engine as its connections' `TaskExecutor` (#0191): tasks that prefer it run on
/// its thread (a worker thread with its own timer wheel), it keeps serving them after it ends,
/// and its expiry queue orders connections without a scan. Serialized: one test holds every
/// free worker index for a moment.
@Suite(.serialized) struct NGTCP2QUICEngineExecutorTests {
    /// `engineThreads` `nil`: the default `QUICConfiguration`.
    static func makeListener(engineThreads: Int? = 1) throws -> NGTCP2QUICListener {
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        return try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0,
                                                           quic: engineThreads.map { QUICConfiguration(engineThreads: $0) } ?? QUICConfiguration()),
                                      identity: identity)
    }

    /// Each engine of a sharded listener (#0186) is its own executor, with its own worker index
    /// and timer wheel: a task that prefers engine k runs on engine k's thread.
    @Test(.enabled(if: NGTCP2QUICListener.isAvailable), .timeLimit(.minutes(1)))
    func everyShardIsItsOwnExecutor() async throws {
        let listener = try Self.makeListener(engineThreads: 4)
        _ = try await listener.start()
        let engines = listener.engines.withLock { $0 }
        #if os(Linux)
        #expect(engines.count == 4)
        #else
        #expect(engines.count == 1)   // Darwin's SO_REUSEPORT does not spread UDP (see engineCount)
        #endif
        #expect(engines.map(\.shard) == (0..<engines.count).map { UInt8($0) })
        let indices = engines.compactMap(\.workerIndex)
        #expect(Set(indices).count == indices.count)
        for engine in engines {
            let (onThisEngine, onOthers, index, hasWheel) = try await Task(executorPreference: engine) {
                try await LoopTimer.sleep(for: .milliseconds(5))
                return (engine.isEngineThread, engines.filter { $0 !== engine }.contains { $0.isEngineThread },
                        WorkerThread.current, LoopTimers.current != nil)
            }.value
            #expect(onThisEngine == (engine.workerIndex != nil))
            #expect(!onOthers)
            #expect(index == engine.workerIndex)
            #expect(hasWheel)
        }
        await listener.close()
    }

    /// #0212: the default engine count is one per core, the event loops' count; an explicit
    /// `engineThreads` wins. macOS runs one engine whatever is asked.
    @Test func defaultEngineCountIsOnePerCore() throws {
        #expect(QUICConfiguration().engineThreads == 0)
        let byDefault = try Self.makeListener(engineThreads: nil)
        let explicit = try Self.makeListener(engineThreads: 3)
        #if os(Linux)
        #expect(byDefault.engineCount == WorkerIndices.loopCount)
        #expect(byDefault.engineCount == max(1, min(ProcessInfo.processInfo.activeProcessorCount, WorkerThread.capacity)))
        #expect(explicit.engineCount == 3)
        #else
        #expect(byDefault.engineCount == 1)
        #expect(explicit.engineCount == 1)
        #endif
    }

    /// An engine started when every worker index is taken has none (#0191 follow-up): its tasks
    /// still run on its thread, with its timer wheel, and it ends cleanly.
    @Test(.enabled(if: NGTCP2QUICListener.isAvailable), .timeLimit(.minutes(1)))
    func anEngineWithoutAWorkerIndexStillRuns() async throws {
        var held: [Int] = []
        while let index = WorkerIndices.borrow() { held.append(index) }
        let listener: NGTCP2QUICListener
        do {
            listener = try Self.makeListener()
            _ = try await listener.start()
        } catch {
            for index in held { WorkerIndices.giveBack(index) }
            throw error
        }
        for index in held { WorkerIndices.giveBack(index) }
        let engine = try #require(listener.engines.withLock { $0.first })
        #expect(engine.workerIndex == nil)
        let (index, hasWheel) = try await Task(executorPreference: engine) {
            try await LoopTimer.sleep(for: .milliseconds(5))
            return (WorkerThread.current, LoopTimers.current != nil)
        }.value
        #expect(index == nil)
        #expect(hasWheel)   // it ran on the engine thread, the only one with this wheel
        await listener.close()
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.commands.withLock({ !$0.finished }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(engine.commands.withLock { $0.finished })
    }

    @Test(.enabled(if: NGTCP2QUICListener.isAvailable), .timeLimit(.minutes(1)))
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
    @Test(.enabled(if: NGTCP2QUICListener.isAvailable), .timeLimit(.minutes(1)))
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

    @Test(.enabled(if: NGTCP2QUICListener.isAvailable), .timeLimit(.minutes(1)))
    func expiryQueueOrdersConnections() async throws {
        let listener = try Self.makeListener()
        _ = try await listener.start()
        let engine = try #require(listener.engines.withLock { $0.first })
        // Engine-confined state is only touched on the engine thread.
        let ok = await Task(executorPreference: engine) { () -> Bool in
            var queue = QUICExpiryQueue()
            let connections = (0..<200).map { _ in
                NGTCP2QUICConnection(engine: engine, remote: sockaddr_storage(), local: sockaddr_storage())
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
            var due: [NGTCP2QUICConnection] = []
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
