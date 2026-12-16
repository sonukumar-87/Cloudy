# Cloudy

Ask Cloudy to find a phrase on your screen, move a window to the left, or draw an arrow beside a button. Type a request or speak it, then say “hold on” to pause or “stop” to cancel.

[User guide](CLOUDY.md) · [Website](Website/) · [Window tools](tools/WindowMCP/README.md)

![Cloudy hears a request, works across four windows, and celebrates](Website/cover.webp)

## Try the comic

Open [Website/index.html](Website/index.html) locally and choose **Play comic**. Tap any panel to see its scene again. The illustration runs offline, with no build step, external fonts or microphone access.

## Build and test

Use an Apple silicon Mac running macOS 26 or later with Swift 6.2+, Apple Command Line Tools and Python 3.9+. Node 20+ enables the combined window adapter. Run from the repository root.

```sh
python3 -IB tools/verify_project.py
tools/build-app --unsigned --release
tools/swift-local test
tools/swift-local test --package-path Packages/Control
```

The unsigned build checks the app and helper layout in `.build/UnsignedApp/Cloudy.app`.

For a runnable app, open `DesktopAssistant.xcodeproj` in Xcode and select your team for the app and helper. The command-line alternative requires one Apple Development identity. Set `DEVELOPMENT_TEAM` in the ignored `Configuration/Team.local.xcconfig`, then run `tools/build-app --release` to create `Build/Cloudy.app`.

Choose a local or hosted model in **Settings**. Hosted services may receive prompts, audio or screen content. Grant only the permissions you need.

## Credits

[Voice matching](App/Resources/VoiceMatch/Attribution.txt) uses a WeSpeaker model converted to Core ML. [Window tool notices](tools/WindowMCP/CloudyWindowNotices.txt) cover the bundled adapters and their dependencies.
