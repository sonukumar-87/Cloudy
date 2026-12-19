// swift-tools-version: 6.2
// Build the same Swift sources with the command line tools for development checks.
// The two signed application bundles are built by DesktopAssistant.xcodeproj.
import PackageDescription

let helperKit = Target.Dependency.product(name: "AssistantShortcutKit", package: "ShortcutKit")
let appModules: [Target.Dependency] = [
    .product(name: "AssistantCore", package: "Core"),
    .product(name: "AssistantAgent", package: "Agent"),
    .product(name: "AssistantVoice", package: "Voice"),
    .product(name: "AssistantControl", package: "Control"),
    .product(name: "AssistantAccessibility", package: "Accessibility"),
    .product(name: "AssistantScreenText", package: "ScreenText"),
    .product(name: "AssistantPermissions", package: "Permissions"),
    .product(name: "AssistantCapture", package: "Capture"),
    .product(name: "AssistantSystem", package: "System"),
    .product(name: "AssistantMotion", package: "Motion"),
    .product(name: "AssistantRemote", package: "Remote"),
    .product(name: "AssistantShortcutKit", package: "ShortcutKit")
]

let package = Package(
    name: "DesktopAssistant",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "Packages/Core"),
        .package(path: "Packages/Agent"),
        .package(path: "Packages/Voice"),
        .package(path: "Packages/Control"),
        .package(path: "Packages/Accessibility"),
        .package(path: "Packages/ScreenText"),
        .package(path: "Packages/Permissions"),
        .package(path: "Packages/Capture"),
        .package(path: "Packages/System"),
        .package(path: "Packages/Motion"),
        .package(path: "Packages/Remote"),
        .package(path: "Packages/ShortcutKit")
    ],
    targets: [
        .executableTarget(name: "DesktopAssistant", dependencies: appModules, path: "App", exclude: ["Resources"]),
        .executableTarget(name: "DesktopAssistantHelper", dependencies: [helperKit], path: "Helper"),
        .testTarget(name: "ServiceTests", dependencies: [
            .target(name:"DesktopAssistant"),
            .product(name: "AssistantCapture", package: "Capture"),
            .product(name: "AssistantScreenText", package: "ScreenText"),
            .product(name: "AssistantControl", package: "Control"),
            helperKit, .product(name: "AssistantSystem", package: "System"),
            .product(name: "AssistantCore", package: "Core"),
            .product(name: "AssistantPermissions", package: "Permissions")
        ], path: "Tests/Integration")
    ]
)
