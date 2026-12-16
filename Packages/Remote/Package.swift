// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantRemote",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantRemote", targets: ["AssistantRemote"])],
    targets: [.target(name: "AssistantRemote")]
)
