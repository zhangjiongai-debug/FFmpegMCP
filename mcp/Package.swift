// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ffmpeg-mcp",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(
            name: "ffmpeg-mcp",
            path: "Sources/ffmpeg-mcp"
        )
    ]
)
