# Cloudy

Cloudy lets you control your Mac by voice or keyboard. Ask it to arrange windows, explain a diagram or underline a heading. Give it a window to summarize while you keep typing in another app.

<p align="center">
  <a href="Website/README.md"><img src="Website/cover.webp" width="600" alt="Cloudy hears a request, works across four windows and celebrates"></a>
</p>

[Explore the interactive comic](Website/README.md) · [User guide](CLOUDY.md) · [Window tools](tools/WindowMCP/README.md)

To play the comic offline, open [Website/index.html](Website/index.html) in your browser and choose **Play comic**.

## Build on your Mac

Use an Apple silicon Mac with macOS 26+, Swift 6.2+, Apple Command Line Tools and Python 3.9+. Node 20+ is optional and lets one MCP client manage several windows through a single adapter.

**With Xcode**, open `DesktopAssistant.xcodeproj`, select your development team for both the app and helper, then run the **DesktopAssistant** scheme.

**With Terminal**, the build script expects one Apple Development signing identity. Create `Configuration/Team.local.xcconfig` and set `DEVELOPMENT_TEAM` to your ten-character team ID. Keep this file local. Run these commands from the repository root.

```sh
python3 -IB tools/verify_project.py
tools/build-app --release
open Build/Cloudy.app
```

<details>
<summary>Check the build and run tests without a signing identity</summary>

```sh
python3 -IB tools/verify_project.py
tools/build-app --unsigned --release
tools/swift-local test
tools/swift-local test --package-path Packages/Control
```

The unsigned build verifies the bundle layout in `.build/UnsignedApp/Cloudy.app`. Use a signed build for everyday use.

</details>

## Your first task

### 1. Choose a model

For a local setup, start Ollama with a downloaded vision model. In Cloudy, open **Settings → Agents → Add model** and choose **Ollama**. Click **Fetch models**, select your model and check **Model accepts images**. Select **Use for the main bar**, then click **Save**.

<p align="center">
  <img src="Website/assets/add-model.png" width="420" alt="Cloudy’s Add a model panel with Ollama selected, Fetch models and the main bar option">
</p>

For OpenAI, add your key in **Settings → General**. Hosted services may receive prompts, audio and screen content. See [model setup](CLOUDY.md#models-and-local-inference) for other providers.

### 2. Ask by voice or keyboard

Choose **Screen access…** in the main bar and review the requested permissions. Desktop tasks can send the entire active display to your model, so move sensitive content out of view first.

Type **Open Calculator** and press **Return**. To try voice, tap the mic once, say **Open Notes** and watch for the level bars and live caption.

Say **Hold on** to pause, **Continue** to resume or **Stop** to cancel the task. **Stop listening** turns off voice input.

### 3. Give Cloudy one window

Leave a document open and unminimized. In **Settings → Agents**, expand **Work in the background**.

<p align="center">
  <img src="Website/assets/agents.png" width="470" alt="Cloudy’s Agents settings with an example local model and the Work in the background option">
</p>

Select the window and choose a model under **Run with**. Enter **Summarize the visible text in three points** and click **Run task**. Cloudy shares that window’s image and text with the selected vision model. You can run up to four window sessions, one per app. Some apps expose fewer controls in the background.

## Quick fixes

| What you see | What to try |
| --- | --- |
| No models appear | Start the local server and check that a model is installed. Click **Fetch models** again. |
| No mic signal | Check mute, click the cloud and choose **Retry mic**. |
| A window is missing | Restore it from the Dock and click **Refresh windows**. |
| Desktop control pauses | Check **Screen access** for missing permissions. Using your mouse or keyboard also pauses Cloudy. |

## Guides and credits

[Voice controls](CLOUDY.md#using-voice-for-several-tasks) · [Keyboard shortcuts](CLOUDY.md#keyboard-shortcuts) · [What Cloudy sees](CLOUDY.md#what-the-agent-sees) · [Connect an MCP client](CLOUDY.md#connect-an-mcp-client)

Voice matching uses WeSpeaker, wrapped by pyannote and converted to Core ML by Fluid Inference. See the [model attribution](App/Resources/VoiceMatch/Attribution.txt) and [CC BY 4.0 license](App/Resources/VoiceMatch/LICENSE).

The [window tool notices](tools/WindowMCP/CloudyWindowNotices.txt) credit the OpenSkydive contributors and list the bundled dependencies and their licenses.
