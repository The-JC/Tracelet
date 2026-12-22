// swift-tools-version:5.9
import Foundation
import PackageDescription

// The Rust core is not committed. A locally built copy wins; otherwise (a git
// dependency, CI) the release binary this branch is based on is downloaded.
let localCore = "sdk/rust-core/out/TraceletCore.xcframework"
let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let traceletCore: Target = FileManager.default.fileExists(
    atPath: packageRoot.appendingPathComponent("\(localCore)/Info.plist").path
)
    ? .binaryTarget(name: "TraceletCore", path: localCore)
    : .binaryTarget(
        name: "TraceletCore",
        url: "https://github.com/Ikolvi/Tracelet/releases/download/tracelet_ios-v3.8.10/TraceletCore.xcframework.zip",
        checksum: "a7a0908951cc8a274782d7b47ee6f3bcd74c6a0573435d323c711fc58dd665fc"
    )

let package = Package(
    name: "TraceletSDK",
    platforms: [
        .iOS(.v14)
    ],
    products: [
        .library(
            name: "TraceletSDK",
            targets: ["TraceletSDK"]
        ),
    ],
    targets: [
        .target(
            name: "TraceletSDK",
            dependencies: ["TraceletCore"],
            path: "sdk/ios/Sources/TraceletSDK",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        traceletCore,
        .testTarget(
            name: "TraceletSDKTests",
            dependencies: ["TraceletSDK"],
            path: "sdk/ios/Tests/TraceletSDKTests"
        ),
    ]
)
