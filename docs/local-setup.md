# Cloudy local setup

In the Mac development build, choose **Welcome → Model → Fully local → Download Qwen only** for a 967 MB download. Add Stockfish later for chess. **Download Qwen and Stockfish** installs both together. Choose speech input separately in **Welcome → Voice**. For on-device recognition, click **Download Parakeet**. The model is about 670 MB plus its runtime. The installer checks the files locally before the model becomes available. Use the Python 3.12 and uv links in the panel if either tool is missing.

## Using the Mac preview

In the [DMG preview](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3), go to **Welcome → Model → Fully local**. Select **Download Qwen and Stockfish · 1.05 GB**. The exact button depends on what’s already present. The installer verifies the downloaded files and stores them under `~/Library/Application Support/Cloudy/LocalModels`. You can move Cloudy from the disk image into Applications without keeping a project folder. The two downloads use a little over 1 GB and need extra room during installation. Leave Cloudy open until the download finishes.

For an offline check, pick **Qwen3.5 0.8B · On this Mac**, leave **Local only** on and choose on-device speech. Open a sample document and ask Cloudy in Guide mode where to change the font. Voice recognition, the planner and spoken replies have separate settings. [Choosing a speech recognizer](../CLOUDY.md#choose-how-cloudy-listens)

## Using the developer build

Run these from the project root on an Apple silicon Mac with Python 3.9 or later. The installer uses the standard library. No provider account, API key or administrator access is needed.

```sh
tools/setup-local-models --download
tools/setup-local-models --check
```

This installs **Qwen3.5-0.8B Q8_0**, its matching Q8_0 vision projector and the macOS arm64 llama.cpp runtime. To include the optional chess engine, append `--with-stockfish` to both commands. To install or verify just the universal macOS chess engine, use `--stockfish-only` instead. For example, to add chess later, run `tools/setup-local-models --download --stockfish-only`.

**Only `--download` permits network access.** With no arguments the tool performs the same read-only offline check as `--check`. It never starts Cloudy, the server, the smoke script or Stockfish. Exit codes are 0 for verified, 1 for missing, invalid or failed setup and 2 for invalid arguments.

## What is installed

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

### Can I keep Qwen for easy steps and use Codex for visual tasks?

Yes. After setup, choose a hosted main model and enable [Smart routing](../CLOUDY.md#smart-routing) in **Settings → Agents → Models**. A hosted step may send window text or images. For local-only work, leave **Local only** on.

### Which engine runs Qwen?

The [built-in launcher](../tools/local-models/start) starts llama.cpp’s `llama-server`. Both Qwen variants request the Apple GPU through Metal (`--device MTL0 --gpu-layers all`) and turn on Flash Attention (`--flash-attn on`). You don’t need to install a separate inference app. An existing local server is a different option in Settings.

Qwen plans the task. [Speech recognition](../CLOUDY.md#choose-how-cloudy-listens) turns your words into text. Changing the Qwen model won’t change how Cloudy hears you.

## Choosing a model in Cloudy

Both builds offer the base model, runtime and Stockfish in **Settings → Agents → Models**. The [preview installer](../App/PackagedModelInstaller.swift) reads a manifest bundled with Cloudy. The developer build runs the Python installer above and uses its own project files. Keep that app in the project’s Build directory.

### Optional community version

The optional community installer only targets the developer build. Install the base runtime first. Quit Cloudy, then run these commands in the project root.

```sh
tools/setup-local-variant --download
tools/setup-local-variant --check
```

The [installer](../tools/setup-local-variant) pins the [community conversion](https://huggingface.co/mradermacher/Qwen3.5-0.8B-Uncensored-Final-GGUF/tree/6614f0a9e4db163e902b685539b1e4bf33d65100). It downloads two data files, the Q8_0 model and its own Q8_0 projector, about 950 MB combined, into `Build/LocalModels/Qwen/Community`. It verifies both hashes and derives a separate launcher from the verified base script. The name “Uncensored” comes from its publisher. We did not test the label or find evidence of improved task reliability.

Reopen Cloudy. Keep **Local only** on. Choose the desired **Main bar** entry in **Settings → Agents → Models**. The second model runs as `cloudy-community` on 127.0.0.1 port 18474. Both launchers enable Metal, Flash Attention, two parallel slots and a 256-token reasoning budget. Reasoning is off by default. Cloudy enables it on managed read-only window questions. The selected model preloads. Using both in one session can keep both resident until quit. The app stops the processes it launched when it exits normally. Any other locally configured server has its own networking and privacy rules.
