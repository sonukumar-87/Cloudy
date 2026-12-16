// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantAccessibility",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantAccessibility", targets: ["AssistantAccessibility"])],
    targets: [.target(name: "AssistantAccessibility")]
)
