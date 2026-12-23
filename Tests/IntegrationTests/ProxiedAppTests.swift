#if canImport(Network) // curl with HTTP/3 and the PKCS#12 test identity: Apple platforms only (#0154)
import Foundation
import HTTPCore
import HTTPTestSupport
import NetworkTransport
import Testing

/// Problems found by running an app behind the shipped `photon` (#0257–#0264), through the
/// binary. Every child binds 127.0.0.1 port 0 and is SIGKILLed on every path.
@Suite struct ProxiedAppTests {
    /// An app that answers each request with the target it saw, then closes.
    final class App: Sendable {
        let listener: BSDSocketListener
        let port: UInt16
        private let task: Task<Void, Never>

        init() async throws {
            let listener = try BSDSocketListener()
            self.listener = listener
            port = try await listener.start()
            task = Task {
                await withTaskGroup(of: Void.self) { group in
                    do {
                        for try await connection in listener.connections {
                            group.addTask { await App.answer(connection) }
                        }
                    } catch {}
                    group.cancelAll()
                }
            }
        }

        static func answer(_ connection: BSDSocketTransport) async {
            var buffer = ByteBuffer(capacity: 16384)
            guard let count = try? await connection.receive(into: &buffer, maxLength: 16384), count > 0 else { return }
            let head = buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
            let target = String(head.split(separator: " ")[1])
            // `/read` answers after the whole body, so nothing races with Photon's own answer.
            if target == "/read" {
                let end = head.range(of: "\r\n\r\n")!.upperBound
                let length = head[..<end].lowercased().split(separator: "\r\n").first { $0.hasPrefix("content-length:") }
                    .flatMap { Int($0.dropFirst(15).trimmingCharacters(in: .whitespaces)) } ?? 0
                var rest = length - (buffer.readableBytes - head[..<end].utf8.count)
                var chunk = ByteBuffer(capacity: 65536)
                while rest > 0 {
                    chunk.clear()
                    guard let count = try? await connection.receive(into: &chunk, maxLength: 65536), count > 0 else {
                        return await connection.close(.abort)
                    }
                    rest -= count
                }
            }
            let raw: String? = switch target {
            case "/head": "HTTP/1.1 200 OK\r\ncontent-length: 4\r\n\r\n"
            case "/both": "HTTP/1.1 200 OK\r\ncontent-length: 3\r\ntransfer-encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"
            case "/101": "HTTP/1.1 101 Switching Protocols\r\n\r\n"
            default: nil
            }
            if let raw {
                try? await connection.send(ByteBuffer(bytes: Array(raw.utf8)), endOfStream: false)
                return await connection.close(.normal)
            }
            // `/reject` answers without reading the rest of the body.
            let (status, body) = target == "/reject" ? ("401 Unauthorized", "rejected") : ("200 OK", "saw \(target)")
            let response = "HTTP/1.1 \(status)\r\ncontent-length: \(body.utf8.count)\r\nconnection: close\r\n\r\n\(body)"
            try? await connection.send(ByteBuffer(bytes: Array(response.utf8)), endOfStream: false)
            await connection.close(.normal)
        }

        func stop() async {
            await listener.close()
            task.cancel()
            await task.value
        }
    }

    func curl(_ arguments: [String], h3: Bool = false) async throws -> (status: Int, body: String) {
        let output = try await ChildProcess.run(
            URL(fileURLWithPath: h3 ? ListenersProcessTests.h3Curl : "/usr/bin/curl"),
            ["-sSk", "--path-as-is", "--max-time", "20", "-w", "\n%{http_code}"] + arguments, timeout: .seconds(40))
        let lines = output.stdout.split(separator: "\n", omittingEmptySubsequences: false)
        return (Int(lines.last ?? "") ?? 0, lines.dropLast().joined(separator: "\n"))
    }

    /// #0279 to #0281. The binary is a debug build, where a framing mistake stops the server.
    @Test(.timeLimit(.minutes(2))) func oddRequestsAndResponses() async throws {
        let app = try await App(), second = try await App()
        let fixture = try ParityTests.Fixture(config: """
            {"http2": {"cleartext": true}, "proxy": [{"path": "/", "upstreams": ["http://127.0.0.1:\(app.port)", "http://127.0.0.1:\(second.port)"]}]}
            """)
        let (server, base) = try await ParityTests.serve(fixture)
        defer { server.kill() }
        for h2 in [[], ["--http2-prior-knowledge"]] {
            // #0281
            #expect(try await curl(h2 + ["-I", base + "/head"]).body.lowercased().contains("content-length: 4"))
            #expect(try await curl(h2 + [base + "/both"]).body == "hello")
            #expect(try await curl(h2 + [base + "/101"]).status == 502)
        }
        // #0279: an empty path is `/`, which the proxy serves, not the static root.
        #expect(try await curl(["--request-target", "http://x", base]).body == "saw /")
        // #0280: the client's broken bodies are its own fault (400), not the upstreams'.
        let port = try #require(UInt16(base.split(separator: ":").last ?? ""))
        for _ in 0..<8 {
            let connection = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
            let request = "POST /x HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\n"
            try await connection.send(ByteBuffer(bytes: Array(request.utf8)), endOfStream: false)
            var answer = ByteBuffer(capacity: 1024)
            _ = try await connection.receive(into: &answer, maxLength: 1024)
            #expect(answer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }.hasPrefix("HTTP/1.1 400"))
            await connection.close(.normal)
        }
        await app.stop()
        await second.stop()
    }

    @Test(.timeLimit(.minutes(2))) func encodedSlashesAndEarlyRejection() async throws {
        let app = try await App()
        let fixture = try ParityTests.Fixture(config: """
            {"maxBodySize": \(64 << 20), "auth": [{"paths": ["/private"], "realm": "x", "basic": {"users": ["demo:$pbkdf2-sha256$600000$AsongCLf740Km17e3KcMKg$MBlpcLnk9j_NncM5vCjQ5mfq1801odWpCSU8DOANnFE"]}}],
             "proxy": [{"path": "/", "upstream": "http://127.0.0.1:\(app.port)"}]}
            """)
        let (server, base) = try await ParityTests.serve(fixture)
        defer { server.kill() }
        // #0257: no way around auth.
        for path in ["/private/s", "/private%2Fs", "/private%2fs", "/%2Fprivate/s"] {
            #expect(try await curl([base + path]).status == 401, "\(path)")
        }
        #expect(try await curl([base + "/x%2F..%2Fprivate/s"]).status == 403)
        // #0258: the app sees what the client sent.
        #expect(try await curl([base + "/open/a%2Fb"]).body == "saw /open/a%2Fb")
        // #0260: the app's answer, not a 502.
        let upload = FileManager.default.temporaryDirectory.appending(path: "sws-upload-\(UInt64.random(in: 0...UInt64.max))")
        try Data(count: 30 << 20).write(to: upload)
        defer { try? FileManager.default.removeItem(at: upload) }
        for _ in 0..<3 {
            #expect(try await curl(["-H", "Expect:", "-T", upload.path, base + "/reject"]).status == 401)
        }
        await app.stop()
    }

    @Test(.timeLimit(.minutes(2)), .enabled(if: ListenersProcessTests.hasH3Curl))
    func maxBodySizeOverHTTP3AndRedirect() async throws {
        let app = try await App()
        let folder = FileManager.default.temporaryDirectory
        let small = folder.appending(path: "sws-small-\(UInt64.random(in: 0...UInt64.max))")
        let large = folder.appending(path: "sws-large-\(UInt64.random(in: 0...UInt64.max))")
        try Data(count: 12 << 20).write(to: small)
        try Data(count: 14 << 20).write(to: large)
        defer { for file in [small, large] { try? FileManager.default.removeItem(at: file) } }
        let fixture = try ParityTests.Fixture(config: """
            {"drainTimeout": 1, "maxBodySize": \(13 << 20), "http3": true,
             "tls": {"identity": "\(try ListenersProcessTests.identityPath())", "password": "\(TestIdentity.password)", "port": 0, "redirectHTTP": 8443},
             "proxy": [{"path": "/", "upstream": "http://127.0.0.1:\(app.port)"}]}
            """)
        let server = try ParityTests.launch(["--config", fixture.configPath, "--port", "0"])
        defer { server.kill() }
        let ports = try await ListenersProcessTests.ports(server, expecting: 3)
        let base = "https://127.0.0.1:\(try #require(ports.https))"
        // #0259: over the old fixed 10 MiB and under the setting, then over the setting.
        for (flag, h3) in [("--http1.1", false), ("--http2", false), ("--http3-only", true)] {
            #expect(try await curl([flag, "-H", "Expect:", "-T", small.path, base + "/read"], h3: h3).status == 200, "\(flag)")
            #expect(try await curl([flag, "-H", "Expect:", "-T", large.path, base + "/read"], h3: h3).status == 413, "\(flag)")
        }
        // #0262: cleartext is redirected, with a certificate that isn't from ACME.
        let output = try await ChildProcess.run(URL(fileURLWithPath: "/usr/bin/curl"),
            ["-sS", "--max-time", "10", "-o", "/dev/null", "-w", "%{http_code} %{redirect_url}", "http://127.0.0.1:\(ports.http)/a%2Fb?c=d"])
        #expect(output.stdout == "308 https://127.0.0.1:8443/a%2Fb?c=d")
        await app.stop()
    }

    /// #0261: started with a soft limit of 40 descriptors, the server still holds 100 connections.
    @Test(.timeLimit(.minutes(1))) func raisesTheOpenFileLimit() async throws {
        let fixture = try ParityTests.Fixture(config: "{}")
        let server = try ChildProcess(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [
            "-c", "ulimit -S -n 40; exec \"$0\" \"$@\"", try ParityTests.binary().path, "--config", fixture.configPath, "--port", "0",
        ])
        defer { server.kill() }
        let port = try await server.listeningPort()
        var connections: [BSDSocketTransport] = []
        for _ in 0..<100 { connections.append(try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)) }
        var answered = 0
        for connection in connections {
            try await connection.send(ByteBuffer(bytes: Array("GET /none HTTP/1.1\r\nhost: x\r\n\r\n".utf8)), endOfStream: false)
            var buffer = ByteBuffer()
            if try await connection.receive(into: &buffer, maxLength: 4096) > 0 { answered += 1 }
        }
        #expect(answered == 100)
        for connection in connections { await connection.close(.normal) }
    }

    /// #0264: a status file this user can't read is not a missing one.
    @Test(.timeLimit(.minutes(1)), .enabled(if: getuid() != 0)) func unreadableStatusFileIsNotMissing() async throws {
        let fixture = try ParityTests.Fixture(config: "{}")
        let run = URL(fileURLWithPath: fixture.configPath).deletingLastPathComponent().appending(path: "run")
        try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
        let file = run.appending(path: "status.json")
        for (arguments, missing) in [(["cert", "status"], "no status file at"), (["status"], "no status file at"), (["reload"], "no running server")] {
            var output = try await ChildProcess.run(try ParityTests.binary(), arguments + ["--config", fixture.configPath])
            #expect(output.status == 1 && output.stderr.contains(missing), "\(arguments): \(output.stderr)")
            try Data("{}".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            output = try await ChildProcess.run(try ParityTests.binary(), arguments + ["--config", fixture.configPath])
            #expect(output.status == 1 && output.stderr.contains("no permission to read the status file"), "\(arguments): \(output.stderr)")
            #expect(output.stderr.contains("sudo"))
            try FileManager.default.removeItem(at: file)
        }
    }
}
#endif
