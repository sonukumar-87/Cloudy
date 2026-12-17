<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/"><img src="App/Resources/CloudMark.png" alt="Cloudy, a smiling cloud with a blue pointer" width="104"></a>
</p>

<h1 align="center">Cloudy</h1>

<p align="center">
  <b>An open-source alternative to OpenAI Skydive for Mac.</b><br>
  Ask by voice or text. Let Cloudy work in another window while you keep typing.
</p>

<p align="center">
  <a href="#install-cloudy"><img alt="Apple silicon, macOS 26 or later" src="https://img.shields.io/badge/Apple_silicon-macOS_26%2B-abbcff?style=flat-square&amp;labelColor=25264f"></a>
  <a href="#choose-a-model"><img alt="Local AI, Codex or API" src="https://img.shields.io/badge/models-local_%C2%B7_Codex_%C2%B7_API-cbc3ff?style=flat-square&amp;labelColor=25264f"></a>
  <a href="https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/LICENSE"><img alt="Code licensed under MIT or Apache 2.0" src="https://img.shields.io/badge/code-MIT_or_Apache--2.0-ffbfd8?style=flat-square&amp;labelColor=25264f"></a>
</p>

<p align="center">
  <a href="https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.1/Cloudy-0.1.0-preview.1-arm64.dmg"><b>Download for Mac (DMG)</b></a> &nbsp;·&nbsp;
  <a href="CLOUDY.md">Guide</a> &nbsp;·&nbsp;
  <a href="#cloudy-and-skydive">Compare with Skydive</a> &nbsp;·&nbsp;
  <a href="#benchmarks">Benchmarks</a> &nbsp;·&nbsp;
  <a href="#faq">FAQ</a>
</p>

## Install Cloudy

**Preview 1** is in active development. It runs on Apple silicon on macOS 26 or later. [Release notes](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.1) · [SHA-256](https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.1/Cloudy-0.1.0-preview.1-arm64.dmg.sha256) · [Build from source](#build-on-your-mac)

> [!IMPORTANT]
> This preview has an ad hoc signature and no Apple notarization. Gatekeeper rejected our test copy. If macOS blocks the app, see [Apple’s guidance](https://support.apple.com/en-us/102445) or [build it with your own signing identity](#build-on-your-mac).

1. [Download the DMG](https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.1/Cloudy-0.1.0-preview.1-arm64.dmg). Open it, drag **Cloudy** into **Applications**, eject the disk image and open the installed copy.
2. Choose **Welcome → Practice → Try an example**. You can try the interface without a microphone or model.
3. Pick a [model](#choose-a-model), review **Permissions** and check **Shortcuts**. Keep Cloudy open to use the shortcut in this preview.

[![Choose a model, speak a task, then keep working in another window.](Website/assets/cloudy-guide.webp)](https://cloudy-for-mac.netlify.app/#how-it-works)

## How it works

Hold <kbd>Control</kbd> + <kbd>Space</kbd> to speak. Release to submit, or tap the shortcut to type. If macOS already uses that shortcut, check **Welcome → Shortcuts** for the active combination.

| Try saying | What happens |
| --- | --- |
| “Where do I change the font?” | In **Guide**, Cloudy points to the control. You do the clicking. |
| “Open a new tab.” | With Chrome in front, Cloudy uses its New Tab menu item or shortcut and checks the tab strip when available. |
| “Explain this number.” | Cloudy can mark up the screen while leaving the document untouched. |
| “Play chess while I work.” | Start a standard game against the computer in Apple Chess with English labels and [Stockfish](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/docs/local-setup.md). Say “Go faster” to shorten the search or “After this, open Notes” to queue a follow-up. |

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#try-cloudy">
    <picture>
      <source media="(prefers-reduced-motion: reduce)" srcset="https://raw.githubusercontent.com/sonukumar-87/Cloudy/v0.1.0-preview.1/docs/cloudy-split-bill.webp">
      <img src="https://raw.githubusercontent.com/sonukumar-87/Cloudy/v0.1.0-preview.1/docs/cloudy-split-bill.gif" width="672" alt="Cloudy fills two spreadsheet formulas. A $54 grocery bill comes to $4.50 each for twelve friends.">
    </picture>
  </a><br>
  <sub>Native window demo with a scripted planner, sample data and edited timing. <a href="https://cloudy-for-mac.netlify.app/#try-cloudy">Try the example in your browser.</a></sub>
</p>

**To stop**, choose **Stop** from the Cloudy menu or press <kbd>Esc</kbd> twice within one second with Input Monitoring enabled.

### Background agents

Keep writing while Cloudy works in up to **four supported apps**. Each target needs a separate app process and a visible, unminimized window on the current desktop. Two tabs in the same browser process share a slot. Ordinary foreground actions can pause when you take over.

In **Settings → Agents → Background**, pick a window and a model with vision. For voice control, choose **Use with main bar** before **Run task**. Work in another app and manage running jobs under **Window tasks**. [Work modes](CLOUDY.md#choose-a-work-mode) · [Chess example](https://raw.githubusercontent.com/sonukumar-87/Cloudy/v0.1.0-preview.1/docs/work-while-you-play.gif)

### Connect an MCP client

Choose **Automatic** or **Background**. In **Settings → Agents → MCP**, pick a window and select **Connect MCP… → Create session**. Use Python 3.9 or later from the selected Apple Command Line Tools or Xcode. Copy the configuration into a trusted client. It can read the shared window and act on its controls. Disconnect when finished.

[Set up one or several windows](CLOUDY.md#connect-an-mcp-client) · [MCP tools and requirements](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/tools/WindowMCP/README.md)

## Choose a model

| Option | What you need |
| --- | --- |
| **Fully local** | In **Welcome → Model**, download [Qwen3.5 0.8B and Stockfish](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/docs/local-setup.md) once (1.05 GB). Use on-device speech to work offline without an API key. |
| **ChatGPT plan** | Sign in to the [Codex CLI](https://developers.openai.com/codex/cli/) with ChatGPT. Choose **Welcome → Model → Check again → ChatGPT plan**. Finish active tasks and stop listening to change **Settings → General → Codex model**. Choose **Account default** if a saved model is unavailable. |
| **Local server** | Use an OpenAI-compatible server such as Ollama, LM Studio or llama.cpp. Choose **Fetch models** and check image support. |
| **API key** | In **Agents → Models**, choose **OpenAI API key → Use for main bar** or **Other providers → Add model…**. Allow hosted providers if prompted. Provider charges can apply. |

<details>
<summary><b>See the model picker and voice settings</b></summary>

<p align="center">
  <a href="Website/assets/cloudy-settings.webp"><img src="Website/assets/cloudy-settings.webp" width="560" alt="Cloudy settings with the cloud mascot and model selector"></a>
</p>

| Task | On this Mac | Hosted |
| --- | --- | --- |
| Listen | Apple Speech or optional [Parakeet v3](CLOUDY.md#choose-how-cloudy-listens). With **Listen with** set to **Automatic**, English uses installed Parakeet. | **GPT Live · API** can stream speech to OpenAI with separate consent and billing. |
| Speak | Turn on **Speak brief replies** and choose **System voice**. | [Hosted speech settings](CLOUDY.md#hearing-cloudys-replies) are separate from the planner. |

Codex sign-in covers planning through that CLI. Speech API calls are billed separately.

[Model setup](CLOUDY.md#models-and-local-inference) · [Planning tests](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/BENCHMARKS.md#model-selection-and-local-speech) · [Local speech](CLOUDY.md#choose-how-cloudy-listens)

</details>

## What leaves your Mac

* For **offline use**, combine built-in Qwen, on-device recognition and a system voice. The initial downloads need internet access. Websites and connected apps still use their own services.
* A **hosted planner** can receive your request and relevant screen context. **Private** limits that context to one window. Speech recognition and replies have separate provider settings.
* A **custom server** or MCP client can forward the information it receives. Only connect software you trust.

[Screen context](CLOUDY.md#what-the-agent-sees) · [Speech and speaker matching](CLOUDY.md#in-a-shared-office) · [Task history](CLOUDY.md#storage-and-limits) · [Security](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/SECURITY.md)

## Cloudy and Skydive

Both let you speak or type, ask where a control is and request an action. In Cloudy you can also run a local model, connect an MCP client and send separate tasks to different apps.

| What matters to you | Cloudy | OpenAI Skydive |
| --- | --- | --- |
| **Run without a model account** | Choose Fully local and download Qwen. Use on-device speech or type offline. | Available through the ChatGPT Mac app on eligible plans. |
| **Choose the model** | Pick a local model, an available Codex model or a compatible API provider. | OpenAI manages the service. Its setup guide lists no local model or bring-your-own-key option. |
| **Choose what to share** | Private mode takes context from one selected window. The built-in Qwen model runs on your Mac. A custom server can forward requests. | OpenAI describes a live desktop video feed during use. Its documentation says the app’s video and audio are not retained. |
| **Keep working** | Up to four supported background windows in separate app processes. Foreground actions can still pause when you take over. | Moving your pointer or typing can pause a task. Some actions may continue. |
| **Extend it** | Build the Swift source, inspect tests, or share a selected window with a trusted MCP client. | Skydive ships as a ChatGPT feature. The public setup guide describes use in the Mac app. |

Based on OpenAI’s [Mac guide](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac) and [launch article](https://openai.com/index/meet-skydive/), checked December 17, 2026. This is an independent project. We haven’t run a head-to-head speed test against Skydive.

## Benchmarks

### Where the wait comes from

Cloudy can read a menu shortcut without calling a model. Interpreting a picture takes longer. In six paired image tasks on the same Codex model, both Cloudy and Freefall returned clicks inside all six target rectangles. The median time to parse the first click command was **2.66 s in Cloudy** and **3.70 s in Freefall**. We stopped the clock before either app could check or deliver the click. Six examples cannot establish which app is faster overall.

In a separate test with live Mac windows, the development build found a named button, pressed it twice and verified both changes in all 14 jobs. The median first acknowledgement was **221 ms** for two simultaneous windows and **295 ms** for four. This path used Accessibility with no model calls or voice input. These changes are newer than the Preview 1 download.

[Read the comparison and its limits](docs/codex-and-native.md) · [Paired requests](benchmarks/codex-matched.csv) · [Native windows](benchmarks/native-resume.csv)

### Preview 1

On one M4 Pro Mac, Cloudy took a median **104 ms** from a final text command to a verified Chrome tab change across [15 native operations](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/benchmarks/chrome-tab.csv). That shortcut skips model planning.

In a simulated window, each Preview 1 planner received a written request to press Next and then Finish. Both planners were already warm. The timer excludes startup and speech recognition.

| Planner | First accepted press | Verified finish |
| --- | ---: | ---: |
| [Local Qwen](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/benchmarks/turns-local-recheck.csv), median of five launches | 75 ms | 415 ms |
| [Codex with GPT-6.1 Terra](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/benchmarks/turns-terra.csv), one run | 2,054 ms | 5,730 ms |

Speed depends on the task. In [24 reading questions](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/BENCHMARKS.md#what-does-a-faster-answer-cost), local Qwen got 13 right with reasoning off and 20 right with a 256-token reasoning budget.

[Before and after](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/BENCHMARKS.md) · [Four-window tests](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/BENCHMARKS.md#four-windows-one-foreground-app) · [How to reproduce](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/BENCHMARKS.md#reproduce-on-a-development-mac)

## FAQ

<details>
<summary><b>Why does macOS flag the download?</b></summary>

This early preview lacks a Developer ID signature and Apple notarization. A [checksum](https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.1/Cloudy-0.1.0-preview.1-arm64.dmg.sha256) can confirm the download matches the published file. It cannot establish the developer’s identity or replace Apple’s verification. See the [installation notes](#install-cloudy).

</details>

<details>
<summary><b>Can I use Cloudy without a subscription?</b></summary>

Yes. Choose Fully local and download Qwen. The first download needs a connection. Local use requires disk space and compute on your Mac. Websites, hosted providers and remote tools have their own network requirements.

</details>

<details>
<summary><b>Which permissions do I need? Can I share just one window?</b></summary>

Foreground actions use Screen Recording, Accessibility, permission to send pointer and keyboard input, and Input Monitoring. For live voice, also allow Microphone. Enable the permissions you plan to use, then choose **Private** to restrict screen context to one window. Guide can still read the active display. For a private conversation, check the speech provider too.

</details>

<details>
<summary><b>Can I keep using my mouse? How do I stop everything?</b></summary>

Use Background for supported jobs in other apps. Ordinary foreground control can pause when you interact. Choose **Stop** from the Cloudy menu or, with Input Monitoring available, press <kbd>Esc</kbd> twice within one second to stop all tasks.

</details>

<details>
<summary><b>Why did Cloudy miss part of a sentence?</b></summary>

Check the input device, watch the level indicator and try holding the shortcut for the whole request. In a noisy room, review [speaker matching](CLOUDY.md#in-a-shared-office). Matching can reject your voice or accept another speaker. Our public speech samples do not predict accuracy in your room.

</details>

## Build on your Mac

<details>
<summary><b>Developer setup and source build</b></summary>

**Apple silicon · macOS 26 or later · Apple Command Line Tools · Swift 6.2 or later · Python 3.9 or later**

1. Clone the source for this preview or open Terminal in the unzipped [source folder](https://github.com/sonukumar-87/Cloudy/archive/refs/tags/v0.1.0-preview.1.zip).

   ```sh
   git clone --branch v0.1.0-preview.1 https://github.com/sonukumar-87/Cloudy.git
   cd Cloudy
   ```

2. Fetch the [speaker-matching model](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/App/Resources/VoiceMatch/Attribution.txt) from Hugging Face and check the project.

   ```sh
   python3 -IB tools/fetch_speaker_model.py --fetch
   python3 -IB tools/verify_project.py
   ```

3. Create `Configuration/Team.local.xcconfig` and add `DEVELOPMENT_TEAM = YOUR_TEAM_ID` with your ten-character Apple team ID. Both the app and helper use this local file. The Terminal build expects one valid Apple Development signing identity.

   ```sh
   tools/build-app --release
   open Build/Cloudy.app
   ```

Keep this developer build in the project for local downloads. To package the ad hoc preview, run `tools/package-preview` after step 2. It writes the DMG and its checksum to `.build/Distribution`.

</details>

<details>
<summary><b>Using Xcode or checking the build without a signing identity?</b></summary>

After steps 1 and 2, set your team in the same local file. Open `DesktopAssistant.xcodeproj` and run the **DesktopAssistant** scheme. Cloudy generates its Xcode project, so saving team selections in the project itself can break the next source check. For managed local downloads, use the Terminal build and keep the `LocalModels` and `LocalSpeech` folders beside `Build/Cloudy.app`.

To compile without signing, run `tools/build-app --unsigned --release`. Use a signed build for desktop permissions.

</details>

## Project

Built by [Sonu Kumar](https://www.linkedin.com/in/sonu-k-99a860354/). Inspired by [OpenAI Skydive](https://openai.com/index/meet-skydive/), [OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive), [Freefall](https://github.com/walidboulanouar/freefall) and [DeskDive](https://github.com/lymvista/DeskDive).

Original code and technical documentation are available under [MIT](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/LICENSE-MIT) or [Apache 2.0](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/LICENSE-APACHE), at your choice. Read the [license scope](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/LICENSE) for artwork and the [third-party credits](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/THIRD_PARTY.md) for adapted code, models and fonts.

[Contributing](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/CONTRIBUTING.md) · [Report a bug](https://github.com/sonukumar-87/Cloudy/issues) · [Security and privacy](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/SECURITY.md) · [Website](https://cloudy-for-mac.netlify.app/)
