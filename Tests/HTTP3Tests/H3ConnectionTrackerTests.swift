import Foundation
import HTTPCore
import Testing
@testable import HTTP3

/// #0207: the HTTP/3 connection registry is sharded per thread; an open or a close writes only
/// the calling thread's shard.
@Suite(.timeLimit(.minutes(1))) struct H3ConnectionTrackerTests {
    /// Runs `body` on a new thread of its own and returns its result.
    static func onThread<R: Sendable>(_ body: @escaping @Sendable () -> R) async -> R {
        await withCheckedContinuation { continuation in
            Thread { continuation.resume(returning: body()) }.start()
        }
    }

    @Test func connectionsRegisterInTheirOwnThreadsShard() async {
        let tracker = H3ConnectionTracker()
        let (a, indexA) = await Self.onThread { () -> (H3ConnectionRecord, Int?) in
            (tracker.connectionStarted(evict: ShutdownSignal(), idleLimit: nil), ThreadIndex.current)
        }
        let (b, indexB) = await Self.onThread { () -> (H3ConnectionRecord, Int?) in
            (tracker.connectionStarted(evict: ShutdownSignal(), idleLimit: nil), ThreadIndex.current)
        }
        #expect(a.shard == indexA)
        #expect(b.shard == indexB)
        #expect(tracker.liveConnections == 2)
        #expect(tracker.idleConnections == 2)
        // The opening threads are gone: these close on another thread (flagged, counted here).
        tracker.connectionEnded(a, sendBufferHighWater: 0)
        tracker.connectionEnded(b, sendBufferHighWater: 0)
        #expect(tracker.liveConnections == 0)
        #expect(tracker.idleConnections == 0)
    }

    /// A connection that ends on another thread (Network.framework's pool) leaves the owning
    /// shard's table alone: its record is flagged and skipped, the close counted where it
    /// happened, and the owner compacts later.
    @Test func closeOnAnotherThreadIsCountedThereAndCompactedByTheOwner() async {
        let tracker = H3ConnectionTracker()
        let opener = WorkerHost()
        let record = await opener.run { tracker.connectionStarted(evict: ShutdownSignal(), idleLimit: nil) }
        record.qpackInserted(3)
        await Self.onThread { tracker.connectionEnded(record, sendBufferHighWater: 7) }
        let flagged = record.closed.load(ordering: .relaxed)
        #expect(flagged)
        #expect(tracker.liveConnections == 0)
        #expect(tracker.idleConnections == 0)
        #expect(tracker.qpackDynamicInserts == 3)
        #expect(tracker.sendBufferHighWater == 7)
        let owner = tracker.shards[record.shard]
        #expect(owner.state.withLock { $0.connections.count } == 1)
        // The owner's later opens compact the table once it doubles.
        let more = await opener.run { (0..<20).map { _ in tracker.connectionStarted(evict: ShutdownSignal(), idleLimit: nil) } }
        #expect(owner.state.withLock { state in state.connections.values.contains { $0 === record } } == false)
        #expect(tracker.liveConnections == 20)
        await opener.run { for r in more { tracker.connectionEnded(r, sendBufferHighWater: 0) } }
        #expect(tracker.liveConnections == 0)
        #expect(tracker.qpackDynamicInserts == 3)
        opener.stop()
    }

    /// The idle sweep merges every shard: the longest-idle connection goes, whichever thread
    /// opened it.
    @Test func sweepMergesShards() async throws {
        let tracker = H3ConnectionTracker(idleCheckInterval: 0)
        var records: [H3ConnectionRecord] = []
        var signals: [ShutdownSignal] = []
        for _ in 0..<3 {
            let signal = ShutdownSignal()
            signals.append(signal)
            records.append(await Self.onThread { tracker.connectionStarted(evict: signal, idleLimit: 2) })
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(signals[0].isTriggered)
        #expect(!signals[1].isTriggered && !signals[2].isTriggered)
        #expect(tracker.evictedConnections == 1)
        for record in records { tracker.connectionEnded(record, sendBufferHighWater: 0) }
        #expect(tracker.liveConnections == 0)
    }
}

/// One long-lived thread that runs closures in turn, so several calls share a thread index.
final class WorkerHost: @unchecked Sendable {
    private let condition = NSCondition()
    private var jobs: [() -> Void] = []
    private var stopped = false

    init() {
        Thread { [self] in
            while true {
                condition.lock()
                while jobs.isEmpty && !stopped { condition.wait() }
                if jobs.isEmpty && stopped { condition.unlock(); return }
                let job = jobs.removeFirst()
                condition.unlock()
                job()
            }
        }.start()
    }

    func run<R: Sendable>(_ body: @escaping @Sendable () -> R) async -> R {
        await withCheckedContinuation { continuation in
            condition.lock()
            jobs.append { continuation.resume(returning: body()) }
            condition.signal()
            condition.unlock()
        }
    }

    func stop() {
        condition.lock()
        stopped = true
        condition.signal()
        condition.unlock()
    }
}
