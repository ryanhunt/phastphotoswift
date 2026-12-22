// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhastPhoto",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        // Wire formats only: "IS" packets, ESC/I-2 tokens and commands, scan settings, JPEG fix-up.
        .library(name: "PhastPhotoProtocol", targets: ["PhastPhotoProtocol"]),
        // Network scanning without USB drivers or IOKit.
        .library(name: "PhastPhotoWiFi", targets: ["PhastPhotoWiFi"]),
        // Full client with automatic transport selection and USB.
        .library(name: "PhastPhotoScanner", targets: ["PhastPhotoScanner"]),
        // Image processing for scanned prints: crop, blank backs, and more (no scanner needed).
        .library(name: "PhastPhotoImaging", targets: ["PhastPhotoImaging"]),
        // Apple Vision analysis: back-of-print text, orientation, eyes.
        .library(name: "PhastPhotoVision", targets: ["PhastPhotoVision"]),
        // The per-print pipeline: back text, crop, blank backs, duplicates, enhanced copy, rotation, metadata.
        .library(name: "PhastPhotoPipeline", targets: ["PhastPhotoPipeline"]),
        // For an app's tests, not the app: an in-memory FF-680W that keeps the reply rules learned on hardware, so
        // sessions, scans, stops and the watch run without a scanner.
        .library(name: "PhastPhotoTesting", targets: ["PhastPhotoTesting"]),
        // Developer CLI for checking the library against a real scanner (macOS).
        .executable(name: "phastphoto", targets: ["phastphoto"]),
    ],
    targets: [
        .target(name: "PhastPhotoProtocol"),
        // C client for the iPadOS USB driver extension (Drivers/PhastPhotoUSBDriver); IOKit has no Swift module on iOS.
        .target(name: "CPhastPhotoDriverKit", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        // macOS only: IOKit's IOUSBLib plug-in, the USB route the App Sandbox allows. COM-style C, so a thin C layer calls it.
        .target(name: "CPhastPhotoIOUSBLib",
                linkerSettings: [.linkedFramework("IOKit", .when(platforms: [.macOS])), .linkedFramework("CoreFoundation")]),
        .target(name: "PhastPhotoWiFi", dependencies: ["PhastPhotoProtocol"]),
        .target(name: "PhastPhotoScanner",
                dependencies: ["PhastPhotoWiFi", "PhastPhotoProtocol", "CPhastPhotoDriverKit",
                               .target(name: "CPhastPhotoIOUSBLib", condition: .when(platforms: [.macOS]))],
                resources: [
                    .copy("Resources/epson-ff680w-off.png"), .copy("Resources/epson-ff680w-ready.png"),
                    .copy("Resources/epson-ff640-off.png"), .copy("Resources/epson-ff640-ready.png"),
                ]),
        .target(name: "PhastPhotoImaging"),
        .target(name: "PhastPhotoVision", dependencies: ["PhastPhotoImaging"]),
        .target(name: "PhastPhotoPipeline",
                dependencies: ["PhastPhotoProtocol", "PhastPhotoScanner", "PhastPhotoImaging", "PhastPhotoVision"]),
        .executableTarget(name: "phastphoto",
                          dependencies: ["PhastPhotoScanner", "PhastPhotoPipeline", "PhastPhotoImaging", "PhastPhotoVision"]),
        .testTarget(name: "PhastPhotoProtocolTests", dependencies: ["PhastPhotoProtocol"]),
        .target(name: "PhastPhotoTesting", dependencies: ["PhastPhotoProtocol", "PhastPhotoScanner"]),
        .testTarget(name: "PhastPhotoScannerTests", dependencies: ["PhastPhotoWiFi", "PhastPhotoScanner", "PhastPhotoProtocol", "PhastPhotoTesting"]),
        .testTarget(name: "PhastPhotoTestingTests", dependencies: ["PhastPhotoTesting", "PhastPhotoScanner", "PhastPhotoProtocol"]),
        .testTarget(name: "PhastPhotoImagingTests", dependencies: ["PhastPhotoImaging"]),
        .testTarget(name: "PhastPhotoVisionTests", dependencies: ["PhastPhotoVision", "PhastPhotoImaging"]),
        .testTarget(name: "phastphotoTests", dependencies: ["phastphoto"]),
        .testTarget(name: "PhastPhotoPipelineTests",
                    dependencies: ["PhastPhotoPipeline", "PhastPhotoProtocol", "PhastPhotoScanner", "PhastPhotoImaging",
                                   "PhastPhotoVision"]),
    ]
)

#if os(Windows)
// Reuse the portable session and scan loop without Apple's transport frameworks.
if let scanner = package.targets.first(where: { $0.name == "PhastPhotoScanner" }) {
    scanner.dependencies = ["PhastPhotoWiFi", "PhastPhotoProtocol"]
    scanner.exclude = ["DriverKitPipes.swift", "IOUSBLibPipes.swift", "TransportChoice.swift", "USBTransport.swift"]
}
if let wifi = package.targets.first(where: { $0.name == "PhastPhotoWiFi" }) {
    wifi.exclude = ["NetworkTransport.swift", "WiFiScanButton.swift", "WiFiStartRegistration.swift",
                    "ScannerDiscovery.swift", "ScannerHealthReader.swift", "SubnetProbe.swift",
                    "ScannerWatch.swift", "PrintAssembler.swift", "RawSpool.swift"]
}
package.targets += [
    .target(name: "CStartSockets", path: "Tools/CStartSockets", linkerSettings: [.linkedLibrary("Ws2_32")]),
    .executableTarget(name: "WindowsStart", dependencies: ["PhastPhotoProtocol", "PhastPhotoScanner", "CStartSockets"],
                      path: "Tools/WindowsStart", exclude: ["README.md"])
]
#endif
