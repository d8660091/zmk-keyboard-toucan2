// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ToucanTrackpad",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "ToucanTrackpad", targets: ["ToucanTrackpad"])
    ],
    targets: [
        .target(
            name: "CIOKitBridge",
            path: "Sources/CIOKitBridge",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "ToucanTrackpad",
            dependencies: ["CIOKitBridge"],
            path: "Sources/ToucanTrackpad",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .testTarget(
            name: "ToucanTrackpadTests",
            dependencies: ["ToucanTrackpad"],
            path: "Tests/ToucanTrackpadTests"
        )
    ]
)
