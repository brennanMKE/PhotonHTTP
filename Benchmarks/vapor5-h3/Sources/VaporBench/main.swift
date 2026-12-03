// Usage: VaporBench <port> static <root> <cert.pem> <key.pem>
// FileMiddleware over <root> on HTTPS (HTTP/1.1, HTTP/2) and HTTP/3, TCP and UDP on <port>.
// Logging at .error and no RouteLoggingMiddleware, as in Benchmarks/vapor5.

import Foundation
import Logging
import Vapor

let args = CommandLine.arguments
let port = Int(args[1])!

var logger = Logger(label: "bench")
logger.logLevel = .error
try await withLogger(logger) { _ in
    let app = try Application(.production)
    app.serverConfiguration.address = .hostname("127.0.0.1", port: port)
    app.serverConfiguration.tlsConfiguration = .pemFile(certificateChainPath: args[4], privateKeyPath: args[5])
    app.serverConfiguration.httpVersions = [.http1_1, .http2, .http3]

    var mw = Middlewares()
    mw.use(ErrorMiddleware.default(environment: app.environment))
    mw.use(app.makeFileMiddleware(publicDirectory: args[3]))
    app.middleware = mw

    do {
        try await app.run()
        try await app.shutdown()
    } catch {
        try? await app.shutdown()
        throw error
    }
}
