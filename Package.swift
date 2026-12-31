// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KaraokeMemo",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "KaraokeDSP", targets: ["KaraokeDSP"]),
        .executable(name: "KaraokeMemo", targets: ["KaraokeMemoApp"])
    ],
    targets: [
        .target(
            name: "KaraokeDSP",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox")
            ]
        ),
        .executableTarget(
            name: "KaraokeMemoApp",
            dependencies: ["KaraokeDSP"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .testTarget(
            name: "KaraokeMemoTests",
            dependencies: ["KaraokeDSP"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
