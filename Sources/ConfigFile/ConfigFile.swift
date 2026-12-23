import Compression
public import Foundation

/// An error in a config file. The description names the file and, for a bad value, the key.
public struct ConfigFileError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The key at fault (dotted for nested keys, such as `timeouts.idle`), when there is one.
    public var key: String?
    public var description: String

    public init(key: String? = nil, _ description: String) {
        self.key = key
        self.description = description
    }
}

/// `http-config.json` parsed into ``ServerSettings`` (#0086, legacy #0023).
///
/// - Every key is optional; missing keys keep their default (or the `defaults` passed in).
/// - Unknown keys do not fail: each adds a line to ``warnings``.
/// - A value of the wrong type or out of range throws ``ConfigFileError`` naming the key.
/// - Legacy keys that no longer do anything (`enableETags`) are accepted with a warning.
/// - `accessLog` (#0125) adds the `AccessLog` component (and optionally `MetricsEndpoint`).
/// - `tls` and `http3` (#0089) add the TLS and HTTP/3 listeners; HTTP/3 needs TLS.
///
/// Foundation is used here: the file is read once at startup, never on the request path.
public struct ConfigFile: Sendable {
    /// The settings: `defaults` with every key in the file applied.
    public var settings: ServerSettings
    /// One line per ignored key or value.
    public var warnings: [String]
    /// The top-level keys present in the file.
    public var keys: Set<String>
    /// Values of reserved keys (none at present), as JSON objects, for the components that
    /// will read them.
    public var reserved: [String: ReservedValue]
    /// SHA-256 (lowercase hex) of the bytes parsed, when read with ``load(path:defaults:)``
    /// (#0143).
    public var contentSHA256: String?

    /// A reserved key's value, kept as text so it stays `Sendable`.
    public struct ReservedValue: Sendable, Equatable {
        /// The value re-serialized as JSON.
        public var json: String
    }

    /// Keys whose components are not built yet; accepted and passed through.
    /// `accessLog` was reserved until #0125 claimed it.
    public static let reservedKeys: Set<String> = []
    /// Legacy keys that have no effect any more.
    public static let ignoredLegacyKeys: [String: String] = [
        "enableETags": "ETags are always sent (metadata-based, no hashing)",
    ]

    /// Reads and parses the file at `path`. ``ServerSettings/baseDirectory`` becomes the file's
    /// directory, so a relative `root` is relative to the file.
    public static func load(path: String, defaults: ServerSettings = ServerSettings()) throws(ConfigFileError) -> ConfigFile {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw ConfigFileError("cannot read config file \(path): \(Self.reason(error))")
        }
        var base = defaults
        base.baseDirectory = URL(fileURLWithPath: path).deletingLastPathComponent().path
        base.configFile = URL(fileURLWithPath: path).path
        var file = try parse(data, source: path, defaults: base)
        file.contentSHA256 = ServerStatus.sha256(data)
        return file
    }

    /// Parses JSON `data`; `source` names it in messages.
    public static func parse(_ data: Data, source: String = "config", defaults: ServerSettings = ServerSettings()) throws(ConfigFileError) -> ConfigFile {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw ConfigFileError("config file \(source) is not valid JSON: \(Self.reason(error))")
        }
        guard let dictionary = object as? [String: Any] else {
            throw ConfigFileError("config file \(source) is not a JSON object")
        }
        var parser = Parser(source: source, settings: defaults)
        try parser.apply(dictionary)
        if parser.settings.http3 != nil, parser.settings.tls == nil {
            throw parser.fail("http3", "needs \"tls\": HTTP/3 uses the TLS identity")
        }
        try parser.settings.validateACME()
        return ConfigFile(settings: parser.settings, warnings: parser.warnings,
                          keys: Set(dictionary.keys), reserved: parser.reserved)
    }

    static func reason(_ error: any Error) -> String {
        let nsError = error as NSError
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(underlying.code)))
        }
        if let debug = nsError.userInfo["NSDebugDescription"] as? String { return debug }
        return nsError.localizedDescription
    }
}

/// Applies a decoded JSON object to settings, key by key.
struct Parser {
    let source: String
    var settings: ServerSettings
    var warnings: [String] = []
    var reserved: [String: ConfigFile.ReservedValue] = [:]

    init(source: String, settings: ServerSettings) {
        self.source = source
        self.settings = settings
    }

    func fail(_ key: String, _ expectation: String) -> ConfigFileError {
        ConfigFileError(key: key, "config file \(source): \"\(key)\" \(expectation)")
    }

    mutating func warn(_ text: String) {
        warnings.append("config file \(source): \(text)")
    }

    mutating func apply(_ object: [String: Any]) throws(ConfigFileError) {
        // Sorted, so warnings and the first error do not depend on dictionary order.
        for key in object.keys.sorted() {
            let value = object[key]!
            switch key {
            case "host":
                let host = try string(value, key)
                guard !host.isEmpty else { throw fail(key, "must not be empty") }
                settings.host = host
            case "port":
                settings.port = UInt16(try integer(value, key, in: 0...65535))
            case "root", "path":
                if object["root"] != nil, object["path"] != nil, key == "path" {
                    warn("\"path\" ignored because \"root\" is set")
                    continue
                }
                let root = try string(value, key)
                guard !root.isEmpty else { throw fail(key, "must not be empty") }
                settings.root = root
            case "index", "defaultIndex":
                if object["index"] != nil, object["defaultIndex"] != nil, key == "defaultIndex" {
                    warn("\"defaultIndex\" ignored because \"index\" is set")
                    continue
                }
                let names = value is String ? [try string(value, key)] : try strings(value, key)
                guard !names.contains(where: { $0.isEmpty || $0.contains("/") }) else {
                    throw fail(key, "must be file names (not empty, no \"/\")")
                }
                settings.index = names
            case "mimeTypes":
                settings.mimeTypes = try mimeTypes(value, key)
            case "defaultMimeType":
                let type = try string(value, key)
                guard !type.isEmpty else { throw fail(key, "must not be empty") }
                settings.defaultMimeType = type
            case "blockList":
                settings.blockList = try strings(value, key)
            case "blockDotfiles":
                settings.blockDotfiles = try bool(value, key)
            case "serverHeader":
                if value is NSNull {
                    settings.serverHeader = nil
                } else if Self.isBool(value) {
                    settings.serverHeader = try bool(value, key) ? ServerHeader.defaultValue : nil
                } else {
                    let text = try string(value, key)
                    guard ServerHeader.isValid(text) else {
                        throw fail(key, "must be true, false or a field value (visible ASCII, spaces only inside, not empty)")
                    }
                    settings.serverHeader = text
                }
            case "caching":
                try caching(value, key)
            case "maxConnections":
                settings.maxConnections = try integer(value, key, in: 1...Int(Int32.max))
            case "drainTimeout":
                settings.drainTimeout = try seconds(value, key, zeroMeansOff: false)
            case "timeouts":
                try timeouts(value, key)
            case "keepAliveTimeout":
                if (object["timeouts"] as? [String: Any])?["idle"] != nil {
                    warn("\"keepAliveTimeout\" ignored because \"timeouts.idle\" is set")
                    continue
                }
                settings.timeouts.idle = try seconds(value, key)
            case "maxBodySize", "maxRequestSize":
                if object["maxBodySize"] != nil, object["maxRequestSize"] != nil, key == "maxRequestSize" {
                    warn("\"maxRequestSize\" ignored because \"maxBodySize\" is set")
                    continue
                }
                settings.maxBodySize = try integer(value, key, in: 0...Int.max)
            case "transport":
                let text = try string(value, key)
                guard let transport = ServerSettings.Transport(rawValue: text) else {
                    throw fail(key, "must be one of \(ServerSettings.Transport.allCases.map { "\"\($0.rawValue)\"" }.joined(separator: ", "))")
                }
                settings.transport = transport
            case "errorPages":
                settings.errorPages = try errorPages(value, key)
            case "hosts":
                settings.hosts = try hosts(value, key)
            case "auth":
                settings.auth = try auth(value, key)
            case "proxy":
                settings.proxy = try proxy(value, key)
            case "accessLog":
                settings.accessLog = try accessLog(value, key)
            case "tls":
                settings.tls = try tls(value, key)
            case "http3":
                settings.http3 = try http3(value, key)
            case "http2":
                settings.http2 = try http2(value, key)
            case "compression":
                settings.compression = try compression(value, key)
            case "reload":
                settings.reload = try reload(value, key)
            case "statusFile":
                if value is NSNull {
                    settings.statusFile = nil
                } else if Self.isBool(value) {
                    guard try !bool(value, key) else { throw fail(key, "must be a path, false or null") }
                    settings.statusFile = nil
                } else {
                    let path = try string(value, key)
                    guard !path.isEmpty else { throw fail(key, "must not be empty") }
                    settings.statusFile = path
                }
            case "enableCompression":
                if object["compression"] != nil {
                    warn("\"enableCompression\" ignored because \"compression\" is set")
                    continue
                }
                settings.compression = try bool(value, key) ? ServerSettings.CompressionSettings() : nil
            case _ where ConfigFile.reservedKeys.contains(key):
                reserved[key] = ConfigFile.ReservedValue(json: Self.json(value))
                warn("\"\(key)\" is reserved for a component that is not available yet; ignored")
            case _ where ConfigFile.ignoredLegacyKeys[key] != nil:
                warn("\"\(key)\" has no effect: \(ConfigFile.ignoredLegacyKeys[key]!)")
            default:
                warn("unknown key \"\(key)\" ignored")
            }
        }
    }

    // MARK: Sections

    mutating func caching(_ value: Any, _ key: String) throws(ConfigFileError) {
        if Self.isBool(value) {
            settings.maxAge = try bool(value, key) ? (settings.maxAge ?? 3600) : nil
            return
        }
        let object = try dictionary(value, key)
        var enabled = true
        var maxAge = settings.maxAge ?? 3600
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            switch name {
            case "enabled": enabled = try bool(object[name]!, path)
            case "maxAge": maxAge = try integer(object[name]!, path, in: 0...Int(Int32.max))
            default: warn("unknown key \"\(path)\" ignored")
            }
        }
        settings.maxAge = enabled ? maxAge : nil
    }

    /// `"reload": {"watch": true, "interval": 2}` (#0142); `true`/`false` sets `watch` alone.
    mutating func reload(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.ReloadSettings {
        var reload = ServerSettings.ReloadSettings()
        if Self.isBool(value) {
            reload.watch = try bool(value, key)
            return reload
        }
        let object = try dictionary(value, key, expectation: "must be true, false or {\"watch\", \"interval\"}")
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            switch name {
            case "watch":
                reload.watch = try bool(object[name]!, path)
            case "interval":
                let expectation = "must be a number of seconds from 0.01 to 3600"
                let seconds = try number(object[name]!, path, expectation: expectation)
                guard seconds.isFinite, seconds >= 0.01, seconds <= 3600 else { throw fail(path, expectation) }
                reload.interval = .milliseconds(Int64((seconds * 1000).rounded()))
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        return reload
    }

    /// `"tls": {"identity": "server.p12", "password": "…" | "passwordEnv": "VAR", "port": 8443}`;
    /// `false`, `null` or `"enabled": false` turns it off.
    mutating func tls(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.TLSSettings? {
        if value is NSNull { return nil }
        if Self.isBool(value) {
            guard try !bool(value, key) else { throw fail(key, "must be an object with \"identity\" and \"password\" or \"passwordEnv\", or with \"acme\"") }
            return nil
        }
        let object = try dictionary(value, key)
        if object["acme"] != nil, let other = ["identity", "password", "passwordEnv", "key"].first(where: { object[$0] != nil }) {
            // #0152: one source of certificates.
            throw fail(key, "has both \"acme\" and \"\(other)\": use \"identity\" (with \"password\" or \"passwordEnv\") for a PKCS#12 file you renew yourself, or \"acme\" for a certificate the server obtains and renews (docs/guide/acme.md), not both")
        }
        var enabled = true
        var identity: String?
        var password: ServerSettings.TLSSettings.Password?
        var keyFile: String?
        var acme: ServerSettings.ACMESettings?
        var redirect: UInt16?
        var port: UInt16 = 8443
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let element = object[name]!
            switch name {
            case "enabled":
                enabled = try bool(element, path)
            case "identity":
                let text = try string(element, path)
                guard !text.isEmpty else { throw fail(path, "must not be empty") }
                identity = text
            case "password":
                if object["passwordEnv"] != nil { throw fail(key, "must have \"password\" or \"passwordEnv\", not both") }
                password = .literal(try string(element, path))
            case "passwordEnv":
                let text = try string(element, path)
                guard !text.isEmpty else { throw fail(path, "must name an environment variable") }
                password = .environment(text)
            case "key":
                let text = try string(element, path)
                guard !text.isEmpty else { throw fail(path, "must not be empty") }
                keyFile = text
            case "port":
                port = UInt16(try integer(element, path, in: 0...65535))
            case "acme":
                acme = try self.acme(element, path)
            case "redirectHTTP":
                redirect = try redirectHTTP(element, path)
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        guard enabled else { return nil }
        if let acme {
            var settings = ServerSettings.TLSSettings(acme: acme, port: port)
            settings.redirectHTTP = redirect
            return settings
        }
        guard let identity else { throw fail("\(key).identity", "must be set to a PKCS#12 file (or use \"\(key).acme\" for a certificate from Let's Encrypt)") }
        if let keyFile {
            // PEM certificate chain + key (#0159): a password only for an encrypted key.
            var settings = ServerSettings.TLSSettings(identity: identity, password: password ?? .literal(""), port: port)
            settings.key = keyFile
            settings.redirectHTTP = redirect
            return settings
        }
        guard let password else { throw fail("\(key).password", "or \"\(key).passwordEnv\" must be set") }
        var settings = ServerSettings.TLSSettings(identity: identity, password: password, port: port)
        settings.redirectHTTP = redirect
        return settings
    }

    /// `"http3": {"enabled": true, "port": 8443, "altSvcMaxAge": 86400, "qpackMaxTableCapacity": 0,
    /// "qpackBlockedStreams": 0, "engineThreads": 0, "engine": "network", "immediateAcks": true,
    /// "packEngines": true, "reusePathSockets": true, "packShortConnections": true, "burstEngines": 3}`;
    /// `true` alone is HTTP/3 on the TLS port; `false`, `null` or `"enabled": false` turns it off.
    mutating func http3(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.HTTP3Settings? {
        if value is NSNull { return nil }
        if Self.isBool(value) { return try bool(value, key) ? ServerSettings.HTTP3Settings() : nil }
        let object = try dictionary(value, key, expectation: "must be true, false or an object")
        var enabled = true
        var settings = ServerSettings.HTTP3Settings()
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let element = object[name]!
            switch name {
            case "enabled":
                enabled = try bool(element, path)
            case "port":
                // null: the TLS port number.
                settings.port = element is NSNull ? nil : UInt16(try integer(element, path, in: 0...65535))
            case "altSvcMaxAge":
                settings.altSvcMaxAge = try integer(element, path, in: 0...Int(Int32.max))
            case "qpackMaxTableCapacity":
                // #0106: the decoder's dynamic table; 0 keeps it off.
                settings.qpackMaxTableCapacity = try integer(element, path, in: 0...1_048_576)
            case "qpackBlockedStreams":
                settings.qpackBlockedStreams = try integer(element, path, in: 0...1_000)
            case "engineThreads":
                // #0186: ngtcp2 engine threads on Linux; 0 (the default, #0212) is one per core.
                settings.engineThreads = try integer(element, path, in: 0...255)
            case "immediateAcks":
                // #0213: ngtcp2 acknowledges each packet in its next packet (false: ngtcp2's default).
                settings.immediateAcknowledgements = try bool(element, path)
            case "packEngines":
                // #0217: macOS ngtcp2 engines take new clients as the load needs (false: by address hash).
                settings.packEngines = try bool(element, path)
            case "reusePathSockets":
                // #0221: macOS ngtcp2 keeps ended path sockets for new paths (false: closes them).
                settings.reusePathSockets = try bool(element, path)
            case "packShortConnections":
                // #0222: macOS ngtcp2 engines take new clients by a busy share averaged over a few ms.
                settings.packShortConnections = try bool(element, path)
            case "burstEngines":
                // #0223: macOS ngtcp2: engines a burst of new clients fills before spreading further.
                settings.burstEngines = try integer(element, path, in: 1...255)
            case "engine":
                // #0186: "network" (Network.framework) or "ngtcp2"; ServerMain checks the build has it.
                guard let name = element as? String, let engine = ServerSettings.HTTP3Settings.QUICEngineKind(rawValue: name) else {
                    throw fail(path, "must be \"network\" or \"ngtcp2\"")
                }
                settings.engine = engine
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        return enabled ? settings : nil
    }

    /// `"http2": {"enabled": true, "cleartext": false, "maxConcurrentStreams": 100,
    /// "initialWindowSize": 65535, "maxRequestBodySize": 10485760, "abuseLimits": {…}}`; `true`
    /// alone is the defaults; `false`, `null` or `"enabled": false` serves HTTP/1.1 only (#0119).
    mutating func http2(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.HTTP2Settings? {
        if value is NSNull { return nil }
        if Self.isBool(value) { return try bool(value, key) ? ServerSettings.HTTP2Settings() : nil }
        let object = try dictionary(value, key, expectation: "must be true, false or an object")
        var enabled = true
        var result = ServerSettings.HTTP2Settings()
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let element = object[name]!
            switch name {
            case "enabled":
                enabled = try bool(element, path)
            case "cleartext":
                result.cleartext = try bool(element, path)
            case "maxConcurrentStreams":
                result.maxConcurrentStreams = try integer(element, path, in: 0...ServerSettings.HTTP2Settings.maxSupportedConcurrentStreams)
            case "initialWindowSize":
                result.initialWindowSize = try integer(element, path, in: 0...ServerSettings.HTTP2Settings.maxWindowSize)
            case "maxRequestBodySize":
                result.maxRequestBodySize = element is NSNull ? nil : try integer(element, path, in: 0...Int.max)
            case "abuseLimits":
                result.abuseLimits = try abuseLimits(element, path)
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        return enabled ? result : nil
    }

    /// `http2.abuseLimits`: counts are integers (`null` turns a limit off), times are seconds.
    mutating func abuseLimits(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.AbuseLimitOverrides {
        let object = try dictionary(value, key)
        var result = ServerSettings.AbuseLimitOverrides()
        let maxCount = Int(Int32.max)
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let element = object[name]!
            func count(minimum: Int = 0) throws(ConfigFileError) -> Int? {
                element is NSNull ? nil : try integer(element, path, in: minimum...maxCount)
            }
            switch name {
            case "window":
                guard let window = try seconds(element, path), window > .zero else {
                    throw fail(path, "must be a positive number of seconds")
                }
                result.window = window
            case "maxResetStreamsPerWindow": result.maxResetStreamsPerWindow = .some(try count())
            case "maxControlFramesPerWindow": result.maxControlFramesPerWindow = .some(try count())
            case "maxEmptyFramesPerWindow": result.maxEmptyFramesPerWindow = .some(try count())
            case "maxWindowUpdatesPerWindow": result.maxWindowUpdatesPerWindow = .some(try count())
            case "maxSmallDataFramesPerWindow": result.maxSmallDataFramesPerWindow = .some(try count())
            case "maxStreamsPerConnection": result.maxStreamsPerConnection = .some(try count(minimum: 1))
            case "smallDataFrameSize":
                result.smallDataFrameSize = try integer(element, path, in: 0...maxCount)
            case "windowStallTimeout":
                result.windowStallTimeout = .some(try seconds(element, path))
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        return result
    }

    /// `"compression": {"enabled": true, "encodings": ["br", "gzip", "deflate"], "minimumSize": 1024,
    /// "level": 4, "precompressionLevel": 9, "mimeTypes": ["text/*", …], "precompress": true,
    /// "sidecars": true}`; `true` alone is every default; `false`, `null` or `"enabled": false`
    /// turns it off (#0091).
    mutating func compression(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.CompressionSettings? {
        if value is NSNull { return nil }
        if Self.isBool(value) { return try bool(value, key) ? ServerSettings.CompressionSettings() : nil }
        let object = try dictionary(value, key, expectation: "must be true, false or an object")
        var enabled = true
        var result = ServerSettings.CompressionSettings()
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let element = object[name]!
            switch name {
            case "enabled":
                enabled = try bool(element, path)
            case "encodings":
                var codings: [ContentCoding] = []
                for text in try strings(element, path) {
                    guard let coding = ContentCoding(name: text) else {
                        throw fail(path, "must list \"br\", \"gzip\" or \"deflate\" (not \"\(text)\")")
                    }
                    if !codings.contains(coding) { codings.append(coding) }
                    // Brotli comes from Apple's libcompression: Linux builds encode gzip and
                    // deflate only (M19 #0154), but serve `.br` sidecars (#0248).
                    if !coding.isAvailable {
                        warn("\"\(path)\": \"\(text)\" cannot be encoded on this platform: responses are not compressed with it, but its sidecars are served")
                    }
                }
                result.configuration.encodings = codings
            case "minimumSize":
                result.configuration.minimumSize = try integer(element, path, in: 0...Int(Int32.max))
            case "level":
                result.configuration.level = try integer(element, path, in: 1...9)
            case "precompressionLevel":
                result.configuration.precompressionLevel = try integer(element, path, in: 1...9)
            case "mimeTypes":
                let types = try strings(element, path)
                guard !types.contains(where: \.isEmpty) else { throw fail(path, "must not contain empty types") }
                result.configuration.mimeTypes = types
            case "precompress":
                result.precompress = try bool(element, path)
            case "sidecars":
                result.sidecars = try bool(element, path)
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        return enabled ? result : nil
    }

    mutating func timeouts(_ value: Any, _ key: String) throws(ConfigFileError) {
        let object = try dictionary(value, key)
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let limit = try seconds(object[name]!, path)
            switch name {
            case "header": settings.timeouts.header = limit
            case "idle": settings.timeouts.idle = limit
            case "body": settings.timeouts.body = limit
            case "send": settings.timeouts.send = limit
            case "linger": settings.timeouts.linger = limit
            default: warn("unknown key \"\(path)\" ignored")
            }
        }
    }

    func mimeTypes(_ value: Any, _ key: String) throws(ConfigFileError) -> [String: String] {
        var result: [String: String] = [:]
        if let array = value as? [Any] {
            // Legacy form: [{"contentType": "text/css", "pathExtensions": ["css"]}].
            for (offset, element) in array.enumerated() {
                let path = "\(key)[\(offset)]"
                let entry = try dictionary(element, path)
                guard let type = entry["contentType"] else { throw fail(path, "needs \"contentType\"") }
                let contentType = try string(type, "\(path).contentType")
                for ext in try strings(entry["pathExtensions"] ?? [Any](), "\(path).pathExtensions") {
                    result[Self.normalized(ext)] = contentType
                }
            }
            return result
        }
        let object = try dictionary(value, key, expectation: "must be an object of extension to type (or the legacy array)")
        for (ext, type) in object {
            let contentType = try string(type, "\(key).\(ext)")
            guard !ext.isEmpty, !contentType.isEmpty else { throw fail("\(key).\(ext)", "must be a non-empty type for a non-empty extension") }
            result[Self.normalized(ext)] = contentType
        }
        return result
    }

    func errorPages(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.ErrorPagesSetting {
        if Self.isBool(value) { return try bool(value, key) ? .generated : .off }
        let object = try dictionary(value, key, expectation: "must be true, false or an object of status code to file")
        var pages: [Int: String] = [:]
        for (code, file) in object {
            guard let status = Int(code), (400...599).contains(status) else {
                throw fail("\(key).\(code)", "is not a status code from 400 to 599")
            }
            let path = try string(file, "\(key).\(code)")
            guard !path.isEmpty else { throw fail("\(key).\(code)", "must not be empty") }
            pages[status] = path
        }
        return .files(pages)
    }

    // MARK: Values

    static func isBool(_ value: Any) -> Bool {
        #if canImport(Darwin)
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        // swift-corelibs-foundation's JSONSerialization yields `Bool` for true/false; an
        // `NSNumber` made from a `Bool` reports objCType "c".
        if value is Bool, !(value is Int), !(value is Double) { return true }
        guard let number = value as? NSNumber else { return false }
        return String(cString: number.objCType) == "c"
        #endif
    }

    func bool(_ value: Any, _ key: String) throws(ConfigFileError) -> Bool {
        guard Self.isBool(value), let number = value as? NSNumber else { throw fail(key, "must be true or false") }
        return number.boolValue
    }

    func string(_ value: Any, _ key: String) throws(ConfigFileError) -> String {
        guard let text = value as? String else { throw fail(key, "must be a string") }
        return text
    }

    func strings(_ value: Any, _ key: String) throws(ConfigFileError) -> [String] {
        guard let array = value as? [Any], let texts = array as? [String] else {
            throw fail(key, "must be an array of strings")
        }
        return texts
    }

    func dictionary(_ value: Any, _ key: String, expectation: String = "must be an object") throws(ConfigFileError) -> [String: Any] {
        guard let object = value as? [String: Any] else { throw fail(key, expectation) }
        return object
    }

    func number(_ value: Any, _ key: String, expectation: String) throws(ConfigFileError) -> Double {
        guard !Self.isBool(value), let number = value as? NSNumber else { throw fail(key, expectation) }
        return number.doubleValue
    }

    func integer(_ value: Any, _ key: String, in range: ClosedRange<Int>) throws(ConfigFileError) -> Int {
        let expectation = "must be an integer from \(range.lowerBound) to \(range.upperBound)"
        let double = try number(value, key, expectation: expectation)
        guard let integer = Int(exactly: double), range.contains(integer) else { throw fail(key, expectation) }
        return integer
    }

    /// Seconds as a number; `null` (and `0`, when `zeroMeansOff`) turns the limit off.
    func seconds(_ value: Any, _ key: String, zeroMeansOff: Bool = true) throws(ConfigFileError) -> Duration? {
        if value is NSNull { return nil }
        let expectation = zeroMeansOff
            ? "must be a number of seconds (0 or null turns it off)"
            : "must be a number of seconds, 0 or more (null waits indefinitely)"
        let seconds = try number(value, key, expectation: expectation)
        guard seconds.isFinite, seconds >= 0, seconds <= 86_400 * 365 else { throw fail(key, expectation) }
        if seconds == 0, zeroMeansOff { return nil }
        return .milliseconds(max(Int64((seconds * 1000).rounded()), seconds > 0 ? 1 : 0))
    }

    static func normalized(_ ext: String) -> String {
        (ext.hasPrefix(".") ? String(ext.dropFirst()) : ext).lowercased()
    }

    static func json(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]) else {
            return "null"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
