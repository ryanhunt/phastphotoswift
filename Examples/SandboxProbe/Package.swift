// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SandboxProbe",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "PhastPhoto", path: "../..")],
    targets: [
        .executableTarget(name: "SandboxProbe", dependencies: [
            .product(name: "PhastPhotoProtocol", package: "PhastPhoto"),
            .product(name: "PhastPhotoScanner", package: "PhastPhoto"),
            .product(name: "PhastPhotoTesting", package: "PhastPhoto"),
        ]),
        .testTarget(name: "SandboxProbeTests", dependencies: ["SandboxProbe"]),
    ]
)
