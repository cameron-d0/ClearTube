// swift-tools-version:5.9
// Compile check of the WHOLE app (screens included) against macOS SwiftUI, using
// the Command Line Tools, while Xcode's licence is not yet accepted. From
// this folder run:
//   DEVELOPER_DIR=/Library/Developer/CommandLineTools swift build
// tvOS-only bits are swapped for stand-ins by MacShims.swift / SystemPlayer.swift.
import PackageDescription

let package = Package(
    name: "ClearTubeMacCheck",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "Packages/YouTubeKit")],
    targets: [
        .executableTarget(
            name: "ClearTubeMacCheck",
            dependencies: [.product(name: "YouTubeKit", package: "YouTubeKit")],
            path: "ClearTube"),
    ]
)
