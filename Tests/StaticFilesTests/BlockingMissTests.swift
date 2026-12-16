import Foundation
import HTTPCore
import Testing
@testable import StaticFiles

/// #0205: as a handler, StaticFiles runs a cache miss and a revalidation (`realpath`, `stat`,
/// `open`, `fstat`, reads) on the blocking pool, and answers a hit on the calling thread with
/// no hand-off. Each test has a pool of its own (pool threads never exit), so its job count is
/// that test's alone.
@Suite struct BlockingMissTests {
    static let coldPool = BlockingPool(threads: 1)
    static let revalidationPool = BlockingPool(threads: 1)
    static let uncachedPool = BlockingPool(threads: 1)

    static func configuration(_ configure: (inout StaticFilesConfiguration) -> Void) -> StaticFilesConfiguration {
        var configuration = StaticFilesConfiguration()
        configure(&configuration)
        return configuration
    }

    @Test(.timeLimit(.minutes(1)))
    func coldFileGoesThroughThePoolAndHitsStayInline() async throws {
        for round in 0..<20 {
            let fixture = try Fixture()
            try fixture.write("cold.txt", "cold \(round)")
            let pool = Self.coldPool
            let files = try StaticFiles(root: fixture.root.path,
                                        configuration: Self.configuration { $0.revalidationInterval = .seconds(60) },
                                        pool: pool)
            let before = pool.enqueuedJobs

            let cold = try await files.get("/cold.txt")
            #expect(cold.status == .ok)
            #expect(cold.bodyBytes == Array("cold \(round)".utf8))
            let afterMiss = pool.enqueuedJobs
            #expect(afterMiss > before, "round \(round): the miss ran on the pool")

            for _ in 0..<200 {
                let hit = try await files.get("/cold.txt")
                #expect(hit.status == .ok)
            }
            #expect(pool.enqueuedJobs == afterMiss, "round \(round): hits made no hand-off")

            // A path with no file is a miss every time: through the pool, then `404`.
            let missing = try await files.get("/missing.txt")
            #expect(missing.status == .notFound)
            #expect(pool.enqueuedJobs > afterMiss)
            fixture.remove()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func revalidationGoesThroughThePool() async throws {
        let fixture = try Fixture()
        try fixture.write("a.txt", "old")
        let pool = Self.revalidationPool
        let files = try StaticFiles(root: fixture.root.path,
                                    configuration: Self.configuration { $0.revalidationInterval = .milliseconds(200) },
                                    pool: pool)
        #expect(try await files.get("/a.txt").bodyBytes == Array("old".utf8))
        let afterMiss = pool.enqueuedJobs
        #expect(try await files.get("/a.txt").bodyBytes == Array("old".utf8))
        #expect(pool.enqueuedJobs == afterMiss)
        try fixture.write("a.txt", "newer")
        try await Task.sleep(for: .milliseconds(400))
        #expect(try await files.get("/a.txt").bodyBytes == Array("newer".utf8))
        #expect(pool.enqueuedJobs > afterMiss, "the revalidation ran on the pool")
    }

    @Test(.timeLimit(.minutes(1)))
    func withoutACacheEveryLookupGoesThroughThePool() async throws {
        let fixture = try Fixture()
        try fixture.write("a.txt", "x")
        let pool = Self.uncachedPool
        let files = try StaticFiles(root: fixture.root.path,
                                    configuration: Self.configuration { $0.maxCachedEntries = 0 }, pool: pool)
        let before = pool.enqueuedJobs
        for _ in 0..<5 { #expect(try await files.get("/a.txt").status == .ok) }
        #expect(pool.enqueuedJobs >= before + 5)
    }
}
