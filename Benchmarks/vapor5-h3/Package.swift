// swift-tools-version:6.4
// Vapor 5 bench app serving HTTP/3 (and HTTPS) for scripts/bench-servers.sh PROTO=h3.
// Same as Benchmarks/vapor5 plus Vapor's UnstableHTTP3 trait. Not part of the PhotonHTTP package.
import PackageDescription

let package = Package(
    name: "vapor5-h3-bench",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", exact: "5.0.0-beta.5",
                 traits: [.defaults, "UnstableHTTP3"]),
    ],
    targets: [
        .executableTarget(name: "VaporBench", dependencies: [.product(name: "Vapor", package: "vapor")]),
    ]
)
