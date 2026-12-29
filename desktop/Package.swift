// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NocaDiveDesktop",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "NocaDiveCore", targets: ["NocaDiveCore"]),
        .executable(name: "NocaDive", targets: ["NocaDive"])
    ],
    targets: [
        .target(
            name: "NocaDiveCore",
            path: "Sources/NocaDiveCore",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "NocaDive",
            dependencies: ["NocaDiveCore"],
            path: "Sources/NocaDive"
        ),
        .testTarget(
            name: "NocaDiveCoreTests",
            dependencies: ["NocaDiveCore"],
            path: "Tests/NocaDiveCoreTests"
        )
    ]
)
