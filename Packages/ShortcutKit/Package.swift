// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AssistantShortcutKit",
    platforms: [.macOS(.v26)],
    products: [.library(name: "AssistantShortcutKit", targets: ["AssistantShortcutKit"])],
    targets: [.target(name: "AssistantShortcutKit")]
)
