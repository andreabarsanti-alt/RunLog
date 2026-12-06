// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "RunLog",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "RunLog",
            path: "Sources/RunLog",
            linkerSettings: [.linkedFramework("WebKit"), .linkedFramework("AppKit")]
        )
    ]
)
