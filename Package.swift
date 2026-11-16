// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "apple-fm-acp",
    // The agent needs the on-device model, so it targets this Mac's OS. No dependencies: nothing is downloaded.
    platforms: [.macOS("27.0")],
    targets: [
        // Protocol framing and the confined read-only file operations. No model, so it is testable anywhere.
        .target(name: "ACPCore"),
        .executableTarget(name: "apple-fm-acp", dependencies: ["ACPCore"]),
        .testTarget(name: "ACPCoreTests", dependencies: ["ACPCore"])
    ]
)
