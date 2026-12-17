<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/"><img src="App/Resources/CloudMark.png" width="148" alt="Cloudy, a smiling lavender cloud with a blue cursor"></a>
</p>

<h1 align="center">Cloudy</h1>

<p align="center">
  <strong>An open-source alternative to Skydive for Mac.</strong><br>
  Speak or type a request. Cloudy can show you where to click or work in another window while you type.
</p>

<p align="center">
  <a href="#install-cloudy"><img alt="Apple silicon, macOS 26 or later" src="https://img.shields.io/badge/Apple_silicon-macOS_26%2B-abbcff?style=flat-square&amp;labelColor=25264f"></a>
  <a href="#choose-a-model"><img alt="Local AI, Codex or API" src="https://img.shields.io/badge/models-local_%C2%B7_Codex_%C2%B7_API-cbc3ff?style=flat-square&amp;labelColor=25264f"></a>
  <a href="https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/LICENSE-MIT"><img alt="MIT License" src="https://img.shields.io/badge/license-MIT-bae8d4?style=flat-square&amp;labelColor=25264f"></a>
  <a href="https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/LICENSE-APACHE"><img alt="Apache License 2.0" src="https://img.shields.io/badge/license-Apache_2.0-ffbfd8?style=flat-square&amp;labelColor=25264f"></a>
</p>

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#four-moves"><img alt="Watch Four Moves, the 50-second animated demo" src="https://img.shields.io/badge/Watch_the_demo-50_seconds-ffd3a9?style=for-the-badge&amp;labelColor=25264f"></a>
  <a href="https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3"><img alt="Releases and Mac installer" src="https://img.shields.io/badge/Releases-Preview_3-bae8d4?style=for-the-badge&amp;labelColor=25264f"></a>
  <a href="https://www.linkedin.com/in/sonu-k-99a860354/"><img alt="Sonu Kumar on LinkedIn" src="https://img.shields.io/badge/LinkedIn-Sonu_Kumar-bad9ff?style=for-the-badge&amp;labelColor=0a66c2"></a>
</p>

<p align="center">
  <a href="https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.3/Cloudy-0.1.0-preview.3-arm64.dmg"><strong>Download Preview 3 for Mac (DMG)</strong></a> ·
  <a href="#install-cloudy">Install</a> ·
  <a href="CLOUDY.md">User guide</a> ·
  <a href="#cloudy-and-skydive">Compare</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#faq">FAQ</a>
</p>

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#four-moves"><img src="Website/assets/cloudy-guide.webp" width="850" alt="Choose a model, say “Play chess while I work,” then keep editing a poster while Cloudy plays in Apple Chess."></a>
</p>

## New in Preview 3

**Start talking sooner.** With on-device recognition and spoken replies off, Cloudy received audio in **1.50 s** on the first try and **0.57 s** and **0.36 s** on two restarts. These were three starts on one Mac. Direct input can pick up more room noise.

**Use two models automatically.** Choose a hosted planner in **Settings → Agents → Models** and turn on **Smart routing**. With the built-in Qwen installed, Cloudy can handle simple requests on your Mac and send harder work to your selected planner. **Local only** keeps the hosted route closed.

**Move a window between screens.** Try “Move this window to the other display”, “Make this window smaller” or “Move this window back to the main display”. Cloudy checks where the window landed.

**Check the result.** For a simple request like `Type "Check tickets" into Body`, a background agent can fill a single matching empty field and verify the value locally. [What's fixed and what still needs work](CHANGELOG.md)

## Install Cloudy

**Apple silicon · macOS 26 or later** · [Download the DMG](https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.3/Cloudy-0.1.0-preview.3-arm64.dmg) · [Release notes][release] · [Checksum][checksum] · [Source][source]

> [!IMPORTANT]
> Apple hasn’t verified this preview. macOS blocked the test copy. If macOS blocks yours, see [Apple’s guidance](https://support.apple.com/en-us/102445) or [build and sign Cloudy yourself](#build-on-your-mac).

1. Open the DMG. Drag **Cloudy** into **Applications**, eject the disk image and open the installed copy.
2. Choose **Cloudy → Welcome and practice… → Practice → Try an example**. Click the cloud when it says **Reply ready**. This offline walkthrough needs no model or microphone.
3. In **Welcome**, [choose a model](#choose-a-model), review **Permissions** and check **Shortcuts**. Keep Cloudy open for shortcuts to work.

## How it works

Tap <kbd>Control</kbd> + <kbd>Space</kbd> to type, then press <kbd>Return</kbd>. To speak, hold the shortcut, wait for the mic indicator and release when you finish. If another app uses that shortcut, check **Welcome → Shortcuts**.

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#try-cloudy">
    <picture>
      <source media="(prefers-reduced-motion: reduce)" srcset="https://raw.githubusercontent.com/sonukumar-87/Cloudy/v0.1.0-preview.3/docs/cloudy-split-bill.webp">
      <img src="https://raw.githubusercontent.com/sonukumar-87/Cloudy/v0.1.0-preview.3/docs/cloudy-split-bill.gif" width="672" alt="Cloudy fills two spreadsheet formulas. A $54 grocery bill comes to $4.50 each for twelve friends.">
    </picture>
  </a><br>
  <sub>Native window demo with a scripted planner, sample data and edited timing. <a href="https://cloudy-for-mac.netlify.app/#try-cloudy">Try the example in your browser.</a></sub>
</p>

| Welcome → Work mode | Try this | What happens |
| --- | --- | --- |
| **Guide** | “Where do I change the font?” | Cloudy points. You click. |
| **Automatic** | “Open a new tab.” | With Chrome in front, Cloudy looks up the shortcut and checks the tab strip when available. |
| **Private** | “When is this invoice due?” | Choose the invoice window. Cloudy can see and use only that window. |
| **Background** | “Play chess while I work.” | Install [Stockfish][local]. Start a standard game against the computer in Apple Chess with English labels, then switch to your work. |

**To stop all tasks**, choose **Stop** in the Cloudy menu. With Input Monitoring enabled, you can also press <kbd>Esc</kbd> twice within one second. Stopping won’t undo completed actions.

### Background agents

Cloudy can work in up to **four supported apps** at once, one job per app process. Keep windows open and unminimized on the current desktop. Two tabs in one browser process share a slot.

Pick a window in **Settings → Agents → Background**. For voice control, choose a model that accepts images and select **Use with main bar** before **Run task**. [Manage window tasks][background]

## Choose a model

In **Welcome → Model**, check the **Main bar** line to see which model is active.

<p align="center">
  <a href="Website/assets/cloudy-settings.webp"><img src="Website/assets/cloudy-settings.webp" width="444" alt="Cloudy settings showing ChatGPT plan, OpenAI API key, Other providers and Fully local, with Fully local selected"></a>
  <br><sub>Model picker in Settings. Some labels differ in Preview 3.</sub>
</p>

| Option | How to start |
| --- | --- |
| **Fully local** | [Download Qwen and Stockfish][local] (1.05 GB). Qwen3.5 0.8B handles requests. Stockfish plays chess. No subscription or key needed. |
| **ChatGPT plan** | Sign in to the [Codex CLI](https://developers.openai.com/codex/cli/) with ChatGPT. Click **Check again**, choose **ChatGPT plan** and look for **Codex in use**. Plan limits apply. |
| **Existing local server** | Start Ollama, LM Studio or llama.cpp. Choose **Fully local → Add a local model…**. Use **Fetch models** and [check image support](Website/assets/add-model.png). |
| **API key** | Choose **OpenAI API key → Use for main bar** or **Other providers → Add model…**. Check the [provider][providers] before entering a key. Charges can apply. |

**Smart routing** pairs installed Qwen with Codex or your chosen hosted vision model. Verified shortcuts and simple field edits can skip both models. Qwen gets short requests or matching button labels. Your hosted planner handles other work and may see the current screen for verification, even after a local action. [Setup and privacy](CLOUDY.md#smart-routing)

### Live voice and replies

In **Settings → Voice**, set **Listen with** to **Automatic**. Cloudy uses [Parakeet v3][speech] for English if installed, and Apple Speech otherwise. For spoken answers, enable **Speak brief replies** and choose **System voice**.

**Voice options marked API cost extra**, even with a ChatGPT plan. They require separate consent and an OpenAI API key. Check both **Listen with** and **Reply voice** when switching models.

## What leaves your Mac

- **Offline use.** After setup, use built-in Qwen with **Local only**, on-device recognition and System voice. Websites and connected apps can still use the internet.
- **Screen.** A hosted model can receive your request, an image of the active display and text from the focused window. **Guide** can read the display too. Pick **Private** to share one window. [Screen access][screen]
- **Voice.** **GPT Live · API** sends speech to OpenAI before speaker filtering, so nearby voices can be included. **GPT Realtime · API** sends brief reply text. [Voice settings][speech]
- **Task history.** Cloudy saves an encrypted journal by default. Turn off **Save task history** before a new foreground task to keep its journal in memory. Earlier entries remain. [Storage and limits][storage]

## Connect an MCP client

Connect an AI tool through the Model Context Protocol (MCP) to let it work in a window you choose.

In **Automatic** or **Background**, go to **Settings → Agents → MCP**. Pick a window and choose **Connect MCP… → Create session**. A connected client can read the window, operate its controls and forward what it sees. Share the configuration only with a trusted client, then disconnect when finished.

[Connect one or more windows][mcp] · [Window tools and requirements](tools/WindowMCP/README.md)

## Cloudy and Skydive

Both take spoken and typed requests. Cloudy lets you choose the model, run a task locally and connect an MCP client to a single window.

| | Cloudy Preview 3 | OpenAI Skydive |
| --- | --- | --- |
| Getting started | Download Qwen, use a ChatGPT plan through Codex or connect a compatible provider. | OpenAI offers Skydive in the ChatGPT Mac app on eligible plans. |
| Screen access | Choose the active display or limit access to one window with Private. | OpenAI describes a live desktop video feed during use. |
| While you type | Taking over can pause desktop control. A separate window job can continue. | Moving the pointer or typing can pause a task. Some actions may continue. |

Based on OpenAI’s [Mac guide][skydive-guide] and [launch article][skydive]. Cloudy is independent of OpenAI. There’s no head-to-head speed test.

## Benchmarks

[**90 minutes on one Mac**](benchmarks/preview-3/README.md) · [Timings by task][report] · [Settings and startup chart](docs/cloudy-setup.png)

We tested two displays, background windows, chess, repeated speech and everyday edits. On the same 11 harder app tasks, the local setup finished **3** and Codex CLI with `gpt-6.1-terra` finished **10**. The Codex comparison was shorter than the continuous local run. [Compare speed, accuracy and individual misses](benchmarks/preview-3/README.md#qwen-and-codex-on-the-same-requests).

<details>
<summary>Earlier benchmarks from Preview 2</summary>

- **Chrome tabs.** Cloudy took a median **104 ms** from final text to a verified change across [15 tab operations][tabs] in a signed debug build. The shortcut skipped the model. The timer excluded speech recognition.
- **Four windows.** [11 of 12 signed debug runs][windows] finished. One timed out waiting for a test window to open.
- **Reading accuracy.** On [24 written questions][reading], local Qwen answered **13 correctly** with reasoning off and **20** with a 256-token reasoning budget. Check calculations against the original numbers.

</details>

### When does Cloudy need Codex?

A menu shortcut can skip the model entirely. A visual question can take seconds. In a [six-task comparison](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/docs/codex-and-native.md) with the same Codex model, Cloudy Preview 1 and Freefall each chose all six correct targets. The first usable click arrived after a median **2.66 seconds** for Cloudy and **3.70 seconds** for Freefall. The sample is too small to rank the apps.

[Paired timings](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/benchmarks/codex-matched.csv) · [Background button tests in Preview 2](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/docs/codex-and-native.md#recheck-after-fixing-pause-and-resume) · [Repeat voice requests in Preview 2](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/BENCHMARKS.md#does-a-second-voice-request-reload-parakeet)

## FAQ

<details>
<summary><b>Which permissions do I need?</b></summary>

For desktop control, review Screen Recording, Accessibility, pointer and keyboard control, and Input Monitoring in **Welcome → Permissions**. Allow Microphone in **Welcome → Voice** if you want to speak. You can type instead.

</details>

<details>
<summary><b>Why can’t I switch models?</b></summary>

Finish running tasks and stop listening. Open **Settings → Agents → Models**. For a different Codex model, select **ChatGPT plan**, then open **Settings → General → Codex model**. Try **Account default** if a saved choice is unavailable.

</details>

<details>
<summary><b>The level bars move. Why didn’t Cloudy act?</b></summary>

Stop listening, wait for the bar to be idle and open **Cloudy → Recent Activity…**. Check your input device and preferred language. Hold the shortcut through the whole request. [Speaker matching][office] can miss your voice or accept someone else’s.

</details>

<details>
<summary><b>Can I pause a task or queue the next one?</b></summary>

Say “Hold on” to pause and “Continue” to resume. Say “After this, open Notes” to queue a follow-up. [More voice commands][commands]

</details>

## Build on your Mac

<details>
<summary><b>Build Preview 3 from the tagged source</b></summary>

Use Apple silicon, macOS 26 or later, Apple Command Line Tools, Swift 6.2 or later and Python 3.9 or later. Clone the tag or extract the [source ZIP][source]. From the project folder, fetch the speaker model from Hugging Face and verify the project.

```sh
git clone --branch v0.1.0-preview.3 https://github.com/sonukumar-87/Cloudy.git
cd Cloudy
python3 -IB tools/fetch_speaker_model.py --fetch
python3 -IB tools/verify_project.py
```

Create `Configuration/Team.local.xcconfig` with `DEVELOPMENT_TEAM = YOUR_TEAM_ID`. Use your ten-character team ID and one matching Apple Development signing identity.

```sh
tools/build-app --release
open Build/Cloudy.app
```

Keep this build in the project for local downloads. For Xcode, use the same team file and run the **DesktopAssistant** scheme. [Source setup and checks][build] · [Contributing][contribute]

</details>

## Project and license

Built by [Sonu Kumar](https://www.linkedin.com/in/sonu-k-99a860354/). Inspired by [Skydive][skydive], [OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive), [Freefall](https://github.com/walidboulanouar/freefall) and [DeskDive](https://github.com/lymvista/DeskDive).

Preview 3’s original code and technical documentation are available under [MIT][mit] or [Apache 2.0][apache], at your choice. The [license][license] excludes the Cloudy brand, mascot, screenshots and artwork. [Third-party terms][third] apply separately.

[Report a bug](https://github.com/sonukumar-87/Cloudy/issues) · [Report a security or privacy concern privately][security] · [Website](https://cloudy-for-mac.netlify.app/)

[release]: https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3
[checksum]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.3/Cloudy-0.1.0-preview.3-arm64.dmg.sha256
[source]: https://github.com/sonukumar-87/Cloudy/archive/refs/tags/v0.1.0-preview.3.zip
[background]: CLOUDY.md#work-while-cloudy-works
[local]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/docs/local-setup.md
[providers]: CLOUDY.md#other-providers
[speech]: CLOUDY.md#choose-how-cloudy-listens
[screen]: CLOUDY.md#what-the-agent-sees
[storage]: CLOUDY.md#storage-and-limits
[mcp]: CLOUDY.md#connect-an-mcp-client
[skydive-guide]: https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac
[skydive]: https://openai.com/index/meet-skydive/
[report]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/BENCHMARKS.md
[tabs]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/benchmarks/chrome-tab.csv
[windows]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/benchmarks/background-recheck.csv
[reading]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/BENCHMARKS.md#what-does-a-faster-answer-cost
[office]: CLOUDY.md#in-a-shared-office
[commands]: CLOUDY.md#using-voice-for-several-tasks
[build]: CLOUDY.md#build-from-a-source-copy
[contribute]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/CONTRIBUTING.md
[mit]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/LICENSE-MIT
[apache]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/LICENSE-APACHE
[license]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/LICENSE
[third]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/THIRD_PARTY.md
[security]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/SECURITY.md
