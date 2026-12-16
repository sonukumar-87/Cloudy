// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantScreenText",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantScreenText", targets: ["AssistantScreenText"])],
    targets: [.target(name: "AssistantScreenText")]
)
