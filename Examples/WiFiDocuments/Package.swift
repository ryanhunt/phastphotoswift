// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WiFiDocuments",
    platforms: [.iOS(.v18), .macOS(.v13)],
    // A dynamic product gives the verification script a linked Mach-O to inspect.
    products: [.library(name: "WiFiDocuments", type: .dynamic, targets: ["WiFiDocuments"])],
    dependencies: [.package(name: "PhastPhoto", path: "../..")],
    targets: [
        .target(name: "WiFiDocuments", dependencies: [
            .product(name: "PhastPhotoWiFi", package: "PhastPhoto")
        ])
    ]
)
