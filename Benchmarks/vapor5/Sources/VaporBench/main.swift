// Usage: VaporBench <port> hello|static [root]
// hello:  GET / -> "Hello, World!\n" text/plain; POST /echo echoes the body.
// static: FileMiddleware over <root>, nothing else.
// Logging at .error and no RouteLoggingMiddleware, so neither side pays for per-request logs.

import Foundation
import Logging
import Vapor

let args = CommandLine.arguments
let port = Int(args[1])!
let mode = args[2]

var logger = Logger(label: "bench")
logger.logLevel = .error
try await withLogger(logger) { _ in
    let app = try Application(.production)
    app.serverConfiguration.address = .hostname("127.0.0.1", port: port)

    var mw = Middlewares()
    mw.use(ErrorMiddleware.default(environment: app.environment))
    if mode == "static" {
        mw.use(app.makeFileMiddleware(publicDirectory: args[3]))
    }
    app.middleware = mw

    if mode != "static" {
        app.get { _ -> Response in
            Response(status: .ok, headers: [.contentType: "text/plain; charset=utf-8"],
                     body: .init(staticString: "Hello, World!\n"))
        }
        app.on(.post, "echo", maxBodySize: 10_000_000) { req -> Response in
            let data = try await req.body.collect(max: 10_000_000) ?? Data()
            return Response(status: .ok, body: .init(data: data))
        }
    }

    do {
        try await app.run()
        try await app.shutdown()
    } catch {
        try? await app.shutdown()
        throw error
    }
}
