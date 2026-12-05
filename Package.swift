// swift-tools-version: 6.4
// Target layout follows docs/ROADMAP.md §5.1. Every target is pre-declared so that
// milestone work can proceed in parallel without editing this file.

import PackageDescription

let modernSwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("ExistentialAny"),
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
    // Portable core: no async, Foundation or libc, so it also builds for Embedded Swift
    // (scripts/check-embedded.sh). HTTPCore and HTTP1 re-export it.
    Library("HTTPWire"),
    Library("HTTP1Wire", dependencies: ["HTTPWire"]),
    Library("MCUServer", dependencies: ["HTTPWire", "HTTP1Wire"]),
    Library("HTTPCore", dependencies: ["HTTPWire"]),
    Library("HTTP1", dependencies: ["HTTPCore", "HTTP1Wire"], testDependencies: ["HTTPTestSupport"]),
    Library("HTTPServer", dependencies: ["HTTPCore", "HTTP1"]),
    Library("NetworkTransport", dependencies: ["HTTPCore", "CLinuxSystem", "COpenSSL", "CNGTCP2"], testDependencies: ["HTTPTestSupport"]),
    // Header compression shared by HPACK and QPACK
    Library("HeaderCompression"),
    Library("HPACK", dependencies: ["HeaderCompression", "HTTPCore"]),
    Library("QPACK", dependencies: ["HeaderCompression", "HTTPCore"]),
    // Optional protocols
    Library("HTTP2", dependencies: ["HPACK", "HTTPCore"], testDependencies: ["HTTPTestSupport", "HTTPServer", "HTTP1", "NetworkTransport", "WebSockets", "Proxy"]),
    Library("HTTP3", dependencies: ["QPACK", "HTTPCore"], testDependencies: ["HTTPTestSupport", "NetworkTransport", "WebSockets", "Proxy", "HTTPServer", "HTTP1"]),
    Library("WebSockets", dependencies: ["HTTPCore", "Compression"], testDependencies: ["HTTPTestSupport", "HTTP1", "HTTPServer", "NetworkTransport"]),
    // Optional components
    Library("StaticFiles", dependencies: ["HTTPCore", "Compression"], testDependencies: ["HTTP1"]),
    Library("Compression", dependencies: ["HTTPCore", "CZlib"], testDependencies: ["HTTP1", "HTTPServer", "HTTPTestSupport", "NetworkTransport", "StaticFiles"]),
    Library("VirtualHosts", dependencies: ["HTTPCore"], testDependencies: ["StaticFiles", "Router", "Auth", "AccessLog", "Compression", "WebSockets", "HTTPServer", "HTTP1", "NetworkTransport"]),
    Library("Auth", dependencies: ["HTTPCore"], testDependencies: ["Router"]),
    Library("AccessLog", dependencies: ["HTTPCore"], testDependencies: ["HTTP1", "HTTPServer", "HTTPTestSupport"]),
    Library("Router", dependencies: ["HTTPCore"]),
    Library("Proxy", dependencies: ["HTTPCore", "HTTP1", "NetworkTransport"], testDependencies: ["HTTPTestSupport", "WebSockets", "HTTPServer"]),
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
    names.map { name -> Target.Dependency in
        // System-library shims that only exist off Apple platforms (M19, #0154).
        // TLS on Linux over the system OpenSSL (#0159); the trait lets static (musl) builds,
        // which have no libssl, leave it out.
        // QUIC for HTTP/3 on Linux: vendored ngtcp2 over OpenSSL 3.5 (#0162), same condition.
        if name == "COpenSSL" || name == "CNGTCP2" { return .target(name: name, condition: .when(platforms: [.linux], traits: ["OpenSSL"])) }
        if linuxOnlyTargets.contains(name) { return .target(name: name, condition: .when(platforms: [.linux])) }
        return .target(name: name)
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
        swiftSettings: library.swiftSettings))
}

targets += [
    // zlib on Linux (Apple SDKs ship a `zlib` module); apt zlib1g-dev, bundled in the static SDK.
    .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
    // epoll, eventfd and sendfile headers on Linux (the Glibc module does not export them).
    .systemLibrary(name: "CLinuxSystem", path: "Sources/CLinuxSystem"),
    // OpenSSL 3 on Linux (#0159): apt libssl-dev. Not a package dependency.
    .systemLibrary(name: "COpenSSL", path: "Sources/COpenSSL", pkgConfig: "openssl",
                   providers: [.apt(["libssl-dev"])]),
    // ngtcp2 (MIT), vendored unchanged by scripts/linux/vendor-ngtcp2.sh; its wrappers compile
    // it only on Linux with OpenSSL 3.5 headers (#0162). Not a package dependency.
    .target(
        name: "CNGTCP2",
        dependencies: [.target(name: "COpenSSL", condition: .when(platforms: [.linux], traits: ["OpenSSL"]))],
        path: "Sources/CNGTCP2",
        exclude: ["vendor", "LICENSE", "VERSION"],
        sources: ["wrappers"],
        publicHeadersPath: "include",
        cSettings: [.headerSearchPath("vendor/lib"), .headerSearchPath("vendor/crypto"), .headerSearchPath("wrappers")]),
    .executableTarget(
        name: "Photon",
        dependencies: ["ConfigFile", "HTTPCore", "HTTP1", "HTTPServer", "NetworkTransport"] + acmeDependency + [
                       .target(name: "HTTP2", condition: .when(traits: ["HTTP2"])), .target(name: "HTTP3", condition: .when(traits: ["HTTP3"]))],
        swiftSettings: modernSwiftSettings),
    .testTarget(
        name: "IntegrationTests",
        dependencies: ["HTTPCore", "HTTP1", "HTTPServer", "NetworkTransport", "HTTPTestSupport", "HTTP3"],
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
        dependencies: ["SWSBench"],
        swiftSettings: modernSwiftSettings),
]
#endif

let package = Package(
    name: "PhotonHTTP",
    platforms: [.macOS(.v15)],
    products: products,
    traits: [
        .trait(name: "HTTP2", description: "Include HTTP/2 (HPACK, HTTP2) in the server executable."),
        .trait(name: "HTTP3", description: "Include HTTP/3 (QPACK, HTTP3) in the server executable."),
        .trait(name: "OpenSSL", description: "TLS on Linux over the system OpenSSL (libssl-dev); off for static musl builds."),
        .default(enabledTraits: ["HTTP2", "HTTP3", "OpenSSL"]),
    ],
    dependencies: [],
    targets: targets,
    swiftLanguageModes: [.v6]
)
