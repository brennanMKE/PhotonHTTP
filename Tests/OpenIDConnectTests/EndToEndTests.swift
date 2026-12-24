import Foundation
import HTTP1
import HTTP2
import HTTPCore
import HTTPServer
import HTTPTestSupport
import NetworkTransport
import Testing
@testable import OpenIDConnect

/// #0288 over real connections: curl is the browser, this site and the provider are servers on
/// loopback, and the site reaches the provider with `URLSession`.
@Suite struct EndToEndTests {
    struct ProviderSite: HTTPHandler {
        let provider: Box<FakeProvider?>

        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            let provider = provider.value.withLock { $0 }!
            let body = try await request.body.collect(upTo: 10_000).withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
            let answer = try await provider.send(ProviderRequest(url: provider.issuer + request.string(of: request.path), form: body.isEmpty ? nil : body,
                                                                 authorization: request.headers.firstValueString(for: .authorization)))
            return HTTPResponse(status: HTTPStatus(code: answer.status), body: .bytes(ByteBuffer(bytes: answer.body)))
        }
    }

    static func withServer<Handler: HTTPHandler>(_ handler: Handler, _ body: (UInt16) async throws -> Void) async throws {
        let server = Server(configuration: ServerConfiguration(drainTimeout: .milliseconds(200)),
                            listeners: [.byteStream(try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0)), name: "tcp")],
                            protocols: [HTTP2(), HTTP1()], handler: handler)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { server.requestShutdown() }
            try await body(try await server.waitUntilRunning()[0].port)
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    struct Reply {
        var status = 0
        var headers: [(name: String, value: String)] = []
        var body = ""
        subscript(name: String) -> String { headers.first { $0.name == name }?.value ?? "" }
        var cookies: [String] { headers.filter { $0.name == "set-cookie" }.map { String($0.value.prefix { $0 != ";" }) } }
    }

    static func curl(_ version: String, _ url: String, _ arguments: [String] = []) async throws -> Reply {
        let output = try await ChildProcess.run(URL(fileURLWithPath: "/usr/bin/curl"),
                                                ["-sS", "-i", version, "--max-time", "10"] + arguments + [url], timeout: .seconds(20))
        try #require(output.status == 0, "\(output.stderr)")
        let text = output.stdout.replacing("\r\n", with: "\n")
        let split = try #require(text.firstRange(of: "\n\n"))
        let lines = text[..<split.lowerBound].split(separator: "\n")
        var reply = Reply(status: Int(lines[0].split(separator: " ")[1]) ?? 0, body: String(text[split.upperBound...]))
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            reply.headers.append((parts[0].lowercased(), parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""))
        }
        return reply
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["--http1.1", "--http2-prior-knowledge"])
    func wholeFlow(version: String) async throws {
        let clock = TestClock(), box = Box<FakeProvider?>(nil)
        try await Self.withServer(ProviderSite(provider: box)) { providerPort in
            let provider = try FakeProvider(issuer: "http://127.0.0.1:\(providerPort)", clock: clock)
            box.value.withLock { $0 = provider }
            // The site is behind a name of its own; curl is told where it is.
            let origin = "https://mail.example"
            let signIn = try SignIn(origin: origin, providers: [
                ProviderConfiguration(name: "home", issuer: provider.issuer, clientID: "app", clientSecret: "s", allowsInsecureLoopback: true),
            ], keys: SessionTests.keys, clock: clock.clock) { _, _ in true }

            try await Self.withServer(MiddlewareBuilder.build { signIn; App() }) { port in
                let site = "http://127.0.0.1:\(port)", page = ["-H", "Accept: text/html"]
                let first = try await Self.curl(version, site + "/inbox", page)
                #expect(first.status == 303 && first["location"] == "/sign-in?return_to=%2Finbox")
                let start = try await Self.curl(version, site + first["location"], page)
                let attempt = try #require(start.cookies.first)
                let answer = try provider.authorize(start["location"])
                let back = try await Self.curl(version, answer.replacing(origin, with: site), ["-H", "Cookie: \(attempt)"])
                #expect(back.status == 303 && back["location"] == "/inbox", "\(back)")
                let session = try #require(back.cookies.first { $0.hasPrefix("__Host-photon-session=") })

                let inbox = try await Self.curl(version, site + "/inbox", ["-H", "Cookie: a=b", "-H", "Cookie: \(session)"])
                #expect(inbox.status == 200 && inbox.body == "\(provider.issuer) user-1" && inbox["cache-control"] == "private", "\(inbox)")
                let forged = try await Self.curl(version, site + "/send", ["-X", "POST", "-H", "Cookie: \(session)", "-H", "Origin: https://evil.example"])
                #expect(forged.status == 403)
                let genuine = try await Self.curl(version, site + "/send", ["-X", "POST", "-H", "Cookie: \(session)", "-H", "Origin: \(origin)"])
                #expect(genuine.status == 200)
                #expect(try await Self.curl(version, site + "/api").status == 401)
            }
        }
    }
}
