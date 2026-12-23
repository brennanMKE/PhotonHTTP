#if canImport(Network) // curl and the fixture of ParityTests
import Foundation
import HTTPTestSupport
import Testing

/// Security fixes checked against the shipped `photon` binary (#0267 to #0272).
@Suite struct HardeningTests {
    /// A config folder that is also the root, with a login, metrics and an access log.
    @Test(.timeLimit(.minutes(2))) func privateFilesMetricsAndCaching() async throws {
        let credentials = "demo:$pbkdf2-sha256$600000$AsongCLf740Km17e3KcMKg$MBlpcLnk9j_NncM5vCjQ5mfq1801odWpCSU8DOANnFE"
        let login = ["-H", "Authorization: Bearer hardening-token"]
        let fixture = try ParityTests.Fixture(config: """
            {"root": ".", "blockList": ["other"], "accessLog": {"path": "access.log", "metrics": "/metrics"},
             "auth": [{"paths": ["/secret", "/metrics"], "realm": "x", "basic": {"file": "users.htpasswd"},
                       "tokens": [{"name": "t", "sha256": "a370f09ad12a3b80ee7f44b5d831b2fb0a16748b48b7f482044533614bcc7581"}]}]}
            """)
        let folder = fixture.root
        try (credentials + "\n").write(to: folder.appending(path: "users.htpasswd"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: folder.appending(path: "secret"), withIntermediateDirectories: true)
        try "SECRET".write(to: folder.appending(path: "secret/f.txt"), atomically: true, encoding: .utf8)
        try "open".write(to: folder.appending(path: "open.txt"), atomically: true, encoding: .utf8)
        let (server, base) = try await ParityTests.serve(fixture)
        defer { server.kill() }
        func get(_ path: String, _ extra: [String] = []) async throws -> String {
            try await ChildProcess.run(URL(fileURLWithPath: "/usr/bin/curl"),
                                       ["-sS", "-i", "--path-as-is", "--max-time", "10"] + extra + [base + path],
                                       timeout: .seconds(20)).stdout
        }
        // #0267
        for path in ["/secret/f.txt", "/%C5%BFecret/f.txt"] {
            #expect(try await get(path).hasPrefix("HTTP/1.1 401"), "\(path)")
        }
        // #0268
        #expect(try await get("/metrics").hasPrefix("HTTP/1.1 401"))
        #expect(try await get("/metrics", login).contains("# TYPE"))
        // #0269
        #expect(try await get("/secret/f.txt", login).contains("private, max-age="))
        // #0272
        for path in ["/http-config.json", "/users.htpasswd", "/USERS.htpasswd".lowercased(), "/access.log", "/run/status.json"] {
            #expect(try await get(path).hasPrefix("HTTP/1.1 403"), "\(path)")
        }
        #expect(try await get("/open.txt").contains("public, max-age="))
    }
}
#endif
