// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantAgent",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantAgent", targets: ["AssistantAgent"])],
    targets: [.target(name: "AssistantAgent")]
)
