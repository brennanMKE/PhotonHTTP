#if os(Linux) // macOS restart is covered by RestartProcessTests and ServerRestartTests
import Foundation
import HTTPTestSupport
import Testing

/// `photon restart` on Linux (#0166): the replacement listener binds the same port while the
/// old one still listens (SO_REUSEPORT, which Linux requires at bind time on both sockets), and
/// clients sending requests through the restart see no failures.
@Suite struct LinuxRestartTests {
    static let curl = URL(fileURLWithPath: "/usr/bin/curl")

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: curl.path), "needs curl"), .timeLimit(.minutes(1)))
    func restartKeepsThePortWithoutFailedRequests() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "photon-restart-\(UInt64.random(in: 0...UInt64.max))")
        try FileManager.default.createDirectory(at: directory.appending(path: "site"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hi\n".utf8).write(to: directory.appending(path: "site/index.html"))
        let config = directory.appending(path: "http-config.json")
        try Data(#"{"root": "site", "host": "127.0.0.1", "port": 0}"#.utf8).write(to: config)

        let child = try ParityTests.launch(["--config", config.path])
        defer { child.kill() }
        let port = try await child.waitForLine(timeout: .seconds(10)) { line -> UInt16? in
            guard line.hasPrefix("listening "), let colon = line.lastIndex(of: ":") else { return nil }
            return UInt16(line[line.index(after: colon)...].prefix { $0.isNumber })
        }

        let failures = try await withThrowingTaskGroup(of: Int.self) { group in
            group.addTask {
                var failed = 0
                let end = ContinuousClock.now + .seconds(4)
                while ContinuousClock.now < end {
                    let output = try await ChildProcess.run(Self.curl, ["-s", "-m", "5", "-o", "/dev/null", "-w", "%{http_code}", "http://127.0.0.1:\(port)/"])
                    if output.stdout != "200" { failed += 1 }
                }
                return failed
            }
            try await Task.sleep(for: .seconds(1))
            let restart = try await ChildProcess.run(try ParityTests.binary(), ["restart", "--config", config.path], mergeStandardError: true)
            #expect(restart.status == 0, "\(restart.stdout)")
            #expect(restart.stdout.contains("listening 127.0.0.1:\(port)"), "\(restart.stdout)")
            return try await group.reduce(0, +)
        }
        #expect(failures == 0, "\(child.stderr)")
    }
}
#endif
