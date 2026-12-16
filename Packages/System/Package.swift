// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantSystem",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantSystem", targets: ["AssistantSystem"])],
    targets: [.target(name: "AssistantSystem")]
)
