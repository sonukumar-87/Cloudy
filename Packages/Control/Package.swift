// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantControl",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantControl", targets: ["AssistantControl"])],
    targets: [
        .target(name: "AssistantControl"),
        .testTarget(name: "AssistantControlTests", dependencies: ["AssistantControl"])
    ]
)
