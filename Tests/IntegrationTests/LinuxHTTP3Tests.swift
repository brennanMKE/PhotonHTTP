#if os(Linux) && OpenSSL && HTTP3 // HTTP/3 over ngtcp2 + OpenSSL 3.5 (M19 #0162); macOS HTTP/3 has its own suites
import Foundation
import HTTPTestSupport
import NetworkTransport
import Testing

/// `photon` serving HTTP/3 on Linux, checked with curl's HTTP/3 client (`--http3-only`). Needs a
/// build linked with OpenSSL 3.5 (``QUICListener/isAvailable``) and a curl built with HTTP/3.
@Suite struct LinuxHTTP3Tests {
    static let curlHasHTTP3: Bool = {
        guard LinuxTLSTests.available else { return false }
        let process = Process()
        process.executableURL = LinuxTLSTests.curl
        process.arguments = ["-V"]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).contains("HTTP3")
    }()

    static var available: Bool { QUICListener.isAvailable && curlHasHTTP3 }

    static func h3Port(_ child: ChildProcess) async throws -> UInt16 {
        try await child.waitForLine(timeout: .seconds(10)) { line in
            guard line.hasPrefix("listening "), line.hasSuffix(" (h3)"), let colon = line.lastIndex(of: ":") else { return nil }
            return UInt16(line[line.index(after: colon)...].prefix { $0.isNumber })
        }
    }

    /// One engine thread (the default), and four sharing the port with `SO_REUSEPORT` (#0186).
    @Test(.enabled(if: available, "needs OpenSSL 3.5 and curl with HTTP/3"), .timeLimit(.minutes(2)), arguments: [1, 4])
    func servesHTTP3(engineThreads: Int) async throws {
        let site = try LinuxTLSTests.Site(http3: true, engineThreads: engineThreads)
        try await site.makeCertificate(commonName: "first")
        let child = try ParityTests.launch(["--config", site.configPath])
        defer { child.kill() }
        let port = try await Self.h3Port(child)
        let base = "https://localhost:\(port)"
        let resolve = ["--resolve", "localhost:\(port):127.0.0.1", "--cacert", site.directory.appending(path: "cert.pem").path]

        // HTTPS advertises HTTP/3 on the same port.
        let altSvc = try await LinuxTLSTests.curl(resolve + ["--http2", "-D", "-", "-o", "/dev/null", base + "/"])
        #expect(altSvc.stdout.lowercased().contains("alt-svc: h3=\":\(port)\""), "\(altSvc.stdout)")

        let h3 = try await LinuxTLSTests.curl(resolve + ["--http3-only", "-w", "|%{http_code}|%{http_version}", base + "/"])
        #expect(h3.stdout == "hello tls\n|200|3", "\(h3.stdout) \(child.stderr)")

        let out = site.directory.appending(path: "download-h3").path
        let big = try await LinuxTLSTests.curl(resolve + ["--http3-only", "-o", out, "-w", "%{http_code}", base + "/big.bin"])
        #expect(big.stdout == "200")
        #expect(try Data(contentsOf: URL(fileURLWithPath: out)) == Data(contentsOf: site.directory.appending(path: "site/big.bin")))

        // Concurrent handshakes: connection IDs a client switches to mid-handshake must route
        // (they once did not, and about a third of parallel handshakes stalled).
        let codes = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    try await LinuxTLSTests.curl(resolve + ["--http3-only", "-o", "/dev/null", "-w", "%{http_code}", base + "/"]).stdout
                }
            }
            return try await group.reduce(into: [String]()) { $0.append($1) }
        }
        #expect(codes.filter { $0 == "200" }.count == 20, "\(codes)")

        // A reload swaps the certificate for new QUIC connections too.
        try await site.makeCertificate(commonName: "second")
        child.signal(SIGHUP)
        let deadline = ContinuousClock.now + .seconds(10)
        while !child.stderr.contains("reloaded the configuration"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        let verbose = try await ChildProcess.run(LinuxTLSTests.curl, ["-sk", "-v", "--http3-only", "--max-time", "10", "-o", "/dev/null",
                                                                      "https://127.0.0.1:\(port)/"], mergeStandardError: true)
        #expect(verbose.stdout.contains("CN=second"), "\(verbose.stdout)")

        // SIGTERM ends the server even though every QUIC connection has already gone (a task
        // closing an ended connection once waited forever).
        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(40)) == 0, "\(child.stderr)")
    }
}
#endif
