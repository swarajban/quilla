// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuillaCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    targets: [
        .target(name: "QuillaCore", path: "Core"),
        .testTarget(name: "QuillaCoreTests", dependencies: ["QuillaCore"], path: "Tests")
    ]
)
