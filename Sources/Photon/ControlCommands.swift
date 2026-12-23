import ConfigFile
import Foundation
import HTTPCore
import NetworkTransport
import Synchronization

/// The status file of this server process (#0143): written once the listeners are bound,
/// after every reload and restart (#0144) and at a clean exit. Only when the settings came from a config file and
/// `statusFile` is not off. A write that fails prints one warning and the server carries on.
final class StatusRecorder: Sendable {
    struct State {
        var status: ServerStatus
        var path: String?
        /// The running settings, for the keys a reload changed.
        var running: ServerSettings
        var warned = false
    }

    let state: Mutex<State>

    init(config: String?, sha256: String?, arguments: [String], settings: ServerSettings) {
        let absolute = config.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        let status = ServerStatus(pid: getpid(), started: Date(), config: absolute, configSHA256: sha256,
                                  arguments: arguments, settings: settings.settingDigests)
        state = Mutex(State(status: status, path: absolute.flatMap { settings.statusFilePath(configPath: $0) },
                            running: settings))
    }

    func running(listening: [String]) {
        update { $0.status.listening = listening }
    }

    func reloaded(trigger: ConfigReloader.Trigger, next: ServerSettings, sha256: String?) {
        update { state in
            let changed = ServerSettings.changes(from: state.running.settingDigests, to: next.settingDigests).changed
            state.running = next
            state.status.settings = next.settingDigests
            state.status.configSHA256 = sha256
            state.status.restartRequired = []
            let summary = changed.isEmpty ? "no key changed" : "changed: \(changed.joined(separator: ", "))"
            state.status.lastReload = .init(time: Date(), trigger: trigger.name, result: .reloaded,
                                            message: "reloaded the configuration (\(summary))", changed: changed)
            // `statusFile` itself reloads: the old file goes, the new one is written.
            let path = state.status.config.flatMap { next.statusFilePath(configPath: $0) }
            if path != state.path, let old = state.path { try? FileManager.default.removeItem(atPath: old) }
            if state.path != nil { state.path = path }
        }
    }

    func rejected(trigger: ConfigReloader.Trigger, next: ServerSettings, restartRequired: [String], message: String) {
        update { state in
            let changed = ServerSettings.changes(from: state.running.settingDigests, to: next.settingDigests).changed
            state.status.restartRequired = restartRequired
            state.status.lastReload = .init(time: Date(), trigger: trigger.name, result: .rejected, message: message,
                                            changed: changed, restartRequired: restartRequired)
        }
    }

    func failed(trigger: ConfigReloader.Trigger, message: String) {
        update { state in
            state.status.lastReload = .init(time: Date(), trigger: trigger.name, result: .failed, message: message,
                                            restartRequired: state.status.restartRequired)
        }
    }

    /// A graceful restart applied `next` (#0144): the listeners, settings and digests are
    /// the new ones and nothing waits for a restart.
    func restarted(next: ServerSettings, sha256: String?, listening: [String]) {
        update { state in
            let changed = ServerSettings.changes(from: state.running.settingDigests, to: next.settingDigests).changed
            state.running = next
            state.status.settings = next.settingDigests
            state.status.configSHA256 = sha256
            state.status.listening = listening
            state.status.restartRequired = []
            let now = Date()
            state.status.restarted = now
            let summary = changed.isEmpty ? "no key changed" : "changed: \(changed.joined(separator: ", "))"
            state.status.lastReload = .init(time: now, trigger: "restart", result: .restarted,
                                            message: "restarted (\(summary)); listening \(listening.joined(separator: ", "))",
                                            changed: changed)
            let path = state.status.config.flatMap { next.statusFilePath(configPath: $0) }
            if path != state.path, let old = state.path { try? FileManager.default.removeItem(atPath: old) }
            if state.path != nil { state.path = path }
        }
    }

    /// A graceful restart failed (#0144); the running configuration stays.
    func restartFailed(message: String) {
        update { state in
            state.status.lastReload = .init(time: Date(), trigger: "restart", result: .failed, message: message,
                                            restartRequired: state.status.restartRequired)
        }
    }

    func stopped() {
        update { $0.status.state = .stopped }
    }

    /// The ACME certificate changed state (#0152). Written only when it differs.
    func certificate(_ certificate: ServerStatus.Certificate?) {
        let changed = state.withLock { $0.status.certificate != certificate }
        if changed { update { $0.status.certificate = certificate } }
    }

    /// A `photon cert renew` request was answered (#0152).
    func certificateRequest(_ request: ServerStatus.CertificateRequest) {
        update { state in
            state.status.lastCertificateRequest = request
            state.status.certificateRequests = (state.status.certificateRequests ?? 0) + 1
        }
    }

    /// Where `photon cert renew` leaves its request before it sends SIGUSR1: `cert-renew`
    /// next to the status file.
    static func renewalRequestPath(statusPath: String) -> String {
        URL(fileURLWithPath: statusPath).deletingLastPathComponent().appending(path: "cert-renew").path
    }

    /// The pending `cert renew` request: true for `--force`. Reads and removes the file.
    func takeRenewalRequest() -> Bool {
        guard let path = state.withLock({ $0.path }) else { return false }
        let requestPath = Self.renewalRequestPath(statusPath: path)
        defer { unlink(requestPath) }
        guard let data = FileManager.default.contents(atPath: requestPath) else { return false }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "force"
    }

    /// Applies `change` and writes the file, under the lock so writes keep their order. Low
    /// rate (startup, reloads, exit) and off the request path.
    private func update(_ change: (inout State) -> Void) {
        state.withLock { state in
            let reload = state.status.lastReload
            change(&state)
            if state.status.lastReload != reload { state.status.reloads += 1 }
            state.status.updated = Date()
            guard let path = state.path else { return }
            do {
                try state.status.write(to: path)
            } catch {
                if !state.warned {
                    printError("\(ServerMain.name): warning: cannot write the status file \(path): \(error)")
                    state.warned = true
                }
            }
        }
    }
}

/// `photon check | reload | status | restart` (#0143). They talk to a running server
/// through signals and its status file only: there is no control socket, so nothing new is
/// reachable over the network.
enum ControlCommand: String {
    case check
    case reload
    case status
    /// Graceful restart in process (#0144). Named by `check` and `reload` when a restart is
    /// needed.
    case restart
    /// `cert status` and `cert renew [--force]`: the `tls.acme` certificate (#0152).
    case cert

    static let usage = """
        usage: photon check   [--config FILE] [--root DIR] [--host HOST] [--port PORT]
               photon reload  [--config FILE] [--root DIR] [--host HOST] [--port PORT] [--timeout SECONDS]
               photon status  [--config FILE] [--json]
               photon restart [--config FILE] [--root DIR] [--host HOST] [--port PORT] [--timeout SECONDS]
               photon cert status [--config FILE] [--json]
               photon cert renew  [--force] [--config FILE] [--timeout SECONDS]

          check    validate the config (it is loaded and built as a reload would, the TLS identity
                   in memory only) and, when a server runs with it, say which keys would change
                   and whether a reload applies them or a restart is needed
          reload   check, then send SIGHUP to the running server and print the outcome it
                   records in its status file
          status   print the running server's status file
          restart  check, then send SIGUSR2: the running server reads the whole config, binds
                   new listeners beside the old ones (same ports, no gap), starts accepting on
                   them, then drains the old ones for up to drainTimeout. Applies the keys a
                   reload rejects. Prints the outcome; on failure the old listeners keep serving
          cert status  the "tls.acme" certificate: names, issuer, expiry, next renewal, last error
          cert renew   ask the running server to renew the certificate if a renewal is due (with
                       --force: now, unless the CA's rate limit is in effect), wait for the
                       outcome (default timeout 120 s) and print it. Mind the CA's rate limits

        The running server is found through its status file: "statusFile" in the config
        (default run/status.json next to it). Without --root/--host/--port, check and reload use
        the overrides the running server was started with.

        Exit status: 0 success; 1 invalid config, no running server, reload or restart failed or
        timed out; 2 usage error; 3 a restart is required (the reload was or would be rejected).
        A new binary needs a new process: `launchctl kickstart -k gui/<uid>/LABEL`.
        """

    /// Exit status when a restart is required.
    static let restartRequiredStatus: Int32 = 3

    /// The command that applies restart-only keys (#0144).
    static let restartCommand = "photon restart"

    /// `port, tls.port changed and need a restart: run `photon restart``
    static func restartMessage(_ keys: [String]) -> String {
        let verb = keys.count == 1 ? "needs" : "need"
        return "\(keys.joined(separator: ", ")) changed and \(verb) a restart; run `\(restartCommand)` to apply them"
    }

    func run(_ arguments: [String], environment: [String: String]) async -> Int32 {
        var arguments = arguments
        var json = false
        var timeout = 10.0
        var subcommand: String?
        var force = false
        do {
            if self == .cert {
                guard let first = arguments.first, !first.hasPrefix("-") else {
                    if arguments.contains("--help") || arguments.contains("-h") {
                        print(Self.usage)
                        return 0
                    }
                    throw ServerMain.UsageError(description: "cert needs \"status\" or \"renew\"")
                }
                guard first == "status" || first == "renew" else {
                    throw ServerMain.UsageError(description: "unknown cert command '\(first)' (use \"status\" or \"renew\")")
                }
                subcommand = first
                arguments.removeFirst()
                timeout = 120
                if first == "renew", let index = arguments.firstIndex(of: "--force") {
                    force = true
                    arguments.remove(at: index)
                }
            }
            if self == .status || subcommand == "status", let index = arguments.firstIndex(of: "--json") {
                json = true
                arguments.remove(at: index)
            }
            if self == .reload || self == .restart || subcommand == "renew",
               let index = arguments.firstIndex(where: { $0 == "--timeout" || $0.hasPrefix("--timeout=") }) {
                let argument = arguments.remove(at: index)
                let text: String
                if let equals = argument.firstIndex(of: "=") {
                    text = String(argument[argument.index(after: equals)...])
                } else {
                    guard index < arguments.count else { throw ServerMain.UsageError(description: "missing value for --timeout") }
                    text = arguments.remove(at: index)
                }
                guard let seconds = Double(text), seconds > 0, seconds <= 3600 else {
                    throw ServerMain.UsageError(description: "invalid timeout '\(text)'")
                }
                timeout = seconds
            }
            let options = try ServerMain.parse(arguments)
            if options.help {
                print(Self.usage)
                return 0
            }
            switch self {
            case .check: return check(options, environment: environment).exitStatus
            case .reload: return await reload(options, environment: environment, timeout: .milliseconds(Int64(timeout * 1000)))
            case .status: return status(options, environment: environment, json: json)
            case .restart: return await restart(options, environment: environment, timeout: .milliseconds(Int64(timeout * 1000)))
            case .cert:
                if subcommand == "renew" {
                    return await renewCertificate(options, environment: environment, force: force,
                                                  timeout: .milliseconds(Int64(timeout * 1000)))
                }
                return certificateStatus(options, environment: environment, json: json)
            }
        } catch {
            printError("\(ServerMain.name) \(rawValue)\(subcommand.map { " \($0)" } ?? ""): \(error)\n\n\(Self.usage)")
            return 2
        }
    }

    // MARK: the status file

    /// #0270: the status file names a process of another user.
    static func foreignProcessMessage(_ pid: Int32, _ path: String) -> String {
        "not signalling pid \(pid): it does not belong to the owner of the status file \(path)"
    }

    /// #0264: the file is the server's user's, mode 0600.
    static func unreadableMessage(_ path: String) -> String {
        "no permission to read the status file \(path); run this as the server's user or with sudo"
    }

    /// Why there is no status to show.
    static func missingStatusMessage(_ path: String) -> String {
        if ServerStatus.isUnreadable(at: path) { return unreadableMessage(path) }
        return "no status file at \(path); is the server running with this config?"
    }

    // MARK: check

    /// What `check` found.
    struct CheckResult {
        var exitStatus: Int32
        /// The running server's status, when one runs with this config.
        var running: ServerStatus?
        var statusPath: String?
    }

    func check(_ options: ServerMain.Options, environment: [String: String]) -> CheckResult {
        let name = "\(ServerMain.name) \(rawValue)"
        guard let path = ServerMain.configPath(options, environment: environment) else {
            printError("\(name): no config file (use --config FILE, or run where http-config.json is)")
            return CheckResult(exitStatus: 1)
        }
        let absolute = URL(fileURLWithPath: path).standardizedFileURL.path
        // The running server, through the status file the file names (or the default place
        // when the file does not even parse).
        let statusPath = ServerSettings.statusFilePath(forConfig: path)
        let status = statusPath.flatMap(ServerStatus.read(from:))
        let running = status.flatMap { $0.isRunning && $0.config == absolute ? $0 : nil }
        // Without overrides on this command line, use the running server's.
        var effective = options
        if let running, options.root == nil, options.host == nil, options.port == nil,
           let started = try? ServerMain.parse(running.arguments) {
            effective.root = started.root
            effective.host = started.host
            effective.port = started.port
        }

        let settings: ServerSettings
        let sha256: String?
        do {
            (settings, sha256) = try ServerMain.loadSettings(effective, environment: environment)
            try settings.validate()
            _ = try settings.makeHandler(environment: environment)
            _ = try ServerMain.loadIdentity(settings, environment: environment)
            try Self.checkACME(settings, environment: environment)
            do {
                try settings.serverConfiguration.validate()
            } catch {
                throw ConfigFileError("\(error)")
            }
            _ = try ServerProtocols.make(settings)
        } catch {
            print("\(absolute): invalid: \(error)")
            return CheckResult(exitStatus: 1, running: running, statusPath: statusPath)
        }
        print("\(absolute): valid")
        if settings.tls?.acme != nil, let acme = settings.tls?.acme {
            let directory = acme.directoryURL.description
            print("acme: certificate for \(settings.acmeNames.joined(separator: ", ")) from \(directory)"
                  + (acme.directory == "letsencrypt" ? " (Let's Encrypt production: try \"letsencrypt-staging\" first)" : ""))
        }
        if running == nil, let statusPath, ServerStatus.isUnreadable(at: statusPath) {
            print("cannot tell whether a server runs with this config: \(Self.unreadableMessage(statusPath))")
            return CheckResult(exitStatus: 0, statusPath: statusPath)
        }
        guard let running else {
            print("no running server for this config (status file \(statusPath ?? "off"))")
            return CheckResult(exitStatus: 0, statusPath: statusPath)
        }
        print("running: pid \(running.pid), listening \(running.listening.joined(separator: ", "))")
        let (changed, restart) = ServerSettings.changes(from: running.settings, to: settings.settingDigests)
        if sha256 == running.configSHA256 {
            print("the file is the one the server loaded (sha256 \(sha256?.prefix(12) ?? "?"))")
        }
        if !restart.isEmpty {
            print("needs a restart: \(Self.restartMessage(restart))")
            let hot = changed.filter { !restart.contains($0) }
            if !hot.isEmpty { print("also changed (would reload): \(hot.joined(separator: ", "))") }
            return CheckResult(exitStatus: Self.restartRequiredStatus, running: running, statusPath: statusPath)
        }
        if changed.isEmpty {
            print("no setting changes; a reload rereads the files the config names (TLS identity, credential files, error pages)")
        } else {
            print("can hot-reload: \(changed.joined(separator: ", ")) changed")
        }
        return CheckResult(exitStatus: 0, running: running, statusPath: statusPath)
    }

    // MARK: reload

    func reload(_ options: ServerMain.Options, environment: [String: String], timeout: Duration) async -> Int32 {
        let name = "\(ServerMain.name) reload"
        let result = check(options, environment: environment)
        guard result.exitStatus == 0 else {
            if result.exitStatus == Self.restartRequiredStatus {
                printError("\(name): not reloading: the server would reject this config; run `\(Self.restartCommand)`")
            }
            return result.exitStatus
        }
        guard let running = result.running, let statusPath = result.statusPath else {
            if let statusPath = result.statusPath, ServerStatus.isUnreadable(at: statusPath) {
                printError("\(name): \(Self.unreadableMessage(statusPath))")
            } else {
                printError("\(name): no running server to reload")
            }
            return 1
        }
        guard running.ownsProcess(statusPath: statusPath) else {
            printError("\(name): \(Self.foreignProcessMessage(running.pid, statusPath))")
            return 1
        }
        guard kill(running.pid, SIGHUP) == 0 else {
            printError("\(name): cannot signal pid \(running.pid): \(String(cString: strerror(errno)))")
            return 1
        }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if let status = ServerStatus.read(from: statusPath), status.reloads > running.reloads,
               let last = status.lastReload {
                switch last.result {
                case .reloaded:
                    print("reloaded: \(last.message)")
                    return 0
                case .failed:
                    print("reload failed, the running configuration stays: \(last.message)")
                    return 1
                case .rejected:
                    print("reload rejected, the running configuration stays: \(last.message)")
                    return Self.restartRequiredStatus
                case .restarted:
                    // A restart landed first (#0144): it applied the whole file.
                    print("restarted meanwhile: \(last.message)")
                    return 0
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        printError("\(name): no result in the status file \(statusPath) after \(timeout)")
        return 1
    }

    // MARK: status

    func status(_ options: ServerMain.Options, environment: [String: String], json: Bool) -> Int32 {
        let name = "\(ServerMain.name) status"
        guard let path = ServerMain.configPath(options, environment: environment) else {
            printError("\(name): no config file (use --config FILE, or run where http-config.json is)")
            return 1
        }
        guard let statusPath = ServerSettings.statusFilePath(forConfig: path) else {
            printError("\(name): \"statusFile\" is off in \(path)")
            return 1
        }
        guard let data = FileManager.default.contents(atPath: statusPath), let status = ServerStatus.read(from: statusPath) else {
            printError("\(name): \(Self.missingStatusMessage(statusPath))")
            return 1
        }
        if json {
            FileHandle.standardOutput.write(data)
            return status.isRunning ? 0 : 1
        }
        let time = Date.ISO8601FormatStyle()
        let state = status.isRunning ? "running" : (status.state == .running ? "not running (stale status file)" : "stopped")
        print("state: \(state), pid \(status.pid), started \(status.started.formatted(time))")
        if !status.listening.isEmpty { print("listening: \(status.listening.joined(separator: ", "))") }
        print("config: \(status.config ?? "(none)") sha256 \(status.configSHA256 ?? "?")")
        if let last = status.lastReload {
            print("last reload: \(last.time.formatted(time)) (\(last.trigger)) \(last.result.rawValue): \(last.message)")
        } else {
            print("last reload: none")
        }
        print("reloads: \(status.reloads)")
        if let restarted = status.restarted { print("last restart: \(restarted.formatted(time))") }
        if !status.restartRequired.isEmpty {
            print("restart required: \(Self.restartMessage(status.restartRequired))")
        }
        if let certificate = status.certificate { print("certificate: \(certificate.summary)") }
        return status.isRunning ? 0 : 1
    }

    // MARK: cert

    /// `tls.acme` as the server would build it, without touching the state directory or the
    /// network: the names, the EAB key's variable, the CA roots file, and a state directory
    /// path that is a folder if it exists.
    static func checkACME(_ settings: ServerSettings, environment: [String: String]) throws(ConfigFileError) {
        guard let configuration = try settings.acmeConfiguration(environment: environment) else { return }
        _ = try settings.acmeTrustAnchors()
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: configuration.stateDirectory, isDirectory: &isDirectory), !isDirectory.boolValue {
            throw ConfigFileError(key: "tls.acme.stateDirectory",
                                  "\"tls.acme.stateDirectory\": \(configuration.stateDirectory) exists and is not a folder")
        }
    }

    /// The running server's status file for `cert status` / `cert renew`, or an exit status.
    func runningStatus(_ options: ServerMain.Options, environment: [String: String], name: String)
        -> Result<(status: ServerStatus, path: String), ExitStatus> {
        guard let path = ServerMain.configPath(options, environment: environment) else {
            printError("\(name): no config file (use --config FILE, or run where http-config.json is)")
            return .failure(ExitStatus(code: 1))
        }
        guard let statusPath = ServerSettings.statusFilePath(forConfig: path) else {
            printError("\(name): \"statusFile\" is off in \(path), so the server cannot be found")
            return .failure(ExitStatus(code: 1))
        }
        guard let status = ServerStatus.read(from: statusPath) else {
            printError("\(name): \(Self.missingStatusMessage(statusPath))")
            return .failure(ExitStatus(code: 1))
        }
        return .success((status, statusPath))
    }

    struct ExitStatus: Error {
        var code: Int32
    }

    /// `photon cert status`: the certificate as the running server last recorded it.
    func certificateStatus(_ options: ServerMain.Options, environment: [String: String], json: Bool) -> Int32 {
        let name = "\(ServerMain.name) cert status"
        let found: (status: ServerStatus, path: String)
        switch runningStatus(options, environment: environment, name: name) {
        case .success(let value): found = value
        case .failure(let exit): return exit.code
        }
        let status = found.status
        guard let certificate = status.certificate else {
            printError("\(name): the server does not manage a certificate (no \"tls.acme\" in the configuration it runs)")
            return 1
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(certificate) {
                FileHandle.standardOutput.write(data + Data("\n".utf8))
            }
        } else {
            for line in certificate.lines { print(line) }
            if let last = status.lastCertificateRequest {
                print("last renew request: \(last.time.formatted(Date.ISO8601FormatStyle()))\(last.force ? " (--force)" : "") \(last.result.rawValue): \(last.message)")
            }
        }
        guard status.isRunning else {
            printError("\(name): the server is not running (pid \(status.pid)); this is its last record")
            return 1
        }
        return 0
    }

    /// `photon cert renew [--force]`: leaves the request next to the status file, sends
    /// SIGUSR1, and waits for the outcome the server records.
    func renewCertificate(_ options: ServerMain.Options, environment: [String: String], force: Bool,
                          timeout: Duration) async -> Int32 {
        let name = "\(ServerMain.name) cert renew"
        let found: (status: ServerStatus, path: String)
        switch runningStatus(options, environment: environment, name: name) {
        case .success(let value): found = value
        case .failure(let exit): return exit.code
        }
        let running = found.status
        guard running.isRunning else {
            printError("\(name): no running server (the status file \(found.path) names pid \(running.pid))")
            return 1
        }
        guard running.certificate != nil else {
            printError("\(name): the server does not manage a certificate (no \"tls.acme\" in the configuration it runs)")
            return 1
        }
        guard running.ownsProcess(statusPath: found.path) else {
            printError("\(name): \(Self.foreignProcessMessage(running.pid, found.path))")
            return 1
        }
        let requestPath = StatusRecorder.renewalRequestPath(statusPath: found.path)
        do {
            try ServerStatus.replaceFile(at: requestPath, with: Data((force ? "force\n" : "due\n").utf8), mode: 0o644)
        } catch {
            printError("\(name): cannot write \(requestPath): \(error)")
            return 1
        }
        let seen = running.certificateRequests ?? 0
        guard kill(running.pid, SIGUSR1) == 0 else {
            printError("\(name): cannot signal pid \(running.pid): \(String(cString: strerror(errno)))")
            return 1
        }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if let status = ServerStatus.read(from: found.path), (status.certificateRequests ?? 0) > seen,
               let last = status.lastCertificateRequest {
                switch last.result {
                case .renewed:
                    print("renewed: \(last.message)")
                    return 0
                case .notDue:
                    print(last.message)
                    return 0
                case .failed:
                    print("renewal failed, the current certificate stays: \(last.message)")
                    return 1
                }
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        printError("\(name): no result in the status file \(found.path) after \(timeout); the server keeps trying in the background (see `photon cert status`)")
        return 1
    }

    // MARK: restart

    /// `check`, then SIGUSR2 to the running server, then wait for the restart's outcome in the
    /// status file (#0144). A config that needs a restart is what this is for, so `check`'s
    /// exit 3 is no reason to stop; an invalid one is, and nothing is signalled.
    func restart(_ options: ServerMain.Options, environment: [String: String], timeout: Duration) async -> Int32 {
        let name = "\(ServerMain.name) restart"
        let result = check(options, environment: environment)
        guard result.exitStatus == 0 || result.exitStatus == Self.restartRequiredStatus else {
            printError("\(name): not restarting: the config is not valid; the running server is unchanged")
            return result.exitStatus
        }
        guard let running = result.running, let statusPath = result.statusPath else {
            printError("\(name): no running server to restart")
            return 1
        }
        guard running.ownsProcess(statusPath: statusPath) else {
            printError("\(name): \(Self.foreignProcessMessage(running.pid, statusPath))")
            return 1
        }
        guard kill(running.pid, SIGUSR2) == 0 else {
            printError("\(name): cannot signal pid \(running.pid): \(String(cString: strerror(errno)))")
            return 1
        }
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var seen = running.reloads
        while clock.now < deadline {
            if let status = ServerStatus.read(from: statusPath), status.reloads > seen {
                seen = status.reloads
                if let last = status.lastReload, last.trigger == "restart" {
                    if last.result == .restarted {
                        print("restarted: \(last.message)")
                        return 0
                    }
                    print("restart failed, the running server keeps serving: \(last.message)")
                    return 1
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        printError("\(name): no result in the status file \(statusPath) after \(timeout)")
        return 1
    }
}
