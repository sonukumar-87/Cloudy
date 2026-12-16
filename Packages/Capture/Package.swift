// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantCapture",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantCapture", targets: ["AssistantCapture"])],
    targets: [.target(name: "AssistantCapture")]
)
