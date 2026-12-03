// swift-tools-version:6.4
// Vapor 5 bench app for scripts/bench-vapor.sh. Not part of the PhotonHTTP package.
import PackageDescription

let package = Package(
    name: "vapor5-bench",
    platforms: [.macOS(.v27)],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", exact: "5.0.0-beta.5"),
    ],
    targets: [
        .executableTarget(name: "VaporBench", dependencies: [.product(name: "Vapor", package: "vapor")]),
    ]
)
