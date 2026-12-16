                                                               # Cloudy ☁️

**A second cursor for your Mac.** Ask Cloudy to explain something on screen, arrange a window, or play a game of chess while you finish a poster.

[Visit Cloudy](https://cloudy-for-mac.netlify.app/) · [Watch the 50-second film](https://cloudy-for-mac.netlify.app/#knight-shift) · [Build on your Mac](#build-on-your-mac) · [User guide](CLOUDY.md) · [Benchmarks](BENCHMARKS.md) · [Window tools](tools/WindowMCP/README.md)

[![Three illustrated steps showing Cloudy’s model picker, a voice command and two windows side by side](Website/assets/cloudy-guide.webp)](https://cloudy-for-mac.netlify.app/#how-it-works)

## Try it

| Say this | How to try it |
| --- | --- |
| “Show me where to change the font.” | Pick **Guide**. Cloudy can point to a control while you do the clicking. |
| “Summarize this window in three points.” | Pick **Private**, choose an open window and review what the selected model can see. |
| “Play chess while I work.” | Open Apple Chess, start a game and select **Background**. Install the optional Stockfish engine first. |
| “Put Chrome on the left half.” | Choose **Foreground** for desktop control. Moving the mouse or typing can interrupt a foreground task. |
| “Underline that heading.” | With the document visible, ask for an on-screen annotation to leave the document unchanged. |

Background jobs can use up to four supported apps at once, one process per job. Keep the target windows open and unminimized. Two browser tabs in one process cannot run independently. Some apps expose too few controls to work in the background.

## Choose how to run it

<p align="center">
  <a href="Website/assets/cloudy-settings.webp"><img src="Website/assets/cloudy-settings.webp" width="580" alt="Full Cloudy settings window showing the cloud mascot, model cards, sidebar and motion option"></a>
</p>

* **ChatGPT plan** uses a signed-in Codex CLI. Check for **Signed in** in Welcome. Requests and any selected screen context go to OpenAI under your plan limits.
* **Fully local** runs a downloaded Qwen model on this Mac. You can also connect an existing local server. See [local setup and storage](docs/local-setup.md).
* **API providers** can use your own key. Choose **Settings → Agents → Models → Add model** to fetch compatible models. Check the destination before sharing windows.

Cloudy uses local speech by default. [Parakeet v3](CLOUDY.md#choose-how-cloudy-listens) is optional. Hosted speech is a separate, billed choice. **Private** limits which window Cloudy can share. A hosted model still receives the selected content.

## Build on your Mac

Cloudy is a source build for Apple silicon, macOS 26 or newer, Swift 6.2+, Apple Command Line Tools and Python 3.9+. The optional Parakeet setup needs Python 3.12 and uv. For one MCP client across multiple windows, use Node 20+.

1. Clone Cloudy and fetch the pinned speaker-matching dependency. This downloads model files from Hugging Face.

   ```sh
   git clone https://github.com/sonukumar-87/Cloudy.git
   cd Cloudy
   python3 -IB tools/fetch_speaker_model.py --fetch
   python3 -IB tools/verify_project.py
   ```

2. Open `DesktopAssistant.xcodeproj`, select your development team for the app and helper, then run the **DesktopAssistant** scheme. To use Terminal instead, create `Configuration/Team.local.xcconfig` with `DEVELOPMENT_TEAM = YOUR_TEAM_ID`. The script expects one matching Apple Development identity.

   ```sh
   tools/build-app --release
   open Build/Cloudy.app
   ```

3. Pick a model and a work mode in Welcome. Check the open shortcut shown there. Tap it to type, or hold it until you see the mic indicator, speak and release. The default is Control Space when available.
4. Review **Screen access** before using desktop control. Foreground tasks can share an entire display with your planner. Say **Hold on** to pause or **Stop** to cancel. Double Escape stops all jobs when keyboard monitoring is available.

<details>
<summary>Check the project without signing a Mac app</summary>

```sh
python3 -IB tools/verify_project.py
tools/build-app --unsigned --release
tools/swift-local test --no-parallel
tools/swift-local test --package-path Packages/Control
python3 -IB tools/benchmark-report.py
```

The unsigned build checks layout in `.build/UnsignedApp/Cloudy.app`. A signed app is needed for normal use. Tests that need private recordings, local models or Mac permissions have separate prerequisites.

</details>

## Learn more

[Voice commands](CLOUDY.md#using-voice-for-several-tasks) · [Working in an office](CLOUDY.md#in-a-shared-office) · [Shortcuts](CLOUDY.md#keyboard-shortcuts) · [Window agents and MCP](CLOUDY.md#connect-an-mcp-client) · [Screen sharing](CLOUDY.md#what-the-agent-sees)

The [benchmark report](BENCHMARKS.md) separates model response, app interaction and speech recognition. It includes failed attempts and reproduction steps. Latency varies with the Mac, model and task.

## Credits

Made by [Sonu Kumar](https://www.linkedin.com/in/sonu-k-99a860354/). Inspired by OpenAI’s Skydive and the independent [OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive) project. Cloudy is an independent project.

See the [window tool notices](tools/WindowMCP/CloudyWindowNotices.txt), [speaker model attribution](App/Resources/VoiceMatch/Attribution.txt), [Parakeet credit](tools/local-speech/NOTICE.md), [local model sources](docs/local-setup.md) and [site credits](Website/README.md).
