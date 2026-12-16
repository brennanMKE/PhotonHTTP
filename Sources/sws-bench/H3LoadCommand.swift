import Foundation

/// `sws-bench h3load`: an HTTP/3 load client over the vendored ngtcp2 (#0218), for loopback
/// servers. Reuses connections (N connections, `-p` streams each), or opens a new QUIC
/// connection per request (`--new-connection`: full TLS 1.3 handshake, one GET, close), which
/// oha cannot do over HTTP/3.
enum H3LoadCommand {
    static let usage = """
        usage: sws-bench h3load [options] https://127.0.0.1:PORT/PATH

          -c, --connections N  concurrent connections (default 16)
          -t, --threads N      worker threads, each with its own sockets and loop
                               (default min(connections, 4))
          -p, --parallel N     requests in flight per connection (default 1; reuse only)
          -z, --duration S     seconds to issue requests, e.g. 10, 10s, 500ms (default 10)
          -n, --requests N     stop after N requests instead (all must complete)
          --new-connection     a new QUIC connection (handshake) for every request
          --resume             resume TLS sessions: each thread offers the newest session
                               ticket it received on every new connection (the first one
                               of each thread is a full handshake)
          --grace S            time for in-flight requests with -n (default 5)
          --tls-groups LIST    TLS key-exchange groups, e.g. X25519 (default OpenSSL's:
                               X25519MLKEM768 first, as current browsers)
          --log-slow           print the client port and timings of each request that took
                               900 ms or more to stderr
          --json               print JSON (oha's summary/latencyPercentiles/statusCodeDistribution/
                               errorDistribution keys, plus "client": CPU per request)

        Loopback only (numeric 127.0.0.0/8 or ::1). The server's certificate is not verified.
        Needs a build with the ngtcp2 client: swift build --traits default,NGTCP2 (macOS).
        """

    static let shortOptions = ["-c": "--connections", "-t": "--threads", "-p": "--parallel",
                               "-z": "--duration", "-n": "--requests"]

    static func run(_ argv: [String]) throws -> Int32 {
        let expanded = argv.map { shortOptions[$0] ?? $0 }
        var args = try Arguments(expanded, valueOptions: ["connections", "threads", "parallel", "duration", "requests", "grace", "url", "tls-groups"])
        if args.flag("help") == true { print(usage); return 0 }
        var options = H3LoadOptions()
        if let value = try args.int("connections") { options.connections = max(1, value) }
        if let value = try args.int("threads") { options.threads = value }
        if let value = try args.int("parallel") { options.parallel = max(1, min(value, 64)) }
        if let value = try args.seconds("duration") { options.duration = value }
        if let value = try args.int("requests") { options.requests = max(1, value) }
        if let value = try args.seconds("grace") { options.grace = value }
        options.newConnection = args.flag("new-connection") ?? false
        options.resume = args.flag("resume") ?? false
        options.tlsGroups = args.string("tls-groups")
        options.logSlow = args.flag("log-slow") ?? false
        let json = args.flag("json") ?? false
        let urlText = args.string("url") ?? args.positional.first
        try args.checkAllConsumed()

        guard let urlText, let url = URL(string: urlText), url.scheme == "https", let host = url.host(), let port = url.port,
              let portValue = UInt16(exactly: port) else {
            printError("sws-bench h3load: give the URL as https://127.0.0.1:PORT/PATH\n\n" + usage)
            return 2
        }
        options.host = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        options.port = portValue
        let path = url.path(percentEncoded: true)
        options.path = path.isEmpty ? "/" : path
        if let query = url.query(percentEncoded: true) { options.path += "?" + query }

        #if canImport(CNGTCP2) && ((os(Linux) && HTTP3) || NGTCP2)
        let result = try H3LoadClient.run(options)
        print(json ? try JSONOutput.encode(result) : describe(result))
        return result.client.requests > 0 ? 0 : 1
        #else
        _ = json
        printError("sws-bench h3load: this build has no ngtcp2 client; build with --traits default,NGTCP2 (macOS)")
        return 2
        #endif
    }

    static func describe(_ r: H3LoadResult) -> String {
        var lines: [String] = []
        let c = r.client
        lines.append("sws-bench h3load \(r.url)")
        lines.append("  \(c.newConnection ? "new connection per request" : "reuse, \(c.parallel) stream(s) per connection"), "
            + "connections \(c.connections), threads \(c.threads), \(String(format: "%.2f", r.summary.total)) s")
        lines.append("  requests     \(c.requests)  (\(String(format: "%.0f", r.summary.requestsPerSec)) req/s)")
        if let l = r.latencyPercentiles {
            lines.append("  latency ms   p50 \(ms(l.p50))  p90 \(ms(l.p90))  p99 \(ms(l.p99))  p99.9 \(ms(l.p999))  max \(ms(l.max))  ≥900 ms \(l.slow)")
        }
        let statuses = r.statusCodeDistribution.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
        lines.append("  statuses     \(statuses.isEmpty ? "none" : statuses)")
        let errors = r.errorDistribution.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
        lines.append("  errors       \(r.errorDistribution.values.reduce(0, +))\(errors.isEmpty ? "" : "  (\(errors))")")
        lines.append("  connections  \(c.connectionsOpened) opened, \(c.handshakes) handshakes (\(c.resumed) resumed), \(c.inFlightAtEnd) requests in flight at the end")
        lines.append("  datagrams    \(c.datagramsSent) sent, \(c.datagramsReceived) received")
        lines.append("  client CPU   \(String(format: "%.2f", c.cpuUserSeconds)) s user + \(String(format: "%.2f", c.cpuSystemSeconds)) s sys, "
            + "\(String(format: "%.1f", c.cpuMicrosPerRequest)) µs per request")
        return lines.joined(separator: "\n")
    }

    private static func ms(_ seconds: Double) -> String {
        let value = seconds * 1000
        return String(format: value < 10 ? "%.3f" : "%.1f", value)
    }
}
