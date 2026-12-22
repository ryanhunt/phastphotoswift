// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SandboxProbe",
    platforms: [.macOS(.v13)],
    dependencies: [.package(name: "PhastPhoto", path: "../..")],
    targets: [
        // IOKit's IOUSBLib plug-in is COM-style C, so a thin C layer calls it.
        .target(name: "CIOUSBLib", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .executableTarget(name: "SandboxProbe", dependencies: [
            "CIOUSBLib",
            .product(name: "PhastPhotoProtocol", package: "PhastPhoto"),
            .product(name: "PhastPhotoScanner", package: "PhastPhoto"),
            .product(name: "PhastPhotoTesting", package: "PhastPhoto"),
        ]),
        .testTarget(name: "SandboxProbeTests", dependencies: [
            "SandboxProbe", "CIOUSBLib", .product(name: "PhastPhotoProtocol", package: "PhastPhoto"),
        ]),
    ]
)
