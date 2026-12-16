// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantMotion",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantMotion", targets: ["AssistantMotion"])],
    targets: [.target(name: "AssistantMotion")]
)
