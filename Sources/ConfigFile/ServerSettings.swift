import Foundation
public import Compression

/// The server's settings, as read from `http-config.json` (#0086, legacy #0023).
///
/// Every key of the file is optional: a missing key keeps the default documented on its
/// property here, so `{}` (or no file at all) is a working configuration. The README's
/// configuration reference lists the same keys and defaults.
///
/// The settings are plain values. ``ConfigFile`` parses them, the command line overrides
/// them, and the `+Components` extension turns them into the server's configuration values
/// and its middleware chain, registering only the components that are enabled.
public struct ServerSettings: Sendable, Equatable {
    /// Cleartext TCP transport (#0113).
    public enum Transport: String, Sendable, Hashable, CaseIterable {
        /// POSIX sockets and kqueue (`BSDSocketListener`). The default.
        case bsd
        /// Network.framework (`TCPListener`).
        case nw
    }

    /// HTTP/1.1 connection time limits (#0082); `nil` turns a limit off. Seconds in the file.
    public struct Timeouts: Sendable, Equatable {
        /// A request head must be complete this long after its first byte (`408`). Default 10 s.
        public var header: Duration? = .seconds(10)
        /// An idle keep-alive connection is closed after this long. Default 5 s. The legacy
        /// `keepAliveTimeout` key sets this.
        public var idle: Duration? = .seconds(5)
        /// Longest wait for request body bytes (`408`). Default 30 s.
        public var body: Duration? = .seconds(30)
        /// Longest wait for the client to accept response bytes. Default 30 s.
        public var send: Duration? = .seconds(30)
        /// Lingering close after an error response. Default 2 s.
        public var linger: Duration? = .seconds(2)

        public init() {}
    }

    /// What `4xx`/`5xx` responses without a body get (`ErrorPages`, #0085).
    public enum ErrorPagesSetting: Sendable, Equatable {
        /// No error pages: such responses keep their empty body.
        case off
        /// A small generated HTML page. The default.
        case generated
        /// Pages from files: status code to a path relative to ``ServerSettings/root``;
        /// statuses without a file get the generated page. With ``ServerSettings/hosts``, each
        /// site looks in its own root first, then ``ServerSettings/root`` (#0129).
        case files([Int: String])
    }

    /// Numeric address to bind. Default `127.0.0.1` (loopback only); use `0.0.0.0` or `::`
    /// to serve the network.
    public var host = "127.0.0.1"
    /// TCP port. Default 8080; 0 picks a free port.
    public var port: UInt16 = 8080
    /// Directory whose files are served. Relative paths resolve against
    /// ``baseDirectory``. Default `Public`. The legacy key `path` is an alias.
    public var root = "Public"
    /// Directory that relative paths in the settings resolve against: the directory holding
    /// the config file, or the working directory when there is none. Not a key of the file.
    public var baseDirectory = "."
    /// Index files tried, in order, for a directory request. Default `["index.html"]`.
    /// A single string is accepted; the legacy key `defaultIndex` is an alias.
    public var index = ["index.html"]
    /// Extra or overriding MIME types, extension (no dot) to `Content-Type`, checked before the
    /// built-in table. Default none. The legacy array form
    /// `[{"contentType": …, "pathExtensions": […]}]` is accepted too.
    public var mimeTypes: [String: String] = [:]
    /// `Content-Type` for unknown extensions. Default `application/octet-stream`.
    public var defaultMimeType = "application/octet-stream"
    /// Path components answered with `403` wherever they appear, case-insensitively.
    /// Default `["http-config.json", ".git", ".DS_Store"]`.
    public var blockList = ["http-config.json", ".git", ".DS_Store"]
    /// Refuse every path component starting with `.` (except `.well-known`). Default true.
    public var blockDotfiles = true
    /// The `server` response header value (#0245); `nil` sends none. Default `"Photon"`, the
    /// name only. In the file: `"serverHeader": true` (the default), `false`, or a string such
    /// as `"Photon/0.0.7"`. A response that already has a `server` field keeps it.
    public var serverHeader: String? = ServerHeader.defaultValue
    /// `Cache-Control: public, max-age=N` on file responses and `304`s; `nil` sends none.
    /// Default 3600. In the file: `"caching": {"enabled": true, "maxAge": 3600}`.
    public var maxAge: Int? = 3600
    /// Most connections served at once; more wait in the listen backlog. Default 1024.
    public var maxConnections = 1024
    /// Graceful-shutdown grace period for open connections; `nil` waits indefinitely.
    /// Default 10 s.
    public var drainTimeout: Duration? = .seconds(10)
    /// See ``Timeouts``.
    public var timeouts = Timeouts()
    /// Largest request body accepted; larger gets `413`. Default 10 MiB. The legacy key
    /// `maxRequestSize` is an alias.
    public var maxBodySize = 10 * 1024 * 1024
    /// Cleartext transport. Default ``Transport/bsd``.
    public var transport = Transport.bsd
    /// See ``ErrorPagesSetting``. Default ``ErrorPagesSetting/generated``. In the file:
    /// `true`, `false`, or `{"404": "errors/404.html"}`.
    public var errorPages = ErrorPagesSetting.generated

    /// The TLS listener (#0089). `nil` (the default) serves cleartext only. In the file:
    /// `"tls": {"identity": "server.p12", "password": "…", "port": 8443}`.
    public var tls: TLSSettings?
    /// The HTTP/3 (QUIC) listener (#0089, #0103). `nil` (the default) serves no HTTP/3. Needs
    /// ``tls``. In the file: `"http3": {"enabled": true, "port": 8443, "altSvcMaxAge": 86400,
    /// "qpackMaxTableCapacity": 4096, "qpackBlockedStreams": 16}`.
    public var http3: HTTP3Settings?
    /// HTTP/2 (#0119). On by default: TLS listeners offer `h2` and `http/1.1` via ALPN.
    /// `nil` (`"http2": false`) serves HTTP/1.1 only. Cleartext h2c is a separate opt-in
    /// (``HTTP2Settings/cleartext``). In the file:
    /// `"http2": {"enabled": true, "cleartext": false, "maxConcurrentStreams": 100, …}`.
    public var http2: HTTP2Settings? = HTTP2Settings()
    /// Response compression (#0091). `nil` (the default) compresses nothing. In the file:
    /// `"compression": true`, or an object (see ``CompressionSettings``). The legacy
    /// `"enableCompression": true` is the same as `"compression": true`.
    public var compression: CompressionSettings?

    /// The `Compression` component and precompressed static files.
    public struct CompressionSettings: Sendable, Equatable {
        /// Codings, minimum size, MIME types and levels.
        public var configuration = CompressionConfiguration()
        /// Cache encoded variants of small static files (compressed once). Default true.
        public var precompress = true
        /// Serve `file.br` / `file.gz` sidecars as variants. Default true.
        public var sidecars = true

        public init() {}
    }

    /// Virtual hosts (#0092): sites selected by `Host`, each with its own root. Empty (the
    /// default) serves ``root`` for every host. In the file:
    /// `"hosts": [{"names": ["a.test"], "root": "sites/a"}, {"default": true, "root": "Public"}]`.
    public var hosts: [HostSettings] = []

    /// Authentication (#0093): Basic and bearer tokens for path prefixes. Empty (the default)
    /// registers no `Authenticator`. In the file:
    /// `"auth": [{"paths": ["/admin"], "realm": "Admin", "basic": {"file": "users.htpasswd"}}]`.
    public var auth: [AuthSettings] = []

    /// Reverse-proxy mounts (#0124), after auth and before the static files. In the file:
    /// `"proxy": [{"path": "/api", "upstream": "http://127.0.0.1:9000"}]`. Sites of ``hosts``
    /// can have their own (`hosts[].proxy`), tried before these.
    public var proxy: [ProxySettings] = []

    /// The access log (#0125): `AccessLog` outermost in the chain, so it records the final
    /// status of every response. `nil` (the default) logs nothing. In the file:
    /// `"accessLog": {"path": "logs/access.log", "format": "combined", "metrics": "/metrics"}`.
    public var accessLog: AccessLogSettings?

    /// Watching the config file and the files it names (#0142). On by default, polling every
    /// 2 s. In the file: `"reload": {"watch": true, "interval": 2}`, or `"reload": false` to
    /// reload on `SIGHUP` only.
    public var reload = ReloadSettings()

    /// The absolute path of the file these settings were loaded from, if any (#0272).
    public internal(set) var configFile: String?

    /// The status file the server writes for `photon check`, `reload` and `status`
    /// (#0143), relative to ``baseDirectory``. Default `run/status.json`; written only when
    /// the settings come from a config file. `false` or `null` in the file turns it off.
    public var statusFile: String? = "run/status.json"

    /// How the server notices a changed configuration (#0142).
    public struct ReloadSettings: Sendable, Equatable {
        /// Poll the config file and the files a reload reads (``ServerSettings/reloadInputs``)
        /// and reload when one changes. Default true. `SIGHUP` reloads either way.
        public var watch = true
        /// Time between polls. Default 2 s. A change is loaded once the files have stopped
        /// changing for `min(interval, 0.5 s)`, so a half-written file is not read.
        public var interval: Duration = .seconds(2)

        public init(watch: Bool = true, interval: Duration = .seconds(2)) {
            self.watch = watch
            self.interval = interval
        }
    }

    /// The TLS listener's identity and port.
    public struct TLSSettings: Sendable, Equatable {
        /// Where the PKCS#12 password comes from.
        public enum Password: Sendable, Equatable {
            /// The password itself (`"password"`).
            case literal(String)
            /// The name of an environment variable holding it (`"passwordEnv"`).
            case environment(String)
        }

        /// PKCS#12 identity file (certificate and private key), relative to
        /// ``ServerSettings/baseDirectory``. Loaded in memory only; never added to a keychain.
        public var identity: String
        /// The identity's password (for a PEM ``key``: the key's passphrase, empty if none).
        public var password: Password
        /// A PEM private key file (#0159, Linux): ``identity`` is then the PEM certificate chain,
        /// leaf first (certbot's `privkey.pem` and `fullchain.pem`).
        public var key: String?
        /// TCP port of the TLS listener. Default 8443; 0 picks a free one.
        public var port: UInt16 = 8443
        /// A certificate from an ACME CA instead of ``identity`` (#0152); ``identity`` and
        /// ``password`` are unused (empty) when set.
        public var acme: ACMESettings?
        /// Redirect cleartext requests to HTTPS on this port, whatever the certificate's source
        /// (#0262); `nil` (the default) serves the site on the cleartext port too. `true` in the
        /// file is 443. Wins over ``ACMESettings/redirectHTTP``.
        public var redirectHTTP: UInt16?

        public init(identity: String, password: Password, port: UInt16 = 8443) {
            self.identity = identity
            self.password = password
            self.port = port
        }

        /// TLS with a certificate the server obtains over ACME (`tls.acme`).
        public init(acme: ACMESettings, port: UInt16 = 8443) {
            self.identity = ""
            self.password = .literal("")
            self.port = port
            self.acme = acme
        }
    }

    /// The HTTP/3 listener's port and its `Alt-Svc` advertisement.
    public struct HTTP3Settings: Sendable, Equatable {
        /// UDP port of the QUIC listener; `nil` (the default) is the TLS listener's port number,
        /// including the one picked when the TLS port is 0.
        public var port: UInt16?
        /// `ma` of the `Alt-Svc` header sent on TLS responses, in seconds. Default 86400.
        public var altSvcMaxAge: Int = 86_400
        /// QPACK dynamic table capacity offered to clients' encoders, in bytes (#0106,
        /// `SETTINGS_QPACK_MAX_TABLE_CAPACITY`). 0 (the default) decodes with the static table
        /// only.
        public var qpackMaxTableCapacity: Int = 0
        /// Request streams that may wait for QPACK inserts at once
        /// (`SETTINGS_QPACK_BLOCKED_STREAMS`). Default 0; only used with a table capacity.
        public var qpackBlockedStreams: Int = 0
        /// ngtcp2 QUIC engine threads (#0186). 0 (the default, #0212) is one per core, like the
        /// event loops. On macOS the engines share the port through per-client connected
        /// sockets (#0214). Network.framework ignores it.
        public var engineThreads: Int = 0
        /// `"immediateAcks"` (#0213): the ngtcp2 engine acknowledges every packet in the next
        /// packet it sends, which rides in the response (default true). False restores ngtcp2's
        /// delayed acknowledgements. Network.framework ignores it.
        public var immediateAcknowledgements: Bool = true
        /// `"packEngines"` (#0217): on macOS the ngtcp2 engines take new clients only as the
        /// load needs, so a lightly loaded server runs on few engines (default true). False
        /// spreads clients over every engine by address. Linux ignores it.
        public var packEngines: Bool = true
        /// `"reusePathSockets"` (#0221): on macOS an ngtcp2 engine keeps a client path's
        /// connected socket after its last connection ended and connects it to the next new
        /// path (default true). False closes each one. Linux ignores it.
        public var reusePathSockets: Bool = true
        /// `"packShortConnections"` (#0222): on macOS an ngtcp2 engine takes new clients while
        /// its busy share over the last few milliseconds (not the last one) is below 75%, so
        /// short connections pack onto fewer engines: less CPU per new connection, a lower
        /// new-connection rate under a closed-loop load (default true since #0225; false
        /// for the highest new-connection rate). Linux ignores it.
        public var packShortConnections: Bool = true
        /// `"burstEngines"` (#0223): on macOS a burst of new ngtcp2 clients fills this many
        /// engines before it spreads further (default 3 since #0224, 4 before). Fewer: less CPU
        /// per request, a lower keep-alive request rate once the engines are saturated. Linux
        /// ignores it.
        public var burstEngines: Int = 3
        /// Which QUIC implementation serves HTTP/3 (#0186). Linux has ngtcp2 only.
        public var engine: QUICEngineKind = .platformDefault

        /// `"engine"`: `"network"` (Network.framework, macOS) or `"ngtcp2"` (Linux, and macOS
        /// builds with the NGTCP2 package trait).
        public enum QUICEngineKind: String, Sendable, Equatable {
            case network
            case ngtcp2

            /// ngtcp2 wherever it is built in: Linux, and macOS with the NGTCP2 trait, where it
            /// scales across cores and Network.framework's QUIC does not (#0214). Otherwise
            /// Network.framework.
            public static var platformDefault: QUICEngineKind {
                #if canImport(Network) && !NGTCP2
                .network
                #else
                .ngtcp2
                #endif
            }
        }

        public init(port: UInt16? = nil, altSvcMaxAge: Int = 86_400,
                    qpackMaxTableCapacity: Int = 0, qpackBlockedStreams: Int = 0, engineThreads: Int = 0,
                    engine: QUICEngineKind = .platformDefault) {
            self.engineThreads = engineThreads
            self.engine = engine
            self.port = port
            self.altSvcMaxAge = altSvcMaxAge
            self.qpackMaxTableCapacity = qpackMaxTableCapacity
            self.qpackBlockedStreams = qpackBlockedStreams
        }
    }

    /// HTTP/2 settings (#0119). Plain values: the executable turns them into the `HTTP2`
    /// target's `HTTP2Configuration`, so this target does not link HTTP/2.
    public struct HTTP2Settings: Sendable, Equatable {
        /// Serve cleartext connections that start with the HTTP/2 preface (prior knowledge,
        /// RFC 9113 §3.3). Default false: the cleartext listener then speaks only HTTP/1.1 and
        /// reads no bytes ahead to choose a protocol. Turning it on routes every cleartext
        /// connection through protocol sniffing and a replay wrapper.
        public var cleartext = false
        /// `SETTINGS_MAX_CONCURRENT_STREAMS`. Default 100.
        public var maxConcurrentStreams = 100
        /// `SETTINGS_INITIAL_WINDOW_SIZE`, each stream's receive window. Default 65,535.
        public var initialWindowSize = 65_535
        /// Largest request body on HTTP/2; `nil` (the default) uses ``ServerSettings/maxBodySize``.
        public var maxRequestBodySize: Int?
        /// Overrides of the HTTP/2 abuse limits (#0056); unset fields keep the defaults.
        public var abuseLimits = AbuseLimitOverrides()

        public static let maxSupportedConcurrentStreams = 1 << 16
        public static let maxWindowSize = Int(Int32.max)

        public init() {}
    }

    /// `http2.abuseLimits`: each field `nil` keeps the `HTTP2AbuseLimits` default; for the
    /// optional limits, `.some(nil)` (JSON `null`) turns the limit off.
    public struct AbuseLimitOverrides: Sendable, Equatable {
        /// Rate window. Default 10 s.
        public var window: Duration?
        /// Default 100.
        public var maxResetStreamsPerWindow: Int??
        /// Default 1,000.
        public var maxControlFramesPerWindow: Int??
        /// Default 100.
        public var maxEmptyFramesPerWindow: Int??
        /// Default 10,000.
        public var maxWindowUpdatesPerWindow: Int??
        /// Default 1,000.
        public var maxSmallDataFramesPerWindow: Int??
        /// Default 256 bytes.
        public var smallDataFrameSize: Int?
        /// Default 30 s.
        public var windowStallTimeout: Duration??
        /// Default 100,000.
        public var maxStreamsPerConnection: Int??

        public init() {}
    }

    public init() {}

    /// The TLS identity path resolved against ``baseDirectory``.
    public var resolvedIdentityPath: String? {
        guard let tls, tls.acme == nil else { return nil }
        return Self.resolve(tls.identity, against: baseDirectory)
    }

    /// ``TLSSettings/key`` resolved against ``baseDirectory``, when set.
    public var resolvedKeyPath: String? {
        guard let tls, tls.acme == nil, let key = tls.key else { return nil }
        return Self.resolve(key, against: baseDirectory)
    }

    /// The TLS identity's password, reading `environment` for `passwordEnv`. Throws when the
    /// variable is not set.
    public func tlsPassword(environment: [String: String]) throws(ConfigFileError) -> String? {
        guard let tls, tls.acme == nil else { return nil }
        switch tls.password {
        case .literal(let password):
            return password
        case .environment(let name):
            guard let password = environment[name] else {
                throw ConfigFileError(key: "tls.passwordEnv", "\"tls.passwordEnv\": environment variable \(name) is not set")
            }
            return password
        }
    }

    /// Checks the settings as a whole, after command-line overrides: HTTP/3 needs TLS, and the
    /// cleartext and TLS listeners (both TCP) need different ports.
    public func validate() throws(ConfigFileError) {
        if http3 != nil, tls == nil {
            throw ConfigFileError(key: "http3", "\"http3\" needs \"tls\": HTTP/3 uses the TLS identity")
        }
        if let tls, tls.port != 0, tls.port == port {
            throw ConfigFileError(key: "tls.port", "\"tls.port\" \(tls.port) is the cleartext port too; both are TCP")
        }
        try validateACME()
    }

    /// The files other than the config file that building the chain or reloading reads, so a
    /// change to them needs a reload (#0142): the TLS identity, Basic credential files, and
    /// error page files (under ``root`` and, with ``hosts``, under each site's root). Absolute
    /// paths after resolving; a file need not exist.
    public var reloadInputs: [String] {
        var paths: [String] = []
        if let identity = resolvedIdentityPath { paths.append(identity) }
        if let key = resolvedKeyPath { paths.append(key) }
        for area in auth {
            if let file = area.basicFile { paths.append(Self.resolve(file, against: baseDirectory)) }
        }
        if case .files(let pages) = errorPages {
            let roots = [resolvedRoot] + hosts.map { Self.resolve($0.root, against: baseDirectory) }
            for root in roots {
                for page in pages.values.sorted() { paths.append(Self.resolve(page, against: root)) }
            }
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    /// Files and folders the server itself uses that must never be served, even when they are
    /// under a root and whatever ``blockList`` says (#0272): the config file, the status file and
    /// the renewal request next to it, credential files, TLS files, the ACME state folder and
    /// the access log.
    public var privatePaths: [String] {
        var paths: [String] = []
        if let configFile {
            paths.append(configFile)
            if let status = statusFilePath(configPath: configFile) {
                paths.append(status)
                paths.append(URL(fileURLWithPath: status).deletingLastPathComponent().appending(path: "cert-renew").path)
            }
        }
        if let identity = resolvedIdentityPath { paths.append(identity) }
        if let key = resolvedKeyPath { paths.append(key) }
        if let acme = tls?.acme { paths.append(Self.resolve(acme.stateDirectory, against: baseDirectory)) }
        for area in auth {
            if let file = area.basicFile { paths.append(Self.resolve(file, against: baseDirectory)) }
        }
        if let log = resolvedAccessLogPath { paths.append(log) }
        return paths
    }

    /// ``root`` resolved against ``baseDirectory``.
    public var resolvedRoot: String {
        Self.resolve(root, against: baseDirectory)
    }

    /// `path` itself when absolute, else `base/path`.
    public static func resolve(_ path: String, against base: String) -> String {
        if path.hasPrefix("/") || base.isEmpty || base == "." { return path }
        return base.hasSuffix("/") ? base + path : base + "/" + path
    }
}
