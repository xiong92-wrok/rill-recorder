// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RillRecorder",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "RillRecorder", targets: ["RillRecorder"])
    ],
    targets: [
        .executableTarget(
            name: "RillRecorder",
            path: "Sources/RillRecorder",
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Vision"),
                .linkedFramework("Carbon")
            ]
        )
    ],
    swiftLanguageVersions: [.v5]
)
