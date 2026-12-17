# Cloudy releases

## [0.1.0 Preview 3](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3) · 18 December 2026

### Microphone and long requests

* Start built-in input without waiting for a slow echo processor when local speech recognition is on and spoken replies are off. Cloudy can reuse a prepared echo path when available. Direct input may pick up nearby conversations.
* Prepare the local decoder when the mic button is approached. Recording still starts only when requested.
* Avoid splitting a long request a second time when the end pause has already started.
* Retry a blank part of a long utterance once with silence at the edges. If it still fails, ask for the request again so separate fragments cannot accidentally become one instruction.

### Using two models

* Pair built-in Qwen with the Codex or API planner you selected. Turn on **Smart routing** in **Settings → Agents → Models**. It is off by default. **Local only** keeps the hosted route disabled.
* Use an exact button or quoted field edit directly in an eligible background window. Give warm Qwen only short requests or matching button labels. Route complex and visual steps to the selected planner.
* Ask the Codex planner to return the action in its final message. Show numbered menu operations and the last delivered command so the planner can check the result before repeating it.

### Displays and background tasks

* Move the current window to the main display or the only other extended display. Leave it alone if it is already on the requested screen. “Make this window smaller” requests 80% of each dimension.
* For explicit quoted text and a uniquely named empty field, skip inference and verify the field again before and after writing. Reject repeated edits to one target in a single background batch.
* Tell MCP clients that zero actions ran when a batch requested duplicate input on one control.
* Report unconfirmed local text edits when the planner returned an answer without entering any text.

### Evidence and limits

[90-minute run and raw tables](benchmarks/preview-3/README.md) · [Settings graphic](docs/cloudy-setup.png) · [Setup](docs/local-setup.md)

* The regression run passed 1,244 checks. One check requiring a user-selected still was skipped. All 22 MCP adapter and group checks passed.
* First microphone packets arrived after 1.497, 0.572 and 0.361 s on one M4 Pro Mac. Repeated speech tests used public recordings. Real voice-to-action latency remains unmeasured.
* The two-display panel passed 12 moves and resizes. A background menu check missed at minute 75 and passed on repeat. Three speech tests failed during builds and passed in a separate rerun.
* With Smart routing, Codex with `gpt-6.1-terra` finished 10 of 11 tasks and `gpt-6-luna` finished 8. Fully local finished 3 of 11. Both hosted models missed the calculator. Check calculations and formatting before relying on the result.
* The preview is ad hoc signed. Apple has not verified it. macOS may block it. The developer build includes the optional login helper.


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
