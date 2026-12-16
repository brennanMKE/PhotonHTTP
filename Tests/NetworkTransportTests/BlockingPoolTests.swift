#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import HTTPCore
import NetworkTransport
import Synchronization
import Testing

// Needs connection tasks on the loops: not on macOS with the SharedKqueueLoops trait (#0211).
#if !(canImport(Darwin) && SharedKqueueLoops)
/// #0205, docs/BLOCKING-WORK.md "Required tests": `runBlocking` (and the handler API
/// `blocking`) runs its work on a ``BlockingPool`` thread and resumes the caller on its own
/// event loop. Threads are told apart by thread-specific data (``WorkerThread``,
/// ``BlockingPool/current``), never by name: Linux threads inherit their creator's name.
/// Loop checks follow `connectionTaskStaysOnItsEventLoop`. Each test repeats its check.
@Suite struct BlockingPoolTests {
    enum Failure: Error, Equatable {
        case boom(Int)
    }

    enum Local {
        @TaskLocal static var value = 0
    }

    /// A flag shared by a test's tasks and the pool thread.
    final class Flag: Sendable {
        let value = Atomic<Bool>(false)
        func set() { value.store(true, ordering: .releasing) }
        var isSet: Bool { value.load(ordering: .acquiring) }

        /// Spins (sleeping 1 ms) until set or `seconds` pass; true when set. Blocks: call it on
        /// a pool thread only.
        func waitBlocking(seconds: Double = 10) -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while !isSet {
                if Date() > deadline { return false }
                usleep(1000)
            }
            return true
        }
    }

    final class Counter: Sendable {
        let value = Atomic<Int>(0)
    }

    /// Where `work` ran: on a thread of `pool`, and not on an event loop.
    static func onPool(_ pool: BlockingPool = .shared) -> Bool {
        BlockingPool.current === pool && WorkerThread.current == nil
    }

    /// Runs `body` in a task that prefers the event loop of a fresh loopback connection, with
    /// that loop's worker index, like a connection task.
    static func onEventLoop<T: Sendable>(_ body: @escaping @Sendable (_ worker: Int) async throws -> T) async throws -> T {
        let listener = try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))
        let port = try await listener.start()
        var iterator = listener.connections.makeAsyncIterator()
        let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        let server = try #require(try await iterator.next())
        let executor = try #require(server.preferredTaskExecutor)
        let result = try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask(executorPreference: executor) {
                let worker = try #require(WorkerThread.current, "the task runs on its loop")
                return try await body(worker)
            }
            return try await group.next()!
        }
        await server.close(.normal)
        await client.close(.normal)
        await listener.close()
        return result
    }

    @Test(.timeLimit(.minutes(1)))
    func nonisolatedConnectionTaskResumesOnItsLoop() async throws {
        try await Self.onEventLoop { worker in
            for round in 0..<500 {
                let ran = await runBlocking { Self.onPool() }
                #expect(ran, "round \(round): work on a pool thread")
                #expect(WorkerThread.current == worker, "round \(round): back on the loop")
                let viaHandlerAPI = await blocking { Self.onPool() }
                #expect(viaHandlerAPI, "round \(round): blocking { } on a pool thread")
                #expect(WorkerThread.current == worker, "round \(round): back on the loop after blocking { }")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func errorKeepsItsTypeAndResumesOnTheLoop() async throws {
        try await Self.onEventLoop { worker in
            for round in 0..<300 {
                do throws(Failure) {
                    _ = try await runBlocking { () throws(Failure) -> Int in
                        throw .boom(Self.onPool() ? round : -1)
                    }
                    Issue.record("round \(round): no error")
                } catch {
                    // `error` is statically `Failure`: the type survived the hop.
                    #expect(error == .boom(round))
                }
                #expect(WorkerThread.current == worker, "round \(round): back on the loop after a throw")
                do throws(Failure) {
                    _ = try await blocking { () throws(Failure) -> Int in throw .boom(round) }
                } catch {
                    #expect(error == .boom(round))
                }
                #expect(WorkerThread.current == worker)
            }
        }
    }

    /// A default actor whose closure captures `self`: with the scoped
    /// `withTaskExecutorPreference` form this would run on the caller's thread and block it.
    actor Recorder {
        let tag = 7

        func run(rounds: Int) async -> [(onPool: Bool, after: Int?)] {
            var results: [(onPool: Bool, after: Int?)] = []
            for _ in 0..<rounds {
                let onPool = await runBlocking { [self] in tag == 7 && BlockingPoolTests.onPool() }
                results.append((onPool, WorkerThread.current))
            }
            return results
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func defaultActorCapturingSelfRunsOnThePool() async throws {
        try await Self.onEventLoop { worker in
            let recorder = Recorder()
            let results = await recorder.run(rounds: 300)
            for (round, result) in results.enumerated() {
                #expect(result.onPool, "round \(round): work on a pool thread")
                #expect(result.after == worker, "round \(round): the actor continues on the loop")
            }
        }
    }

    @MainActor
    static func fromMainActor() async -> (onPool: Bool, mainThread: Bool) {
        await runBlocking { (Self.onPool(), Thread.isMainThread) }
    }

    @Test(.timeLimit(.minutes(1)))
    func mainActorCallerDoesNotRunWorkOnTheMainThread() async {
        for round in 0..<200 {
            let result = await Self.fromMainActor()
            #expect(result.onPool, "round \(round)")
            #expect(!result.mainThread, "round \(round)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func loopStaysResponsiveWhileWorkBlocks() async throws {
        try await Self.onEventLoop { worker in
            for round in 0..<20 {
                let release = Flag()
                let (released, ticks) = try await withThrowingTaskGroup(of: (Bool?, Int).self) { group in
                    group.addTask {   // inherits the loop preference
                        (await runBlocking { release.waitBlocking() }, 0)
                    }
                    group.addTask {
                        var ticks = 0
                        for _ in 0..<5 {
                            try await LoopTimer.sleep(for: .milliseconds(1))
                            #expect(WorkerThread.current == worker)
                            ticks += 1
                        }
                        release.set()   // only reachable while the loop is free
                        return (nil, ticks)
                    }
                    var released = false
                    var ticks = 0
                    for try await (value, count) in group {
                        if let value { released = value }
                        ticks += count
                    }
                    return (released, ticks)
                }
                #expect(released, "round \(round): the loop ran another task while work blocked")
                #expect(ticks == 5)
                #expect(WorkerThread.current == worker)
            }
        }
    }

    /// A pool of two threads, given six times as many blocking calls.
    static let small = BlockingPool(threads: 2)

    @Test(.timeLimit(.minutes(1)))
    func saturatedPoolFinishesEverythingAndTheLoopStaysResponsive() async throws {
        try await Self.onEventLoop { worker in
            for round in 0..<5 {
                let running = Counter()
                let peak = Counter()
                let done = Counter()
                let calls = 12
                let ticksWhileBusy = try await withThrowingTaskGroup(of: Int.self) { group in
                    for _ in 0..<calls {
                        group.addTask {
                            let ok = await runBlocking(on: Self.small) { () -> Bool in
                                let now = running.value.add(1, ordering: .relaxed).newValue
                                peak.value.max(now, ordering: .relaxed)
                                usleep(10_000)
                                running.value.subtract(1, ordering: .relaxed)
                                return Self.onPool(Self.small)
                            }
                            #expect(ok)
                            #expect(WorkerThread.current == worker)
                            done.value.add(1, ordering: .relaxed)
                            return 0
                        }
                    }
                    group.addTask {
                        var ticks = 0
                        while done.value.load(ordering: .relaxed) < calls {
                            try await LoopTimer.sleep(for: .milliseconds(1))
                            #expect(WorkerThread.current == worker)
                            ticks += 1
                        }
                        return ticks
                    }
                    return try await group.reduce(0, +)
                }
                #expect(done.value.load(ordering: .relaxed) == calls, "round \(round)")
                #expect(peak.value.load(ordering: .relaxed) <= 2, "round \(round): no more than the pool's threads")
                // 12 calls of 10 ms on 2 threads take at least 60 ms; a free loop ticks meanwhile.
                #expect(ticksWhileBusy >= 5, "round \(round): \(ticksWhileBusy) ticks")
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingTheCallerIsVisibleInsideWork() async throws {
        try await Self.onEventLoop { worker in
            for round in 0..<20 {
                let started = Flag()
                let sawCancellation = await withTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        await runBlocking { () -> Bool in
                            started.set()
                            let deadline = Date().addingTimeInterval(10)
                            while !Task.isCancelled, Date() < deadline { usleep(500) }
                            return Task.isCancelled
                        }
                    }
                    while !started.isSet { await Task.yield() }
                    group.cancelAll()
                    return await group.next()!
                }
                #expect(sawCancellation, "round \(round)")
                #expect(WorkerThread.current == worker)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func taskLocalsAreReadableInsideWork() async throws {
        try await Self.onEventLoop { worker in
            for round in 0..<200 {
                let seen = await Local.$value.withValue(round + 1) {
                    await runBlocking { (Local.value, Self.onPool()) }
                }
                #expect(seen.0 == round + 1)
                #expect(seen.1)
                #expect(WorkerThread.current == worker)
            }
        }
    }

    @Test func sharedPoolSizeIsFixedOnceStarted() {
        _ = BlockingPool.shared
        #expect(!BlockingPool.configureShared(threads: 3))
        #expect(BlockingPool.shared.threadCount >= 1)
    }

    /// A long file region is read on the pool when its data may not be in the page cache, and
    /// inline when it is (#0207); a short one is always inline. All read the right bytes.
    @Test(.timeLimit(.minutes(1)))
    func fileRegionReadsLongRegionsOnThePool() async throws {
        // In the package (a disk file system on Linux, where /tmp is often tmpfs, so dropping
        // the file from the page cache works).
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: ".build")
        let url = directory.appending(path: "sws-blocking-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? FileManager.default.removeItem(at: url) }
        let size = Int(FileRegion.inlineReadLimit) + 4096
        let bytes = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }
        try Data(bytes).write(to: url)
        let file = try OwnedFileDescriptor.openForReading(path: url.path)
        #if os(Linux)
        // Written back and dropped from the page cache, so the first read must wait for the disk.
        _ = fsync(file.rawValue)
        _ = posix_fadvise(file.rawValue, 0, 0, POSIX_FADV_DONTNEED)
        #endif
        try await Self.onEventLoop { worker in
            let long = FileRegion(file: file, offset: 0, length: Int64(size))
            let short = FileRegion(file: file, offset: 100, length: 1000)
            #expect(long.readsOnBlockingPool)
            #expect(!short.readsOnBlockingPool)
            // Whether a piece would be read inline, asked on this thread (other suites use the
            // shared pool at the same time, so its job count can't tell).
            let probe = UnsafeMutableRawBufferPointer.allocate(byteCount: FileRegion.blockingReadSize, alignment: 16)
            defer { probe.deallocate() }
            func inline(_ count: Int) -> Int { FileRegion.readIfCached(file, probe, count, 4096) }
            #expect(inline(FileRegion.blockingReadSize) == FileRegion.wouldBlock, "not known to be cached yet")
            var buffer = ByteBuffer()
            let before = BlockingPool.shared.enqueuedJobs
            var n = try await long.read(at: 4096, count: FileRegion.blockingReadSize, into: &buffer)
            #if os(Linux)
            // The NOWAIT probe above may have started readahead, so the piece can be cached by
            // now (read inline, correctly). Drop it again until a read has to wait.
            for _ in 0..<5 where BlockingPool.shared.enqueuedJobs == before {
                _ = posix_fadvise(file.rawValue, 0, 0, POSIX_FADV_DONTNEED)
                n = try await long.read(at: 4096, count: FileRegion.blockingReadSize, into: &buffer)
            }
            #endif
            #expect(n > 0)
            #expect(BlockingPool.shared.enqueuedJobs > before, "the uncached piece went to the pool")
            #expect(WorkerThread.current == worker)
            buffer.withUnsafeReadableBytes { #expect(Array($0) == Array(bytes[4096..<(4096 + n)])) }
            // Now in the page cache: read inline (RWF_NOWAIT on Linux, this thread's record of
            // what it read through the pool on Apple platforms).
            #expect(inline(n) == n, "a page-cache hit is read inline")
            #expect(Array(UnsafeRawBufferPointer(rebasing: probe[0..<n])) == Array(bytes[4096..<(4096 + n)]))
            let again = try await long.read(at: 4096, count: n, into: &buffer)
            #expect(again == n)
            buffer.withUnsafeReadableBytes { #expect(Array($0) == Array(bytes[4096..<(4096 + n)])) }
            // Another thread has its own record (Apple platforms; Linux asks the kernel).
            #if !os(Linux)
            let elsewhere = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                Thread {
                    continuation.resume(returning: RecentReads.covers(file, offset: 4096, count: n))
                }.start()
            }
            #expect(!elsewhere)
            #endif
            let m = try await short.read(at: 100, count: 1000, into: &buffer)
            #expect(m == 1000)
            buffer.withUnsafeReadableBytes { #expect(Array($0) == Array(bytes[100..<1100])) }
            do throws(TransportError) {
                _ = try await long.read(at: Int64(size), count: 10, into: &buffer)
                Issue.record("read past the end")
            } catch {
                guard case .unexpectedEndOfFile = error else { Issue.record("\(error)"); return }
            }
        }
    }

    /// #0209: blocking work resumed from every pool thread back onto many loops at once (each
    /// pool thread hands its completions to each loop on a ring of its own): every call comes
    /// back, on its own loop.
    @Test(.timeLimit(.minutes(1)))
    func manyLoopsResumeFromEveryPoolThread() async throws {
        let listener = try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))
        let port = try await listener.start()
        var iterator = listener.connections.makeAsyncIterator()
        var pairs: [(BSDSocketTransport, BSDSocketTransport)] = []
        for _ in 0..<8 {
            let client = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            pairs.append((client, try #require(try await iterator.next())))
        }
        let rounds = 300
        let results = try await withThrowingTaskGroup(of: Bool.self) { group in
            for (_, server) in pairs {
                let executor = try #require(server.preferredTaskExecutor)
                for _ in 0..<4 {
                    group.addTask(executorPreference: executor) {
                        guard let worker = WorkerThread.current else { return false }
                        for _ in 0..<rounds {
                            guard await runBlocking({ Self.onPool() }), WorkerThread.current == worker else { return false }
                        }
                        return true
                    }
                }
            }
            return try await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(results.count == 32 && results.allSatisfy { $0 })
        for (client, server) in pairs {
            await server.close(.normal)
            await client.close(.normal)
        }
        await listener.close()
    }
}
#endif
