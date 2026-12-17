// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DiskLens",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "DiskLens", targets: ["DiskLens"]),
    ],
    targets: [
        .target(name: "DiskLensCore"),
        .executableTarget(name: "DiskLens", dependencies: ["DiskLensCore"]),
        .testTarget(name: "DiskLensTests", dependencies: ["DiskLensCore"]),
    ],
    swiftLanguageModes: [.v5]
)
