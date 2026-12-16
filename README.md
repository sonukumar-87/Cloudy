<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/"><img src="App/Resources/CloudMark.png" alt="Cloudy, a smiling cloud with a blue pointer" width="136"></a>
</p>

<h1 align="center">Cloudy ☁️</h1>
<p align="center">
  <strong>An open-source alternative to OpenAI Skydive for Mac.</strong><br>
  Ask Cloudy to work in another window while you keep the mouse.
</p>
<p align="center">
  <a href="#install-cloudy"><img alt="Apple silicon, macOS 26 or later" src="https://img.shields.io/badge/Apple_silicon-macOS_26%2B-abbcff?style=flat-square&amp;labelColor=25264f"></a>
  <a href="#choose-a-model"><img alt="Local and hosted models" src="https://img.shields.io/badge/models-local_%2B_hosted-b5ebda?style=flat-square&amp;labelColor=25264f"></a>
  <a href="tools/WindowMCP/README.md"><img alt="MCP over standard input and output" src="https://img.shields.io/badge/MCP-stdio-ffe4aa?style=flat-square&amp;labelColor=25264f"></a>
  <a href="LICENSE"><img alt="Original code under MIT or Apache 2.0" src="https://img.shields.io/badge/code-MIT_or_Apache--2.0-ffbfd8?style=flat-square&amp;labelColor=25264f"></a>
</p>
<p align="center">
  <a href="https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.1/Cloudy-0.1.0-preview.1-arm64.dmg"><b>Download DMG</b></a> ·
  <a href="#install-cloudy">Install</a> ·
  <a href="https://cloudy-for-mac.netlify.app/#four-moves">Film</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#cloudy-and-skydive">Compare</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#what-leaves-your-mac">Privacy</a> ·
  <a href="CLOUDY.md">Guide</a> ·
  <a href="#faq">FAQ</a> ·
  <a href="SECURITY.md">Security</a>
</p>

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#four-moves">
    <picture>
      <source media="(prefers-reduced-motion: reduce)" srcset="docs/cloudy-split-bill.webp">
      <img src="docs/cloudy-split-bill.gif" width="800" alt="Cloudy fills two spreadsheet formulas. A $54 grocery bill split between twelve friends comes to $4.50 per person.">
    </picture>
  </a>
  <br><sub>Native window demo with sample data, a scripted planner and edited timing.</sub>
  <br><a href="https://cloudy-for-mac.netlify.app/#four-moves"><b>Watch Four Moves</b> · 50 seconds with captions</a> &nbsp;·&nbsp; <a href="Website/assets/four-moves.mp4">Video</a> &nbsp;·&nbsp; <a href="Website/assets/four-moves.en.vtt">Subtitles</a>
</p>

Cloudy is a voice and screen assistant for Mac. Ask it to find a setting, explain a number on screen or play a turn in Apple Chess while you work. Choose a local model, your ChatGPT plan through Codex or a compatible API.

## Install Cloudy

[**Download the Mac preview**](https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.1/Cloudy-0.1.0-preview.1-arm64.dmg) &nbsp;·&nbsp; [Release notes](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.1) &nbsp;·&nbsp; [SHA-256](https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.1/Cloudy-0.1.0-preview.1-arm64.dmg.sha256) &nbsp;·&nbsp; [Try it in your browser](https://cloudy-for-mac.netlify.app/#try-cloudy)

**Apple silicon · macOS 26 or later · Preview 1**

> [!IMPORTANT]
> The preview has an ad hoc signature and no Apple notarization. Gatekeeper rejected it in our assessment. If macOS blocks it, see [Apple’s guidance](https://support.apple.com/en-us/102445) or [build the tagged source](#build-on-your-mac) with your own signing identity.

1. Open the DMG, drag Cloudy to **Applications**, eject the disk image and launch the installed copy.
2. Try **Welcome → Practice → Try an example**. You can start without a model or microphone.
3. Choose **Welcome → Model**. To work on-device, choose **Fully local → Download Qwen and Stockfish · 1.05 GB**. The preview keeps these optional downloads in `~/Library/Application Support/Cloudy/LocalModels`.
4. Review **Permissions** and **Shortcuts** in Welcome. Keep Cloudy open to use its shortcuts. Only a signed developer build includes the helper for reopening after quit.

## Build on your Mac

<details>
<summary><b>Developer setup and source build</b></summary>

**Apple silicon · macOS 26 or later · Apple Command Line Tools · Swift 6.2 or later · Python 3.9 or later**

1. Clone the source for this preview or open Terminal in the unzipped [source folder](https://github.com/sonukumar-87/Cloudy/archive/refs/tags/v0.1.0-preview.1.zip).

   ```sh
   git clone --branch v0.1.0-preview.1 https://github.com/sonukumar-87/Cloudy.git
   cd Cloudy
   ```

2. Fetch the [speaker-matching model](App/Resources/VoiceMatch/Attribution.txt) from Hugging Face and check the project.

   ```sh
   python3 -IB tools/fetch_speaker_model.py --fetch
   python3 -IB tools/verify_project.py
   ```

3. Create `Configuration/Team.local.xcconfig` and add `DEVELOPMENT_TEAM = YOUR_TEAM_ID` with your ten-character Apple team ID. Both the app and helper use this local file. The Terminal build expects one valid Apple Development signing identity.

   ```sh
   tools/build-app --release
   open Build/Cloudy.app
   ```

Keep this developer build in the project for local downloads. To reproduce the ad hoc preview instead, run `tools/package-preview` after step 2. It writes the DMG and its checksum to `.build/Distribution`.

</details>

<details>
<summary><b>Using Xcode or checking the build without a signing identity?</b></summary>

After steps 1 and 2, set your team in the same local file. Open `DesktopAssistant.xcodeproj` and run the **DesktopAssistant** scheme. Cloudy generates its Xcode project, so saving team selections in the project itself can break the next source check. For managed local downloads, use the Terminal build and keep the `LocalModels` and `LocalSpeech` folders beside `Build/Cloudy.app`.

To compile without signing, run `tools/build-app --unsigned --release`. Use a signed build for desktop permissions.

</details>

## How it works

1. **Ask.** Hold <kbd>Control</kbd> + <kbd>Space</kbd> to speak, then release. Tap to type. If the shortcut is taken, use the one shown in Welcome.
2. **Choose how much to hand over.** Automatic can act. Guide points while you click. Background handles supported work in another app. Private limits the screen context to a window you choose.
3. **Watch the result.** Cloudy can use the app’s own menu shortcuts. For a desktop task the model gets a fresh picture, focused-window text and feedback on the previous step. You can ask a follow-up or say “After this, open Notes.”
4. **Take over.** Say “Hold on” to pause or “Continue” to resume. Choose **Stop** in the menu or press <kbd>Esc</kbd> twice within one second with Input Monitoring enabled.

## Try it

[![Choose a model, speak a task and keep working in another window.](Website/assets/cloudy-guide.webp)](https://cloudy-for-mac.netlify.app/#how-it-works)

| Say or type | What Cloudy does |
| --- | --- |
| “Where do I change the font?” | In **Guide**, Cloudy points and explains. You click. |
| “Put this window on the left half.” | With Chrome in front, **Automatic** moves the window and checks its position. |
| “Open a new tab.” | With Chrome active, Cloudy looks up the current menu shortcut and checks the tab change where possible. |
| “Explain this number.” | Ask Cloudy to circle or underline the relevant part of the screen. The annotation leaves the document unchanged. |
| “Play chess while I work.” | Use a standard computer game with English labels in Apple Chess and [install Stockfish](docs/local-setup.md). Say “Go faster” to shorten its search or “After this, open Notes” to queue a follow-up. |

### Background agents

Cloudy can work in up to four supported apps at once. You can keep writing in the front window while a separate agent handles a turn in Apple Chess. Say “Go faster” to change its pace or “After this, open Notes” to queue the next job. [See a staged chess example](docs/work-while-you-play.gif).

For a task started in **Settings → Agents**, choose **Use with main bar** on that window before giving it voice controls. Otherwise, use **Window tasks** to pause, resume or stop it.

**Background** needs a supported, visible window on the current desktop. Leave it open and unminimized. Two tabs in the same browser process cannot run as separate background workers. [Work modes and limitations](CLOUDY.md#choose-a-work-mode)

## Choose a model

<p align="center">
  <a href="Website/assets/cloudy-settings.webp"><img src="Website/assets/cloudy-settings.webp" width="540" alt="The full Cloudy settings window, including its mascot and model selector"></a>
</p>

| Planning option | What you need | What we checked |
| --- | --- | --- |
| **Fully local** | [Qwen3.5 0.8B Q8_0](docs/local-setup.md) with a vision projector and [llama.cpp on Metal](docs/local-setup.md#which-engine-runs-qwen). No API key. | [Two sets of 30 checks](BENCHMARKS.md#local-recheck-on-december-17), including image, text and two-step tasks. |
| **ChatGPT plan** | A [Codex CLI](https://developers.openai.com/codex/cli/) signed in with ChatGPT. | [GPT-6.1 Terra](benchmarks/turns-terra.csv) completed four controlled scenarios through the CLI. Model availability varies by account. |
| **Existing local server** | An OpenAI-compatible endpoint such as Ollama, LM Studio or llama.cpp. | Use **Fetch models**, then check image support. We have not benchmarked every server or model. |
| **API key** | OpenAI or a compatible hosted provider. Presets include OpenRouter, Gemini, Groq and DeepSeek. | Compatibility depends on the endpoint, streaming and vision support. Provider fees can apply. |

To change the Codex model, select **ChatGPT plan** and go to **Settings → General → Codex model**. Keep **Account default** or select a model that handles text and images. To connect a hosted service, open **Agents → Models → Other providers**. Choose **Allow hosted providers** if prompted, then **Add model**. Finish active work and stop listening before switching.

### Live voice and replies

| Task | On this Mac | Hosted |
| --- | --- | --- |
| Listen | Apple Speech or optional [Parakeet v3](CLOUDY.md#choose-how-cloudy-listens). English uses Parakeet automatically when installed. | **GPT Live · API** can stream speech to OpenAI with separate consent and billing. |
| Speak | Turn on **Speak brief replies** and choose **System voice**. | [Hosted speech settings](CLOUDY.md#hearing-cloudys-replies) are separate from the planner. |

Codex sign-in covers planning through that CLI. Speech API calls are billed separately.

## What leaves your Mac

| Your choice | Where the work goes |
| --- | --- |
| Built-in Qwen, on-device speech and system voice | AI processing stays on this Mac after setup. The initial downloads need a connection. Opening a website or using a connected app still uses its service. |
| ChatGPT plan or a hosted model | The planner receives the request and applicable screen context. Hosted transcription and spoken replies have their own switches. |
| Private mode | The chosen window supplies the screen context. The selected providers still apply. Check the microphone destination separately. |
| A local server or an MCP client | The server or client can forward what it receives. Only connect software you trust. |

Turn off **Save task history** under **Settings → General → Advanced model settings** to keep a new foreground task’s journal in memory. Earlier saved tasks stay intact. This does not change what a provider receives.

[Screen context](CLOUDY.md#what-the-agent-sees) · [Speech and speaker matching](CLOUDY.md#in-a-shared-office) · [Storage and limits](CLOUDY.md#storage-and-limits)

## Connect an MCP client

Choose **Automatic** or **Background** in **Settings → General → How Cloudy helps**. In **Settings → Agents → MCP**, pick a window and choose **Connect MCP… → Create session**. Copy the configuration beside that window into your client. A client can observe the shared window and act on its controls. Disconnect it when you finish.

For more than one app, create a session per window. Under **Window tasks**, choose **Connect 2 windows to one client…**, review the selected windows and choose **Copy combined configuration**. The number follows your active shares. Both adapters need Python 3.9 or later from Apple’s Command Line Tools or Xcode. The combined tools also require Node 20 or later. [Detailed setup](CLOUDY.md#connect-an-mcp-client) · [Tool behavior](tools/WindowMCP/README.md)

## Cloudy and Skydive

Both let you speak or type, ask where a control is and request an action. Cloudy gives you some extra choices about where that work happens.

| What matters to you | Cloudy | OpenAI Skydive |
| --- | --- | --- |
| **Run without a model account** | Choose Fully local and download Qwen. Use on-device speech or type offline. | Available through the ChatGPT Mac app on eligible plans. |
| **Choose the model** | Pick a local model, an available Codex model or a compatible API provider. | OpenAI manages the service. Its setup guide lists no local model or bring-your-own-key option. |
| **Choose what to share** | Private mode takes context from one selected window. The built-in Qwen model runs on your Mac. A custom server can forward requests. | OpenAI describes a live desktop video feed during use. Its documentation says the app’s video and audio are not retained. |
| **Keep working** | Up to four supported background windows in separate app processes. Foreground actions can still pause when you take over. | Moving your pointer or typing can pause a task. Some actions may continue. |
| **Extend it** | Build the Swift source, inspect tests, or share a selected window with a trusted MCP client. | Skydive ships as a ChatGPT feature. The public setup guide describes use in the Mac app. |

Based on OpenAI’s [Mac guide](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac) and [launch article](https://openai.com/index/meet-skydive/), checked December 17, 2026. This is an independent project. We haven’t run a head-to-head speed test against Skydive.

## Benchmarks

A shortcut can skip a model call. A planning task may need several screen reads. These results come from one M4 Pro Mac. Compare timings within a row.

| Test | Earlier | Recheck | What the clock measures |
| --- | ---: | ---: | --- |
| Chrome tab change | — | **104 ms** | Final text to verified tab change, median of 15 native operations. |
| Local Qwen | 67 ms | **75 ms** | Warm simulated task to first accepted press, median of five launches in each set. |
| Local Qwen | 343 ms | **415 ms** | Same task through the final verified state. |
| Codex with GPT-6.1 Terra | 3,365 ms | **2,054 ms** | First accepted press in one run per version. |
| Codex with GPT-6.1 Terra | 8,141 ms | **5,730 ms** | Same task through completion. |

The second local series was slower on this task. Both sets passed 30 of 30 checks. Codex was tested separately, once per version. These times exclude speaking and transcription. Model startup and complex screens can take seconds.

**Four windows at once.** Eleven of twelve signed test runs finished. One timed out opening a test window. With two planners running locally, the built-in Qwen option took a median 525 ms to act and 1,075 ms to verify the change. [All background trials](BENCHMARKS.md#four-windows-one-foreground-app)

[Methods and failures](BENCHMARKS.md) · [Native tabs](benchmarks/chrome-tab.csv) · [Local first set](benchmarks/turns-local.csv) · [Local recheck](benchmarks/turns-local-recheck.csv) · [Earlier Codex](benchmarks/terra.csv) · [Codex recheck](benchmarks/turns-terra.csv)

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

## Project

Built by [Sonu Kumar](https://www.linkedin.com/in/sonu-k-99a860354/). Inspired by [OpenAI Skydive](https://openai.com/index/meet-skydive/), [OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive), [Freefall](https://github.com/walidboulanouar/freefall) and [DeskDive](https://github.com/lymvista/DeskDive).

Original code and technical documentation are available under [MIT](LICENSE-MIT) or [Apache 2.0](LICENSE-APACHE), at your choice. Read the [license scope](LICENSE) for artwork and the [third-party credits](THIRD_PARTY.md) for adapted code, models and fonts.

[Contributing](CONTRIBUTING.md) · [Report a bug](https://github.com/sonukumar-87/Cloudy/issues) · [Security and privacy](SECURITY.md) · [Website](https://cloudy-for-mac.netlify.app/)
