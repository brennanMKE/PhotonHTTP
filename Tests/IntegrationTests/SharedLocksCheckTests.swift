import Foundation
import HTTPTestSupport
import Testing

/// #0195: no lock or atomic is added to the server's targets without an audit.
/// `scripts/check-shared-locks.sh` lists every `Mutex`/`Atomic`/`SharedMutex`/pthread lock
/// declaration and fails on one that is in neither `scripts/shared-locks-allowlist.txt` (owned
/// by one connection, stream, loop or shard, or startup/reload/shutdown only) nor
/// `scripts/shared-locks-findings.txt` (known shared locks M20 removes). bash and awk only:
/// no network, no prompts, well under a second.
@Suite struct SharedLocksCheckTests {
    static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    @Test(.timeLimit(.minutes(1)))
    func everyLockIsAudited() async throws {
        let script = Self.packageRoot.appending(path: "scripts/check-shared-locks.sh")
        let output = try await ChildProcess.run(URL(fileURLWithPath: "/bin/bash"), [script.path],
                                                timeout: .seconds(50), mergeStandardError: true)
        #expect(output.status == 0, "\(output.stdout)")
        #expect(output.stdout.contains("declarations checked"), "\(output.stdout)")
    }
}
