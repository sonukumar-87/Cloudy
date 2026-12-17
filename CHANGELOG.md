# Cloudy releases

## [0.1.0 Preview 2](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.2) · 17 December 2026

### Voice

* Add an optional whisper reference alongside your normal voice. Cloudy keeps both in the local Keychain. You can remove the whisper separately.
* Prepare the built-in audio path while the engine is stopped. Load local speech components when the bar appears after permission. Starting a mic session still requires a user action.
* Recover quiet, short replies after a pause. Retry empty local recognition once. Keep steady room noise from holding a completed request open.

### Desktop

* Route explicit browser searches directly. Prefer menu shortcuts for new tabs and check the result before repeating a click.
* Use accessibility labels for unambiguous controls. Standalone drawings can skip a screenshot. For a drawing anchored to screen content, Cloudy still needs the target.
* Reuse Stockfish between Apple Chess moves. Clear interrupted work and keep separate window jobs independent.

### What we measured

On one M4 Pro, median Stockfish planning fell from **189 to 60 ms** in Faster and **267 to 140 ms** in Normal. This covers the move decision only. On 24 short speech clips, warm Parakeet took **79 ms** per clip at the median. Whisper large-v3-turbo took **488 ms** and made one fewer word error. Actual mic startup and time to first action vary. [Benchmark details](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.2/BENCHMARKS.md)

### Installing the preview

Use the Apple silicon DMG on macOS 26 or later. Quit Cloudy before replacing it. Apple hasn’t verified this preview. macOS may block it. The login helper requires a signed source build. Optional recognition and planning models install separately. [Installation and source build](README.md#install-cloudy)

## [0.1.0 Preview 1](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.1)

First Apple silicon preview with voice and typed requests, desktop actions, local model setup and the window helper for MCP.
