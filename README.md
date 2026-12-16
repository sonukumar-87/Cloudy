# <img src="Website/assets/mark.svg" width="40" alt=""> Cloudy

**A second cursor for your Mac.** Speak or type a request. Cloudy can point out a setting, move a window, or play chess while you finish a poster.

[**Illustrated demo**][demo] · [Build on your Mac](#build-on-your-mac) · [Choose a model](#choose-a-model) · [User guide](CLOUDY.md) · [Benchmarks](#benchmarks)

[![Choose a model, say “Play chess while I work”, then edit a poster while Cloudy takes a turn.](Website/assets/cloudy-guide.webp)][demo]

[Watch *Knight Shift* · 50 seconds](https://cloudy-for-mac.netlify.app/#knight-shift) · A staged chess puzzle with edited timing.

## Try it

Pick a [mode](CLOUDY.md#choose-a-work-mode) in **Settings → General**. Tap the shortcut shown in **Welcome → Shortcuts** to type, or hold it to speak and release to submit.

| Mode | Request | What to expect |
| --- | --- | --- |
| **Guide** | “Where do I change the font?” | Cloudy can point to the control. You click. |
| **Automatic** | “Put Chrome on the left half.” | Cloudy moves the window and checks its position. |
| **Private** | “Summarize this window in three points.” | You pick the only window Cloudy can see. |
| **Background** | “Play chess while I work.” | [Install Stockfish](docs/local-setup.md) and start a computer game in Apple Chess. |

Keep background windows open and unminimized on the current desktop. Up to four jobs can run at once, one per app process. Tabs in the same process cannot run independently.

## Build on your Mac

**Apple silicon · macOS 26+ · Apple Command Line Tools with Swift 6.2+ · Python 3.9+**

Clone the source and fetch the [WeSpeaker weights](App/Resources/VoiceMatch/Attribution.txt). The download script verifies the files from Hugging Face.

```sh
git clone https://github.com/sonukumar-87/Cloudy.git
cd Cloudy
python3 -IB tools/verify_project.py
python3 -IB tools/fetch_speaker_model.py --fetch
```

Create `Configuration/Team.local.xcconfig` with `DEVELOPMENT_TEAM =` followed by your 10-character Apple Team ID. The script requires exactly one valid Apple Development signing identity. Its team must match.

```sh
tools/build-app --release
open Build/Cloudy.app
```

**Welcome → Practice → Try an example** works without a microphone or model.

<details>
<summary>Xcode and unsigned builds</summary>

Open `DesktopAssistant.xcodeproj`, select your team for both app and helper, then run the **DesktopAssistant** scheme. Use the Terminal build above for managed local models.

From the repository root, `tools/build-app --unsigned --release` checks compilation and bundle layout without signing or weights. Sign the app before running it.

</details>

## Choose a model

Open **Welcome → Model** or **Settings → Agents → Models**. Stop listening and finish active tasks before switching.

- **Fully local** runs Qwen without an API key. Select **Download Qwen and Stockfish**. Keep [local models](docs/local-setup.md) in `Build/LocalModels` beside `Build/Cloudy.app`.
- **ChatGPT plan** uses the [Codex CLI](https://developers.openai.com/codex/cli/). Run `codex login`, sign in with ChatGPT, then click **Check again**. Select the plan when Cloudy shows **Signed in**.
- **OpenAI API key** and **Other providers** let you [connect a model](CLOUDY.md#other-providers). Provider fees may apply.

With **ChatGPT plan** selected, use **Settings → General → Codex model** or **Agents → Models → Codex model**. Keep **Account default** or choose a model that accepts text and images.

<p align="center">
  <a href="Website/assets/cloudy-settings.webp"><img src="Website/assets/cloudy-settings.webp" width="500" alt="Cloudy’s Models tab with Fully local selected"></a>
</p>

## Privacy and control

Review **Welcome → Permissions** before desktop control. **Guide** and desktop tasks can share the [entire active display](CLOUDY.md#what-the-agent-sees). **Private** limits capture to one window. Hosted models still receive that window’s content. ChatGPT plan requests go to OpenAI and count toward plan limits.

[Speech recognition](CLOUDY.md#choose-how-cloudy-listens) runs locally by default. Hosted speech is billed separately.

With Input Monitoring enabled, press <kbd>Esc</kbd> twice within one second to **stop all tasks**.

## Benchmarks

With Chrome active on an M4 Pro Mac, the median time from final text to a verified tab change was **104 ms** across [15 trials](benchmarks/chrome-tab.csv). This excludes audio capture, transcription and model calls.

In a [two-step practice task](BENCHMARKS.md#december-17-recheck), local Qwen pressed Next in a median **67 ms** across five runs. GPT-6.1 Terra through Codex took **2,054 ms** in one run. Both planners were warm. First-use times varied.

[Methods, results and failures](BENCHMARKS.md) · Compare archived planner runs offline with `python3 -IB tools/benchmark-report.py --compare`.

## Credits

An independent project by [Sonu Kumar](https://github.com/sonukumar-87), inspired by OpenAI’s Skydive and [OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive).

[Window tools and MCP](tools/WindowMCP/README.md) · [Third-party notices](tools/WindowMCP/CloudyWindowNotices.txt) · [WeSpeaker](App/Resources/VoiceMatch/Attribution.txt) · [Parakeet](tools/local-speech/NOTICE.md) · [Site credits](Website/README.md)

[demo]: https://cloudy-for-mac.netlify.app/
