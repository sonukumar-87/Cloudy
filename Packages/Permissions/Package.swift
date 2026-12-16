// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantPermissions",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantPermissions", targets: ["AssistantPermissions"])],
    targets: [.target(name: "AssistantPermissions")]
)
