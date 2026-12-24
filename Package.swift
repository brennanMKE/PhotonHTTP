// swift-tools-version: 6.4
// Target layout follows docs/ROADMAP.md §5.1. Every target is pre-declared so that
// milestone work can proceed in parallel without editing this file.

import PackageDescription

let modernSwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
]

/// The HTTP/3 request path (#0224): a nonisolated async function runs on its caller's
/// executor instead of hopping to the global one (no executor switch per await).
let requestPathSwiftSettings: [SwiftSetting] = modernSwiftSettings + [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

/// A library target with a matching product and a `<Name>Tests` test target.
struct Library {
    let name: String
    let dependencies: [String]
    let testDependencies: [String]
    let swiftSettings: [SwiftSetting]

    init(
        _ name: String,
        dependencies: [String] = [],
        testDependencies: [String] = [],
        swiftSettings: [SwiftSetting] = modernSwiftSettings
    ) {
        self.name = name
        self.dependencies = dependencies
        self.testDependencies = testDependencies
        self.swiftSettings = swiftSettings
    }
}

var libraries: [Library] = [
    // Mainline
    Library("HTTPCore", swiftSettings: requestPathSwiftSettings),
    Library("HTTP1", dependencies: ["HTTPCore"], testDependencies: ["HTTPTestSupport"]),
    Library("HTTPServer", dependencies: ["HTTPCore", "HTTP1"]),
    Library("NetworkTransport", dependencies: ["HTTPCore", "CLinuxSystem", "COpenSSL", "CNGTCP2"], testDependencies: ["HTTPTestSupport"],
            swiftSettings: requestPathSwiftSettings),
    // Header compression shared by HPACK and QPACK
    Library("HeaderCompression"),
    Library("HPACK", dependencies: ["HeaderCompression", "HTTPCore"]),
    Library("QPACK", dependencies: ["HeaderCompression", "HTTPCore"]),
    // Optional protocols
    Library("HTTP2", dependencies: ["HPACK", "HTTPCore"], testDependencies: ["HTTPTestSupport", "HTTPServer", "HTTP1", "NetworkTransport", "WebSockets", "Proxy"]),
    Library("HTTP3", dependencies: ["QPACK", "HTTPCore"], testDependencies: ["HTTPTestSupport", "NetworkTransport", "WebSockets", "Proxy", "HTTPServer", "HTTP1"],
            swiftSettings: requestPathSwiftSettings),
    Library("WebSockets", dependencies: ["HTTPCore", "Compression", "HTTPClient"], testDependencies: ["HTTPTestSupport", "HTTP1", "HTTPServer", "NetworkTransport", "HTTPClient"]),
    // Optional components
    Library("StaticFiles", dependencies: ["HTTPCore", "Compression"], testDependencies: ["HTTP1"]),
    Library("Compression", dependencies: ["HTTPCore", "CZlib"], testDependencies: ["HTTP1", "HTTPServer", "HTTPTestSupport", "NetworkTransport", "StaticFiles"]),
    Library("VirtualHosts", dependencies: ["HTTPCore"], testDependencies: ["StaticFiles", "Router", "Auth", "AccessLog", "Compression", "WebSockets", "HTTPServer", "HTTP1", "NetworkTransport"]),
    Library("Auth", dependencies: ["HTTPCore"], testDependencies: ["Router"]),
    // Sign-in with an OpenID Connect provider (M22, #0284): CryptoKit and Security on macOS,
    // the system OpenSSL on Linux.
    Library("OpenIDConnect", dependencies: ["HTTPCore", "Auth", "COpenSSL"], testDependencies: ["Auth", "ACME", "HTTPServer", "HTTP1", "HTTP2", "NetworkTransport", "HTTPTestSupport"]),
    Library("AccessLog", dependencies: ["HTTPCore"], testDependencies: ["HTTP1", "HTTPServer", "HTTPTestSupport"]),
    Library("Router", dependencies: ["HTTPCore"]),
    Library("Proxy", dependencies: ["HTTPCore", "HTTP1", "NetworkTransport", "HTTPClient"], testDependencies: ["HTTPTestSupport", "WebSockets", "HTTPServer"]),
    // HTTP/1.1 client over TCP, TLS and Unix sockets (#0179)
    Library("HTTPClient", dependencies: ["HTTPCore", "HTTP1", "NetworkTransport"], testDependencies: ["HTTPTestSupport", "HTTPServer", "Router"]),
    Library("ConfigFile", dependencies: ["HTTPCore", "HTTP1", "HTTPServer", "StaticFiles", "Compression", "VirtualHosts", "Auth", "Proxy", "AccessLog", "ACME"]),
    // Test support
    Library("HTTPTestSupport", dependencies: ["HTTPCore", "HTTP1"]),
]

// ACME (M18): CryptoKit and Security.framework on macOS, the system OpenSSL on Linux (#0165).
// A target dependency takes one condition, so ACME is linked everywhere; without the OpenSSL
// trait (static musl builds) it has no crypto backend and `tls.acme` is refused at startup.
libraries.append(Library("ACME", dependencies: ["HTTPCore", "NetworkTransport", "COpenSSL"], testDependencies: ["HTTPTestSupport"]))
let acmeDependency: [Target.Dependency] = [.target(name: "ACME")]

func dependencies(_ names: [String]) -> [Target.Dependency] {
    names.flatMap { name -> [Target.Dependency] in
        // System-library shims that only exist off Apple platforms (M19, #0154).
        // TLS on Linux over the system OpenSSL (#0159); the trait lets static (musl) builds,
        // which have no libssl, leave it out.
        // QUIC for HTTP/3: vendored ngtcp2 (#0162), always linked but compiled empty unless the
        // HTTP3 trait (Linux, over OpenSSL 3.5) or the NGTCP2 trait (macOS, over Homebrew's
        // OpenSSL, next to Network.framework; #0186) turns it on (see CNGTCP2's cSettings). Its
        // Swift side is gated on the same traits.
        if name == "COpenSSL" { return [.target(name: name, condition: .when(platforms: [.linux], traits: ["OpenSSL"]))] }
        if linuxOnlyTargets.contains(name) { return [.target(name: name, condition: .when(platforms: [.linux]))] }
        return [.target(name: name)]
    }
}

/// Targets wrapping Linux system libraries; Apple platforms use the SDK's own modules.
let linuxOnlyTargets: Set<String> = ["CZlib", "CLinuxSystem"]

var products: [Product] = libraries.map { .library(name: $0.name, targets: [$0.name]) }
products += [
    .executable(name: "photon", targets: ["Photon"]),
]
#if !os(Linux)
products.append(.executable(name: "sws-bench", targets: ["SWSBench"]))
#endif

var targets: [Target] = []
for library in libraries {
    targets.append(.target(
        name: library.name,
        dependencies: dependencies(library.dependencies),
        swiftSettings: library.swiftSettings))
    targets.append(.testTarget(
        name: "\(library.name)Tests",
        dependencies: dependencies([library.name] + library.testDependencies),
        swiftSettings: modernSwiftSettings))
}

targets += [
    // zlib on Linux (Apple SDKs ship a `zlib` module); apt zlib1g-dev, bundled in the static SDK.
    .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
    // epoll, eventfd and sendfile headers on Linux (the Glibc module does not export them).
    .systemLibrary(name: "CLinuxSystem", path: "Sources/CLinuxSystem"),
    // OpenSSL 3 on Linux (#0159): apt libssl-dev. Not a package dependency.
    .systemLibrary(name: "COpenSSL", path: "Sources/COpenSSL", pkgConfig: "openssl",
                   providers: [.apt(["libssl-dev"])]),
    // OpenSSL 3.5+ on macOS for ngtcp2, only with the NGTCP2 trait (#0186): Homebrew openssl@3.
    .systemLibrary(name: "COpenSSLDarwin", path: "Sources/COpenSSLDarwin", pkgConfig: "openssl",
                   providers: [.brew(["openssl@3"])]),
    // ngtcp2 (MIT), vendored unchanged by scripts/linux/vendor-ngtcp2.sh; its wrappers compile
    // it only on Linux with OpenSSL 3.5 headers (#0162). Not a package dependency.
    .target(
        name: "CNGTCP2",
        // A dependency takes one condition, so macOS has its own OpenSSL target (#0186).
        dependencies: [.target(name: "COpenSSL", condition: .when(platforms: [.linux], traits: ["OpenSSL"])),
                       .target(name: "COpenSSLDarwin", condition: .when(platforms: [.macOS], traits: ["NGTCP2"]))],
        path: "Sources/CNGTCP2",
        exclude: ["vendor", "LICENSE", "VERSION"],
        sources: ["wrappers"],
        publicHeadersPath: "include",
        cSettings: [.headerSearchPath("vendor/lib"), .headerSearchPath("vendor/crypto"), .headerSearchPath("wrappers"),
                    .define("PHOTON_NGTCP2_LINUX", .when(platforms: [.linux], traits: ["HTTP3"])),
                    .define("PHOTON_NGTCP2_DARWIN", .when(platforms: [.macOS], traits: ["NGTCP2"]))]),
    .executableTarget(
        name: "Photon",
        dependencies: ["ConfigFile", "HTTPCore", "HTTP1", "HTTPServer", "NetworkTransport"] + acmeDependency + [
                       .target(name: "HTTP2", condition: .when(traits: ["HTTP2"])), .target(name: "HTTP3", condition: .when(traits: ["HTTP3"]))],
        swiftSettings: modernSwiftSettings),
    .testTarget(
        name: "IntegrationTests",
        dependencies: ["HTTPCore", "HTTP1", "HTTPServer", "NetworkTransport", "HTTPTestSupport", "HTTP3", "Router", "WebSockets"],
        swiftSettings: modernSwiftSettings),
]

// sws-bench still uses Network.framework for its load client and NW/QUIC benchmarks; on a
// native Linux build it is left out until it is ported (M19 #0156).
#if !os(Linux)
targets += [
    .executableTarget(
        name: "SWSBench",
        dependencies: ["HTTPCore", "HTTP1", "HTTPServer", "NetworkTransport", "HeaderCompression", "HTTP2", "HTTP3", "QPACK", "HPACK", "StaticFiles", "ConfigFile", "AccessLog", "WebSockets", "Router", "Compression", "VirtualHosts", "Auth", "Proxy"] + acmeDependency,
        path: "Sources/sws-bench",
        swiftSettings: modernSwiftSettings),
    .testTarget(
        name: "SWSBenchTests",
        dependencies: ["SWSBench", "HTTPCore", "HTTP3", "NetworkTransport", "HTTPTestSupport"],
        swiftSettings: modernSwiftSettings),
]
#endif

// `h3load` on Linux (#0227): sws-bench's HTTP/3 load client alone (Sources/H3LoadLinux: a
// main.swift and links to sws-bench's files), until sws-bench is ported (#0156). macOS runs it
// as `sws-bench h3load`.
#if os(Linux)
products.append(.executable(name: "h3load", targets: ["H3Load"]))
targets.append(.executableTarget(
    name: "H3Load",
    dependencies: [.target(name: "CNGTCP2", condition: .when(platforms: [.linux], traits: ["HTTP3"]))],
    path: "Sources/H3LoadLinux",
    swiftSettings: modernSwiftSettings))
#endif

let package = Package(
    name: "PhotonHTTP",
    platforms: [.macOS(.v15)],
    products: products,
    traits: [
        .trait(name: "HTTP2", description: "Include HTTP/2 (HPACK, HTTP2) in the server executable."),
        .trait(name: "HTTP3", description: "Include HTTP/3 (QPACK, HTTP3) in the server executable, and on Linux the vendored ngtcp2 QUIC transport. Disable for HTTP/1.1 and HTTP/2 only: --disable-default-traits --traits HTTP2,OpenSSL."),
        .trait(name: "OpenSSL", description: "TLS on Linux over the system OpenSSL (libssl-dev); off for static musl builds."),
        .trait(name: "NGTCP2", description: "macOS: also offer HTTP/3 on ngtcp2 over OpenSSL 3.5 (Homebrew openssl@3), chosen with \"http3\": {\"engine\": \"ngtcp2\"} (#0186). Off by default; enables HTTP3.",
               enabledTraits: ["HTTP3"]),
        .trait(name: "SharedKqueueLoops", description: "macOS: the BSD socket transport's pre-#0192 threading (#0211): two shared kqueue threads that only resume continuations, and connection tasks on the global pool, accepted by one task per listener. Off by default; an escape hatch if the per-core loops regress a workload."),
        .default(enabledTraits: ["HTTP2", "HTTP3", "OpenSSL"]),
    ],
    dependencies: [],
    targets: targets,
    swiftLanguageModes: [.v6]
)
