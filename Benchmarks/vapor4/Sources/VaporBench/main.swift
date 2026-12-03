// Usage: VaporBench <port> hello|static [root]
// hello:  GET / -> "Hello, World!\n" text/plain; POST /echo echoes the body.
// static: FileMiddleware over <root>, nothing else.
// Logging at .error and no RouteLoggingMiddleware, so neither side pays for per-request logs.
import Vapor

let args = CommandLine.arguments
let port = Int(args[1])!
let mode = args[2]

var env = Environment.production
env.arguments = [args[0]]
let app = try await Application.make(env)
app.logger.logLevel = .error
app.http.server.configuration.hostname = "127.0.0.1"
app.http.server.configuration.port = port
app.http.server.configuration.reuseAddress = true
app.routes.defaultMaxBodySize = "10mb"

app.middleware = .init()
app.middleware.use(ErrorMiddleware.default(environment: app.environment))

if mode == "static" {
    app.middleware.use(FileMiddleware(publicDirectory: args[3]))
} else {
    app.get { _ -> Response in
        var h = HTTPHeaders()
        h.contentType = .plainText
        return Response(status: .ok, headers: h, body: .init(staticString: "Hello, World!\n"))
    }
    app.on(.POST, "echo", body: .collect(maxSize: "10mb")) { req -> Response in
        Response(status: .ok, body: .init(buffer: req.body.data ?? ByteBuffer()))
    }
}

try await app.execute()
try await app.asyncShutdown()
