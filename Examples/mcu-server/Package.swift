// swift-tools-version: 6.2
// MCUServer on the Mac: the server a microcontroller would run, over ordinary sockets.
// See docs/guide/mcu.md.
import PackageDescription

let package = Package(
    name: "MCUSite",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(name: "PhotonHTTP", path: "../.."),
    ],
    targets: [
        .executableTarget(
            name: "MCUSite",
            dependencies: [.product(name: "MCUServer", package: "PhotonHTTP")]),
    ]
)
