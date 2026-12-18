// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SkyHog",
    defaultLocalization: "ru",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "SkyHogCore", targets: ["SkyHogCore"]),
        .executable(name: "SkyHog", targets: ["SkyHog"]),
        .executable(name: "SkyHogSelfTest", targets: ["SkyHogSelfTest"])
    ],
    dependencies: [
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", from: "0.9.0")
    ],
    targets: [
        .target(
            name: "SkyHogCore",
            dependencies: [
                .product(name: "WhisperKit", package: "argmax-oss-swift")
            ],
            path: "Sources/SkyHogCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("IOKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("Security"),
                .linkedFramework("Network"),
                .linkedFramework("Speech"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ServiceManagement"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "SkyHog",
            dependencies: ["SkyHogCore"],
            path: "Sources/SkyHogApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "SkyHogSelfTest",
            dependencies: ["SkyHogCore"],
            path: "Sources/SkyHogSelfTest",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
