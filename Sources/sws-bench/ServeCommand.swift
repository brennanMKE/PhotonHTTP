import AccessLog
import ConfigFile
import Dispatch
import Foundation
import HTTP1
import HTTP2
import HTTPCore
import HTTPServer
import NetworkTransport
import StaticFiles
import WebSockets

/// `sws-bench serve`: a bench and test harness for the new stack (#0079). The shipped server is
/// the `photon` executable (#0086); this one adds built-in echo and hello handlers.
///
/// Runs a ``Server`` over a `TCPListener` speaking HTTP/1.1 (#0080) with a built-in handler:
/// a `POST` gets its body echoed back, a `PUT` gets the length of its body (read in bounded
/// chunks, so any size works up to `--max-body-size`), and every other request gets `200` with
/// `Hello, World!\n`, or with `--body-size` bytes of `x` (#0081).
/// SIGINT and SIGTERM start a graceful shutdown through `DispatchSource` signal sources, the
/// one place `DispatchQueue` is allowed outside NetworkTransport. No handler calls `exit()`
/// and nothing calls `dispatchMain()`: the command returns its status after `run()` returns.
///
/// Exit status: 0 after a clean shutdown, 1 on a configuration or startup error (with a
/// message on stderr), 2 on a usage error.
enum ServeCommand {
    static let usage = """
        usage: sws-bench serve [--config FILE] [--host HOST] [--port PORT] [--transport nw|bsd]
                               [--max-connections N] [--drain-timeout SECONDS] [--body-size N]
                               [--max-body-size N] [--root DIR]
                               [--tls [--identity FILE] [--password PW]]
                               [--access-log PATH|-] [--access-log-format F] [--metrics]
                               [--websocket-echo PATH] [--h2 | --h2-only]

          --config FILE        http-config.json (README "Configuration"); "host", "port",
                               "transport", "maxConnections", "drainTimeout", "maxBodySize"
                               and "root" apply; flags override it
          --host HOST          numeric address to bind (default 127.0.0.1)
          --transport T        bsd: POSIX sockets + kqueue (BSDSocketListener, default);
                               nw: Network.framework (TCPListener)
          --port PORT          port to bind; 0 picks a free one (default 0)
          --max-connections N  connections served at once (default 1024)
          --drain-timeout S    grace period for open connections on shutdown (default 10)
          --body-size N        answer with N bytes of "x" instead of "Hello, World!\n"
          --max-body-size N    largest request body accepted; larger gets 413 (default 10485760)
          --root DIR           serve the files under DIR with StaticFiles (#0084) instead of
                               the built-in handler
          --tls                serve HTTPS: TLS 1.2+ (1.3 preferred) on a Network.framework
                               listener, ALPN http/1.1 (#0087, #0088); implies --transport nw
          --identity FILE      PKCS#12 server identity for --tls, loaded in memory only
                               (default .test-identity/server.p12, scripts/make-test-identity.sh)
          --password PW        its password (default the test identity's)
          --access-log PATH    append an access log line per request to PATH (O_APPEND);
                               `-` writes to stdout (#0090)
          --access-log-format F  common (default), combined or json
          --metrics            serve request metrics at GET /metrics (Prometheus text)
          --websocket-echo PATH  accept WebSocket handshakes on PATH (RFC 6455, #0108) and
                               echo every message back; other paths are served as usual
          --h2                 also serve HTTP/2 (RFC 9113): cleartext with prior knowledge
                               (h2load, curl --http2-prior-knowledge), and ALPN h2 with --tls
          --h2-only            serve HTTP/2 only, no HTTP/1.1: a cleartext connection that does
                               not start with the preface gets GOAWAY(PROTOCOL_ERROR) instead
                               of an HTTP/1.1 400 (h2spec, scripts/h2spec.sh, #0061)

        Serves HTTP/1.1 (keep-alive, pipelining). POST echoes the request body, PUT answers
        with the body's length, anything else gets 200 text/plain. With --root, every request
        goes to StaticFiles (GET and HEAD only; other methods get 405).

        PHOTON_BLOCKING_THREADS sets the blocking pool's thread count (#0205), as for photon.

        Prints "listening HOST:PORT" on stdout once bound. SIGINT/SIGTERM shut down gracefully.

        With --h3, serves HTTP/3 over QUIC instead (`sws-bench serve --h3 --help`).
        """

    struct Settings: Equatable {
        var host = "127.0.0.1"
        var port: UInt16 = 0
        var transport = TransportKind.bsd
        var maxConnections = 1024
        var drainTimeout = 10.0
        var bodySize: Int?
        var maxBodySize = HTTP1Configuration.defaultMaxBodySize
        var root: String?
        var tls = false
        var identityPath = ".test-identity/server.p12"
        var identityPassword = "sws-test-password"
        /// `-` for stdout.
        var accessLog: String?
        var accessLogFormat = AccessLogFormat.common
        var metrics = false
        /// Request path of the WebSocket echo endpoint.
        var websocketEcho: String?
        /// Serve HTTP/2 next to HTTP/1.1.
        var h2 = false
        /// Serve HTTP/2 without HTTP/1.1.
        var h2Only = false
    }

    struct ConfigError: Error, CustomStringConvertible {
        var description: String
    }

    static func run(_ argv: [String]) async throws -> Int32 {
        if argv.contains("--h3") { return try await H3ServeCommand.run(argv.filter { $0 != "--h3" }) }
        var args = try Arguments(argv, valueOptions: ["config", "host", "port", "transport", "max-connections", "drain-timeout", "body-size", "max-body-size", "root", "access-log", "access-log-format", "identity", "password", "websocket-echo"])
        if args.flag("help") == true { print(usage); return 0 }
        // #0205: as `photon`, PHOTON_BLOCKING_THREADS sizes the blocking pool.
        if let value = ProcessInfo.processInfo.environment["PHOTON_BLOCKING_THREADS"], let threads = Int(value), threads > 0 {
            BlockingPool.configureShared(threads: threads)
        }
        let configPath = args.string("config")
        let host = args.string("host")
        let port = try args.int("port")
        let transport = try args.string("transport").map { argument throws(Arguments.Failure) in try TransportKind(argument: argument) }
        let maxConnections = try args.int("max-connections")
        let drainTimeout = try args.seconds("drain-timeout")
        let bodySize = try args.int("body-size")
        let maxBodySize = try args.int("max-body-size")
        let root = args.string("root")
        let tls = args.flag("tls") ?? false
        let identity = args.string("identity")
        let password = args.string("password")
        let accessLog = args.string("access-log")
        let accessLogFormat = args.string("access-log-format")
        let metrics = args.flag("metrics") ?? false
        let websocketEcho = args.string("websocket-echo")
        let h2Only = args.flag("h2-only") ?? false
        let h2 = (args.flag("h2") ?? false) || h2Only
        try args.checkAllConsumed()

        var settings = Settings()
        do {
            if let configPath { settings = try loadConfig(path: configPath) }
        } catch {
            printError("sws-bench serve: \(error)")
            return 1
        }
        if let host { settings.host = host }
        if let port {
            guard let value = UInt16(exactly: port) else {
                printError("sws-bench serve: invalid port \(port)")
                return 1
            }
            settings.port = value
        }
        if let transport { settings.transport = transport }
        if let maxConnections { settings.maxConnections = maxConnections }
        if let drainTimeout { settings.drainTimeout = drainTimeout }
        if let bodySize {
            guard bodySize >= 0 else {
                printError("sws-bench serve: invalid body size \(bodySize)")
                return 1
            }
            settings.bodySize = bodySize
        }
        if let maxBodySize {
            guard maxBodySize >= 0 else {
                printError("sws-bench serve: invalid max body size \(maxBodySize)")
                return 1
            }
            settings.maxBodySize = maxBodySize
        }
        if let root { settings.root = root }
        settings.tls = settings.tls || tls
        if let identity { settings.identityPath = identity }
        if let password { settings.identityPassword = password }
        if (identity != nil || password != nil) && !settings.tls {
            printError("sws-bench serve: --identity and --password need --tls")
            return 2
        }
        if let accessLog { settings.accessLog = accessLog }
        if let accessLogFormat {
            switch accessLogFormat {
            case "common": settings.accessLogFormat = .common
            case "combined": settings.accessLogFormat = .combined
            case "json": settings.accessLogFormat = .json
            default:
                printError("sws-bench serve: invalid access log format \(accessLogFormat) (common, combined or json)")
                return 2
            }
        }
        settings.metrics = metrics
        settings.h2 = h2
        settings.h2Only = h2Only
        if let websocketEcho {
            guard websocketEcho.hasPrefix("/") else {
                printError("sws-bench serve: --websocket-echo takes a path starting with /")
                return 2
            }
            settings.websocketEcho = websocketEcho
        }
        return await serve(settings)
    }

    /// Reads `path` with the shipped server's parser (ConfigFile, #0086): every key optional,
    /// unknown keys warn, a bad value fails naming the key. Only the keys `serve` uses apply;
    /// the defaults stay those of `serve` (port 0).
    static func loadConfig(path: String) throws -> Settings {
        var defaults = ServerSettings()
        defaults.port = 0
        let file = try ConfigFile.load(path: path, defaults: defaults)
        for warning in file.warnings { printError("sws-bench serve: warning: \(warning)") }
        let parsed = file.settings
        var settings = Settings()
        settings.host = parsed.host
        settings.port = parsed.port
        settings.transport = parsed.transport == .nw ? .nw : .bsd
        settings.maxConnections = parsed.maxConnections
        if let drain = parsed.drainTimeout {
            settings.drainTimeout = Double(drain.components.seconds) + Double(drain.components.attoseconds) / 1e18
        }
        settings.maxBodySize = parsed.maxBodySize
        if file.keys.contains("root") || file.keys.contains("path") { settings.root = parsed.resolvedRoot }
        return settings
    }

    static func serve(_ settings: Settings) async -> Int32 {
        let configuration = ServerConfiguration(
            maxConnections: settings.maxConnections,
            drainTimeout: .milliseconds(Int64((settings.drainTimeout * 1000).rounded())))
        do {
            try configuration.validate()
            // Cleartext TCP: POSIX sockets by default, Network.framework on request (#0113).
            // TLS and QUIC listeners stay on Network.framework.
            let tcp = TCPConfiguration(allowLocalEndpointReuse: false)
            if settings.tls {
                let tls: TLSConfiguration
                do {
                    // The listener offers the ALPN tokens of the registered protocols (#0088).
                    tls = try TLSConfiguration(
                        pkcs12Path: settings.identityPath, password: settings.identityPassword,
                        alpn: ProtocolRegistry(protocols(settings)).alpnTokens)
                } catch {
                    printError("sws-bench serve: cannot load TLS identity \(settings.identityPath): \(error)")
                    return 1
                }
                let listener = try TCPListener(configuration: .init(host: settings.host, port: settings.port, tcp: tcp), tls: tls)
                return await serve(settings, configuration: configuration, listener: listener)
            }
            switch settings.transport {
            case .bsd:
                let listener = try BSDSocketListener(configuration: .init(host: settings.host, port: settings.port, tcp: tcp))
                return await serve(settings, configuration: configuration, listener: listener)
            case .nw:
                let listener = try TCPListener(configuration: .init(host: settings.host, port: settings.port, tcp: tcp))
                return await serve(settings, configuration: configuration, listener: listener)
            }
        } catch {
            printError("sws-bench serve: \(error)")
            return 1
        }
    }

    static func protocols(_ settings: Settings) -> [any ConnectionProtocol] {
        let http1 = HTTP1(configuration: HTTP1Configuration(maxBodySize: settings.maxBodySize))
        guard settings.h2 else { return [http1] }
        let http2 = HTTP2(configuration: HTTP2Configuration(maxRequestBodySize: settings.maxBodySize))
        if settings.h2Only { return [http2] }
        // HTTP/2 first: HTTP/1.1's sniff also matches the `PRI * HTTP/2.0` preface.
        return [http2, http1]
    }

    static func serve<L: TransportListener>(_ settings: Settings, configuration: ServerConfiguration, listener: L) async -> Int32 {
        let protocols = protocols(settings)
        if let root = settings.root {
            let files: StaticFiles
            do {
                files = try StaticFiles(root: root)
            } catch {
                printError("sws-bench serve: cannot serve root \(root): \(error)")
                return 1
            }
            return await serveWithWebSocketEcho(settings, configuration: configuration, listener: listener,
                                                protocols: protocols, handler: files)
        }
        return await serveWithWebSocketEcho(settings, configuration: configuration, listener: listener, protocols: protocols,
                                            handler: ServeHandler(hello: HelloHandler(bodySize: settings.bodySize),
                                                                  maxBodySize: settings.maxBodySize))
    }

    /// Puts the WebSocket echo endpoint in front of `handler` when `--websocket-echo` asks for
    /// it; otherwise the chain has no WebSocket code at all.
    static func serveWithWebSocketEcho<L: TransportListener, H: HTTPHandler>(
        _ settings: Settings, configuration: ServerConfiguration, listener: L, protocols: [any ConnectionProtocol],
        handler: H
    ) async -> Int32 {
        guard let path = settings.websocketEcho else {
            return await serve(settings, configuration: configuration, listener: listener, protocols: protocols,
                               handler: handler)
        }
        let echo = WebSocketUpgrade(path: path) { socket, _ in
            for await message in socket.messages { try await socket.send(message) }
        }
        return await serve(settings, configuration: configuration, listener: listener, protocols: protocols,
                           handler: MiddlewareChain(middleware: echo, next: handler))
    }

    /// Serves `handler`, behind the access log and the metrics endpoint when asked for. Each
    /// combination is its own chain type, so what is not asked for is not in the chain (#0090).
    static func serve<L: TransportListener, H: HTTPHandler>(
        _ settings: Settings, configuration: ServerConfiguration, listener: L, protocols: [any ConnectionProtocol],
        handler: H
    ) async -> Int32 {
        let metrics = settings.metrics ? AccessLogMetrics() : nil
        var log: AccessLog?
        if let path = settings.accessLog {
            log = AccessLog(format: settings.accessLogFormat,
                            destination: path == "-" ? .standardOutput : .file(path: path), metrics: metrics)
        } else if let metrics {
            log = AccessLog(metrics: metrics)
        }
        switch (log, metrics) {
        case (let log?, let metrics?):
            return await run(Server(configuration: configuration, listeners: [listener], protocols: protocols) {
                MetricsEndpoint(metrics: metrics)
                log
                handler
            }, settings)
        case (let log?, nil):
            return await run(Server(configuration: configuration, listeners: [listener], protocols: protocols) {
                log
                handler
            }, settings)
        default:
            return await run(Server(configuration: configuration, listeners: [listener], protocols: protocols,
                                    handler: handler), settings)
        }
    }

    /// Runs `server` until SIGINT or SIGTERM has drained it.
    static func run<L: TransportListener, H: HTTPHandler>(_ server: Server<L, H>, _ settings: Settings) async -> Int32 {
        // Ignore the default actions first, so a signal is never fatal, then route both to a
        // graceful shutdown. The sources are kept alive until the server stops (#0003).
        let queue = DispatchQueue(label: "sws.serve.signals")
        let sources = [SIGINT, SIGTERM].map { number -> any DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                printError("sws-bench serve: signal \(number), shutting down")
                server.requestShutdown()
            }
            source.resume()
            return source
        }
        defer {
            for source in sources { source.cancel() }
        }

        do {
            try await withThrowingDiscardingTaskGroup { group in
                group.addTask {
                    let addresses = try await server.waitUntilRunning()
                    for address in addresses {
                        FileHandle.standardOutput.write(Data("listening \(address)\n".utf8))
                    }
                }
                group.addTask { try await server.run() }
            }
        } catch is CancellationError where server.lifecycleState == .stopped {
            // Stopped before it was running; waitUntilRunning reports that as cancellation.
        } catch {
            printError("sws-bench serve: cannot serve on \(settings.host):\(settings.port): \(describe(error))")
            return 1
        }
        printError("sws-bench serve: stopped")
        return 0
    }
}

/// A transport error with its POSIX meaning (`failed(code: 48)` reads "address already in use").
func describe(_ error: any Error) -> String {
    if case TransportError.failed(let code) = error, code > 0 {
        return "\(String(cString: strerror(code))) (errno \(code))"
    }
    return "\(error)"
}

/// Answers every request with one prebuilt `200 text/plain` response. Returning a copy of a
/// stored response retains its buffers and allocates nothing. `sws-bench h1conn` measures the
/// connection loop with it, so it stays free of suspension points.
struct HelloHandler: HTTPHandler {
    let response: HTTPResponse

    init(bodySize: Int? = nil) {
        var body = ByteBuffer()
        if let bodySize {
            body.append(contentsOf: repeatElement(UInt8(ascii: "x"), count: bodySize))
        } else {
            body.append("Hello, World!\n")
        }
        var headers = HTTPFields()
        headers.append(.contentType, "text/plain; charset=utf-8")
        response = HTTPResponse(status: .ok, headers: headers, body: .bytes(body))
    }

    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        response
    }
}

/// The `serve` handler (#0081): `POST` gets its body echoed back (collected up to
/// `maxBodySize`), `PUT` gets its body's length (read chunk by chunk, so memory stays at one
/// receive whatever the size), and everything else goes to ``HelloHandler``.
struct ServeHandler: HTTPHandler {
    let hello: HelloHandler
    let maxBodySize: Int

    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        switch request.method {
        case .post: try await echo(request)
        case .put: try await length(request)
        default: try await hello.handle(request, context: context)
        }
    }

    func echo(_ request: HTTPRequest) async throws -> HTTPResponse {
        var headers = HTTPFields()
        headers.append(.contentType, "application/octet-stream")
        return HTTPResponse(status: .ok, headers: headers, body: .bytes(try await request.body.collect(upTo: maxBodySize)))
    }

    func length(_ request: HTTPRequest) async throws -> HTTPResponse {
        var length = 0
        for try await chunk in request.body { length += chunk.readableBytes }
        var body = ByteBuffer()
        body.append(decimal: length)
        body.append("\n")
        var headers = HTTPFields()
        headers.append(.contentType, "text/plain; charset=utf-8")
        return HTTPResponse(status: .ok, headers: headers, body: .bytes(body))
    }
}
