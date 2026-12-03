// swift-tools-version:6.0
// Vapor 4 bench app for scripts/bench-vapor.sh. Not part of the PhotonHTTP package.
import PackageDescription

let package = Package(
    name: "vapor4-bench",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", exact: "4.122.4"),
    ],
    targets: [
        .executableTarget(name: "VaporBench", dependencies: [.product(name: "Vapor", package: "vapor")]),
    ]
)
