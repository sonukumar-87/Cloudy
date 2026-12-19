# Cloudy local setup

[Preview 5](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.5) runs on Mac, Windows and Linux. Start with a keyboard. The planner decides what to do. Speech recognition turns audio into text, and the reply voice reads short updates. You can choose each separately.

## Verify your download

| Desktop | App | Matching SHA-256 file |
| --- | --- | --- |
| Apple silicon · macOS 26+ | [Cloudy-0.1.0-preview.5-arm64.dmg][mac-download] | [DMG.sha256][mac-sha] |
| Windows x64 | [Cloudy-0.1.0-preview.5-windows-x64.exe][windows-download] | [EXE.sha256][windows-sha] |
| Linux x64 | [Cloudy-0.1.0-preview.5-linux-x64.tar.gz][linux-download] | [tar.gz.sha256][linux-sha] |

Save the app and its matching checksum together. In that folder, run the pair of commands for your platform. Compare the two 64-character hashes, ignoring letter case. If they differ, stop and download both files again from the same release.

**Mac**

```sh
shasum -a 256 Cloudy-0.1.0-preview.5-arm64.dmg
cat Cloudy-0.1.0-preview.5-arm64.dmg.sha256
```

**Windows PowerShell**

```powershell
Get-FileHash -Algorithm SHA256 .\Cloudy-0.1.0-preview.5-windows-x64.exe | Select-Object -ExpandProperty Hash
Get-Content .\Cloudy-0.1.0-preview.5-windows-x64.exe.sha256
```

**Linux**

```sh
sha256sum Cloudy-0.1.0-preview.5-linux-x64.tar.gz
cat Cloudy-0.1.0-preview.5-linux-x64.tar.gz.sha256
```

## Windows and Linux

**Windows** users can run the unsigned EXE directly on an unlocked desktop. **Linux** users should extract the entire archive into a fresh folder and keep its contents together.

```sh
tar -xzf Cloudy-0.1.0-preview.5-linux-x64.tar.gz
./Cloudy/Cloudy
```

Ubuntu 24.04 with X11 is the tested Linux target. Wayland supports app and link launches, web searches, drawings in Cloudy and text guidance. Where supported, a ScreenCast portal lets you pick one window for a [Guide snapshot](../Portable/README.md#window-images). Use X11 for foreground input and window movement. [Desktop requirements and limits](../Portable/README.md#run-a-request)

1. **Try a local command.** Keep **Native**, select **Guide only**, type **Open calculator** and press **Enter**. Switch to **Act** and resubmit to request the launch. Built-in commands need no model or API key. Websites and searches still use the browser.
2. **Add a local planner if needed.** Start [Ollama](https://ollama.com/download) and install a local model, for example with `ollama pull qwen3-vl:2b`. Choose **Set up → Planner → Ollama → Use Ollama**. Select **Find models** and choose the installed ID. On Wayland, select **Guide only** first. This uses Ollama directly. Smart routing is available only on Mac.
3. **Add local speech if needed.** The standalone apps bundle optional speech libraries. Choose **Set up → Listening → Download / verify Parakeet** for the separate model download of about 670 MB. With Cloudy in front and continuous listening off, hold **F8**, speak and release to submit. **System** replies use an installed Windows voice or `espeak-ng` on Linux. Linux audio may need `libportaudio2`.

On **Windows**, the **Download page** and **Ollama docs** buttons work only if Cloudy recognizes your default HTTPS browser as Chrome, Edge or Firefox. If either button fails, enter the address Cloudy shows in any browser. For [website and search requests](../Portable/README.md#open-a-website-or-search-the-web), you can name a supported browser directly, for example **Open example.org in Edge**.

[Windows and Linux setup](../Portable/README.md) covers microphone selection, local model folders, provider configuration and running the source with Python 3.12.

## Using the Mac preview

Open the verified DMG, drag **Cloudy** to Applications, eject the disk image and open that copy. The preview is ad hoc signed and unnotarized. If macOS blocks it, see [Apple’s guidance](https://support.apple.com/en-us/102445).

1. In **Welcome → Model → Fully local**, choose **Download Qwen only** (967 MB) or **Download Qwen and Stockfish** (1.05 GB together). You can add Stockfish later for chess. The button reflects the components still missing. Leave Cloudy open until verification finishes. The DMG copy stores these files under `~/Library/Application Support/Cloudy/LocalModels`.
2. In **Welcome → Permissions**, review Screen Recording, Accessibility, pointer and keyboard control, and Input Monitoring. macOS groups pointer and keyboard control under Accessibility. Review **Shortcuts** and keep Cloudy open while using them.
3. For an offline check, select **Qwen3.5 0.8B · On this Mac** with **Local only** enabled. Open a sample document and ask in **Guide** where to change the font. Built-in Qwen runs without a provider account or hosted planner charges.

### Local speech on Mac

For voice input, allow microphone access in **Welcome → Voice**. Choose an installed **Apple Speech** language or install Python 3.12 and uv using the links under **Python 3.12 and uv required**. Then select **Download Parakeet**. The model is about 670 MB plus the runtime. The DMG copy stores both under `~/Library/Application Support/Cloudy/LocalSpeech`. **Automatic** uses installed Parakeet for English and Apple Speech otherwise. Select **System voice** for local spoken replies.

For a developer build, the speech installer uses `Build/LocalSpeech`. See the [Mac voice guide](../CLOUDY.md#choose-how-cloudy-listens) for manual installation and verification commands for each build.

### Smart routing on Mac

1. Install or repair **built-in Qwen** under **Settings → Agents → Models → Fully local**. Smart routing does not download it.
2. Choose a hosted main planner that accepts images. Select **ChatGPT plan** for the Codex CLI signed in with an eligible account, **OpenAI API key**, or a compatible hosted vision model under **Other providers**. Check the main bar selection and finish any sign-in. **Local only** must be off.
3. Finish active tasks and stop listening. In **Settings → Agents → Models**, turn on **Smart routing**. Check the pairing shown beside Qwen. The switch leaves your main planner and speech choices in place.

Cloudy can run exact shortcuts directly. When Qwen is ready it can interpret short requests or pick among named controls. Steps completed locally have no hosted planner charge and can save tokens. If Qwen is unavailable or uncertain, the main planner can handle even a short request. Visual tasks and verification can still send the request, window text or screenshots to that provider. Codex account limits and API pricing depend on the chosen service. [Routing examples](../CLOUDY.md#smart-routing)

For local planning throughout, enable **Local only** in **Settings → Agents → Models → Advanced model settings**. Smart routing then stays inactive. Use on-device speech and replies as well. Websites and connected apps can still access the network.

## Using the developer build on Mac

Run these from the project root on an Apple silicon Mac with Python 3.9 or later. The installer uses the standard library. No provider account, API key or administrator access is needed.

```sh
tools/setup-local-models --download
tools/setup-local-models --check
```

This installs **Qwen3.5-0.8B Q8_0**, its matching Q8_0 vision projector and the macOS arm64 llama.cpp runtime. To include the optional chess engine, append `--with-stockfish` to both commands. To install or verify just the universal macOS chess engine, use `--stockfish-only` instead. For example, to add chess later, run `tools/setup-local-models --download --stockfish-only`.

**Only `--download` permits network access.** With no arguments the tool performs the same read-only offline check as `--check`. It never starts Cloudy, the server, the smoke script or Stockfish. Exit codes are 0 for verified, 1 for missing, invalid or failed setup and 2 for invalid arguments.

## What is installed on Mac

| Selection | First download | Destination beside `Build/Cloudy.app` |
| --- | ---: | --- |
| Qwen (default) | 967,143,407 bytes | `Build/LocalModels/Qwen/` |
| Stockfish 19 (optional) | 82,323,876 bytes | `Build/LocalModels/Stockfish-19/` |

Allow space for temporary archives and staged replacements. A clean install of both needs about 1.2 GB during setup. Existing verified files are reused. Direct HTTPS access to Hugging Face, GitHub and their file hosts is needed for missing downloads. The installer uses no proxy or login configuration.

- [Qwen base](https://huggingface.co/Qwen/Qwen3.5-0.8B/tree/2fc06364715b967f1860aea9cf38778875588b17) and [ggml-org conversion](https://huggingface.co/ggml-org/Qwen3.5-0.8B-GGUF/tree/1c0b5292de5ccd62235595d1557c0d70d46c3d9d) use [Apache 2.0](../tools/local-models/licenses/Qwen3.5-Apache-2.0.txt). Both GGUF files come from that exact conversion revision.
- [llama.cpp b13368](https://github.com/ggml-org/llama.cpp/releases/tag/b13368) ships under [MIT](../tools/local-models/licenses/llama.cpp-MIT.txt). The installer keeps the server, ten libraries, their relative links and the licence.
- [Stockfish sf_19](https://github.com/official-stockfish/Stockfish/releases/tag/sf_19) supplies `stockfish-macos-universal` and its GPLv3 `Copying.txt`. The engine digest matches [Cloudy’s check](../App/LocalChess.swift).

## Verification and recovery

The [installer](../tools/setup-local-models) verifies byte counts and SHA-256 before opening an archive. It copies only the selected regular members and builds relative library links locally. The [checked-in manifest](../tools/local-models/SHA256SUMS) pins 16 Qwen payload files. Separate hashes pin the manifest itself, `start` and `smoke`. A full check covers 19 Qwen hashes, 18 link targets, executable permissions and optionally two Stockfish hashes.

Rerun the same `--download` command to repair missing or mismatched files. Each component is staged inside `Build/LocalModels` and verified before installation. A new directory is renamed into place. Repairs replace individual managed files and can overwrite local edits. Interrupted downloads restart from scratch. Unrelated files, old partial transfers and cache contents are ignored. The repository contains only the installer and text templates for these components.

[Cloudy’s local server manager](../App/LocalModelServer.swift) uses Application Support for the preview and the adjacent `Build` directory for the Terminal build. The launcher requires Metal and `/usr/bin/sandbox-exec`. It runs `cloudy-qwen` offline on `127.0.0.1:18473` and denies outbound connections. Other local processes can use that port without authentication. The offline file check cannot test port availability, macOS execution permissions beyond executable bits, or model responses.

### Which engine runs Qwen?

The [built-in launcher](../tools/local-models/start) starts llama.cpp’s `llama-server`. Both Qwen variants request the Apple GPU through Metal (`--device MTL0 --gpu-layers all`) and turn on Flash Attention (`--flash-attn on`). You don’t need to install a separate inference app. An existing local server is a different option in Settings.

Qwen plans the task. [Speech recognition](../CLOUDY.md#choose-how-cloudy-listens) turns your words into text. Changing the Qwen model won’t change how Cloudy hears you.

## Choosing a model in Cloudy

Both Mac builds offer the base model, runtime and Stockfish in **Settings → Agents → Models**. The [preview installer](../App/PackagedModelInstaller.swift) reads a manifest bundled with Cloudy. The developer build runs the Python installer above and uses its own project files. Keep that app in the project’s Build directory.

### Optional community version

The optional community installer only targets the developer build. Install the base runtime first. Quit Cloudy, then run these commands in the project root.

```sh
tools/setup-local-variant --download
tools/setup-local-variant --check
```

The [installer](../tools/setup-local-variant) pins the [community conversion](https://huggingface.co/mradermacher/Qwen3.5-0.8B-Uncensored-Final-GGUF/tree/6614f0a9e4db163e902b685539b1e4bf33d65100). It downloads two data files, the Q8_0 model and its own Q8_0 projector, about 950 MB combined, into `Build/LocalModels/Qwen/Community`. It verifies both hashes and derives a separate launcher from the verified base script. The name “Uncensored” comes from its publisher. We did not test the label or find evidence of improved task reliability.

Reopen Cloudy. Keep **Local only** on. Choose the desired **Main bar** entry in **Settings → Agents → Models**. The second model runs as `cloudy-community` on 127.0.0.1 port 18474. Both launchers enable Metal, Flash Attention, two parallel slots and a 256-token reasoning budget. Reasoning is off by default. Cloudy enables it on managed read-only window questions. The selected model preloads. Using both in one session can keep both resident until quit. The app stops the processes it launched when it exits normally. Any other locally configured server has its own networking and privacy rules.

[mac-download]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-arm64.dmg
[mac-sha]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-arm64.dmg.sha256
[windows-download]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-windows-x64.exe
[windows-sha]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-windows-x64.exe.sha256
[linux-download]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-linux-x64.tar.gz
[linux-sha]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-linux-x64.tar.gz.sha256
