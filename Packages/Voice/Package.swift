// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantVoice",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantVoice", targets: ["AssistantVoice"])],
    targets: [.target(name: "AssistantVoice")]
)
