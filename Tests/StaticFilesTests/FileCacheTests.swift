import Foundation
import HTTPCore
import Synchronization
import Testing
@testable import StaticFiles

/// #0193: a cache hit takes no lock shared with other connections, on any thread.
@Suite struct FileCacheTests {
    /// Runs `body` on a new plain thread (not a ``WorkerThread``), like a Network.framework
    /// queue or an engine thread.
    static func onPlainThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            let thread = Thread { continuation.resume(returning: body()) }
            thread.start()
        }
    }

    /// The cached file for `path`, resolved synchronously on the calling thread.
    static func lookup(_ files: StaticFiles, _ path: String) -> CachedFile? {
        let built = TestRequest(.get, path)
        if case .file(let file) = files.cachedOrResolved(built.request) { return file }
        return nil
    }

    static func threadID() -> UInt {
        #if canImport(Darwin)
        UInt(bitPattern: pthread_self())
        #else
        UInt(pthread_self())
        #endif
    }

    @Test(.timeLimit(.minutes(1)))
    func hitsOffAWorkerThreadTakeNoLock() async throws {
        let fixture = try Fixture()
        try fixture.write("a.txt", "hello")
        let files = try fixture.files { $0.revalidationInterval = .seconds(60) }
        let cache = try #require(files.core.cache)
        let result = await Self.onPlainThread { () -> (worker: Int?, ok: Bool, afterFill: Int, afterHits: Int) in
            var ok = Self.lookup(files, "/a.txt")?.size == 5   // miss: one locked lookup
            ok = ok && Self.lookup(files, "/a.txt")?.size == 5 // shard hit fills the front row
            let afterFill = cache.lockedLookups
            for _ in 0..<1000 { ok = ok && Self.lookup(files, "/a.txt")?.size == 5 }
            return (WorkerThread.current, ok, afterFill, cache.lockedLookups)
        }
        #expect(result.worker == nil)
        #expect(result.ok)
        #expect(result.afterFill == 2)
        #expect(result.afterHits == 2, "front hits must not take the shard lock")
    }

    @Test(.timeLimit(.minutes(1)))
    func revalidationOffAWorkerThreadNoticesChanges() async throws {
        let fixture = try Fixture()
        try fixture.write("a.txt", "old")
        let url = fixture.root.appending(path: "a.txt")
        let files = try fixture.files { $0.revalidationInterval = .milliseconds(300) }
        let sizes = await Self.onPlainThread { () -> [Int64?] in
            var sizes: [Int64?] = []
            for _ in 0..<3 { sizes.append(Self.lookup(files, "/a.txt")?.size) }
            try? Data("newer".utf8).write(to: url)
            sizes.append(Self.lookup(files, "/a.txt")?.size)   // inside the interval: old
            Thread.sleep(forTimeInterval: 0.4)
            sizes.append(Self.lookup(files, "/a.txt")?.size)   // revalidated
            sizes.append(Self.lookup(files, "/a.txt")?.size)
            try? FileManager.default.removeItem(at: url)
            Thread.sleep(forTimeInterval: 0.4)
            sizes.append(Self.lookup(files, "/a.txt")?.size)   // gone
            return sizes
        }
        #expect(sizes == [3, 3, 3, 3, 5, 5, nil])
        // Another thread whose front row still holds the old entry revalidates too.
        try fixture.write("a.txt", "third!")
        try await Task.sleep(for: .milliseconds(400))
        #expect(await Self.onPlainThread { Self.lookup(files, "/a.txt")?.size } == 6)
    }

    /// Many tasks on the global pool, plus a worker thread, read the same hot files: every
    /// response is right, and the shard lock is taken a bounded number of times per thread
    /// (fill), not per request.
    @Test(.timeLimit(.minutes(1)))
    func hotFilesReadConcurrentlyStayCorrect() async throws {
        let fixture = try Fixture()
        let names = (0..<8).map { "hot\($0).txt" }
        for (i, name) in names.enumerated() { try fixture.write(name, String(repeating: "x", count: i + 1)) }
        let files = try fixture.files { $0.revalidationInterval = .seconds(60) }
        let cache = try #require(files.core.cache)
        let threads = Mutex(Set<UInt>())
        let tasks = 32
        let rounds = 200
        let failures = await withTaskGroup(of: Int.self) { group in
            for task in 0..<tasks {
                group.addTask {
                    var failures = 0
                    for round in 0..<rounds {
                        let i = (task &+ round) % names.count
                        let (file, thread) = (Self.lookup(files, "/\(names[i])"), Self.threadID())
                        threads.withLock { _ = $0.insert(thread) }
                        if file?.size != Int64(i + 1) || file?.key != Array("/\(names[i])".utf8) { failures += 1 }
                        if round % 16 == 0 { await Task.yield() }
                    }
                    return failures
                }
            }
            group.addTask(executorPreference: TestWorkerExecutor.shared) {
                var failures = 0
                for round in 0..<rounds {
                    let i = round % names.count
                    if Self.lookup(files, "/\(names[i])")?.size != Int64(i + 1) { failures += 1 }
                }
                threads.withLock { _ = $0.insert(Self.threadID()) }
                return failures
            }
            return await group.reduce(0, +)
        }
        #expect(failures == 0)
        let threadCount = threads.withLock { $0.count }
        let requests = (tasks + 1) * rounds
        // Per thread and file: at most a miss and a fill.
        #expect(cache.lockedLookups <= 2 * names.count * threadCount)
        #expect(cache.lockedLookups < requests / 4)
    }
}
