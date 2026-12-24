import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import Testing
@testable import OpenIDConnect

/// #0286: the `URLSession` transport against a server on loopback.
@Suite struct ProviderTransportTests {
    struct Site: HTTPHandler {
        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            switch request.string(of: request.path) {
            case "/echo":
                let body = try await request.body.collect(upTo: 1000)
                let text = [request.headers.firstValueString(for: .contentType), request.headers.firstValueString(for: .authorization),
                            body.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }].map { $0 ?? "-" }.joined(separator: "|")
                return HTTPResponse(body: .bytes(ByteBuffer(bytes: Array(text.utf8))))
            case "/redirect":
                var response = HTTPResponse(status: .found)
                response.headers.append(.location, "/echo")
                return response
            case "/large":
                return HTTPResponse(body: .stream(length: nil) { writer in
                    for _ in 0..<100 { try await writer.write(ByteBuffer(bytes: [UInt8](repeating: 0x20, count: 1000))) }
                })
            default:
                try await Task.sleep(for: .seconds(20))
                return HTTPResponse()
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func requestsAndLimits() async throws {
        let server = Server(configuration: ServerConfiguration(drainTimeout: .milliseconds(200)),
                            listeners: [.byteStream(try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0)), name: "tcp")],
                            protocols: [HTTP1()], handler: Site())
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { server.requestShutdown() }
            let base = "http://127.0.0.1:\(try await server.waitUntilRunning()[0].port)"
            let transport = URLSessionProviderTransport(timeout: .seconds(2), maximumLength: 50_000)
            func text(_ response: ProviderResponse) -> String { String(decoding: response.body, as: UTF8.self) }

            #expect(text(try await transport.send(ProviderRequest(url: base + "/echo"))) == "-|-|")
            let post = try await transport.send(ProviderRequest(url: base + "/echo", form: "a=b", authorization: "Basic eA=="))
            #expect(text(post) == "application/x-www-form-urlencoded|Basic eA==|a=b")
            #expect(try await transport.send(ProviderRequest(url: base + "/redirect")).status == 302)
            await #expect(throws: ProviderTransportError.tooLarge) { try await transport.send(ProviderRequest(url: base + "/large")) }
            let start = ContinuousClock.now
            await #expect(throws: (any Error).self) { try await transport.send(ProviderRequest(url: base + "/slow")) }
            #expect(ContinuousClock.now - start < .seconds(10))
            server.requestShutdown()
            try await group.waitForAll()
        }
    }
}
