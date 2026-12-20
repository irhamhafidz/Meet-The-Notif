// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "DynamicPop",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DynamicPop",
            path: "Sources/DynamicPop"
        )
    ]
)
