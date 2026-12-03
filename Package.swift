// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "CodexSessionBar",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "CodexSessionBar",
            path: "Sources/CodexSessionBar"
        ),
    ]
)
