# Local voice input on Windows and Linux

Cloudy transcribes microphone input with NVIDIA Parakeet TDT 0.6B v3 on the CPU. The module delivers final text to the caller. It has no command execution, text generation, network transcription, audio playback, recordings or transcript logs.

## Set up the runtime

The module and its unit tests use Python 3.10+ and the standard library. Listening needs four optional Python packages. They load only on demand. Use compatible wheels for the target Python and OS. The following versions are source references for the requirements maintainer.

| Package | Purpose and upstream source | License |
| --- | --- | --- |
| sounddevice | [0.5.5 input stream example](https://github.com/spatialaudio/python-sounddevice/blob/528c482c65342bbc3a86ee249101003e7fac0911/examples/rec_unlimited.py) and [stream implementation](https://python-sounddevice.readthedocs.io/en/0.5.5/_modules/sounddevice.html) | [MIT](https://github.com/spatialaudio/python-sounddevice/blob/528c482c65342bbc3a86ee249101003e7fac0911/LICENSE) |
| numpy | [Float32 arrays and per-window energy](https://github.com/numpy/numpy/blob/v2.5.5/numpy/_core/multiarray.py) | [BSD-3-Clause](https://github.com/numpy/numpy/blob/v2.5.5/LICENSE.txt) |
| onnx-asr | [0.13.0 model loader](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/src/onnx_asr/loader.py), [offline resolution](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/src/onnx_asr/resolver.py) and [NumPy recognition](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/src/onnx_asr/adapters.py) | [MIT](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/LICENSE) |
| onnxruntime | [CPU session and telemetry controls](https://github.com/microsoft/onnxruntime/blob/v1.32.0/onnxruntime/__init__.py) | [MIT](https://github.com/microsoft/onnxruntime/blob/v1.32.0/LICENSE) |

- For parity with the Mac build, use Python 3.12. The Mac uses onnx-asr 0.13.0, NumPy 2.5.5 and ONNX Runtime 1.32.0.
- [onnx-asr 0.13.0 requires Python 3.11+](https://github.com/istupakov/onnx-asr/blob/v0.13.0/pyproject.toml). For Python 3.10 use [0.12.0](https://github.com/istupakov/onnx-asr/blob/v0.12.0/pyproject.toml), which also supports [local loading](https://github.com/istupakov/onnx-asr/blob/v0.12.0/src/onnx_asr/resolver.py), with compatible [NumPy](https://pypi.org/project/numpy/2.2.6/) and [CPU runtime](https://pypi.org/project/onnxruntime/1.23.2/) wheels. The package manager handles transitive dependencies.
- Windows sounddevice wheels include [PortAudio](https://github.com/PortAudio/portaudio/blob/v19.7.0/LICENSE.txt). Linux may need the distribution's PortAudio runtime, often called `libportaudio2`. See [sounddevice installation](https://python-sounddevice.readthedocs.io/en/0.5.5/installation.html). Allow microphone input for the process in the OS.

## Install the model

From `Portable` with the target Python environment active, run `python -m cloudy_portable.voice` to check package and model presence. This does not start capture, hash the weights, load the model or use the network.

Only the explicit command below contacts Hugging Face and its HTTPS download hosts. It fetches roughly 670 MB on a clean installation and does not install packages or start recognition.

```sh
python -m cloudy_portable.voice --install-model
```

| Platform | Model directory |
| --- | --- |
| Windows | `%LOCALAPPDATA%\Cloudy\LocalSpeech\parakeet-v3-int8` |
| Linux | `$XDG_DATA_HOME/Cloudy/LocalSpeech/parakeet-v3-int8`, defaulting to `~/.local/share/Cloudy/LocalSpeech/parakeet-v3-int8` |

The Mac setup revision `36f28a2` disappeared from [upstream history](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/commits/main). Cloudy uses [revision 676e7df](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/tree/676e7dfc730a954fba4463b3c03611ab513fa273) from the same converter. The [revision change report](https://github.com/walidboulanouar/freefall/issues/1720) documents why the latest weights differ. All four SHA-256 values in `voice.py` match `tools/setup-local-speech`.

- [config.json](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/config.json) and [vocab.txt](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/vocab.txt)
- [encoder-model.int8.onnx](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/encoder-model.int8.onnx) and [decoder_joint-model.int8.onnx](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/decoder_joint-model.int8.onnx)

The installer skips verified files and checks each temporary download before atomic replacement. Rerun the same command after an interruption. An offline deployment can provision the same four files directly. Keep this dedicated directory free of links and other files. The first load checks all four digests again. A missing or invalid model stops startup without fetching anything.

[NVIDIA Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), © NVIDIA, is licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). [Ilya Stupakov's ONNX conversion](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx) supplies the quantized weights and associated files. Cloudy leaves them unchanged. No upstream implementation is vendored.

## Integrate with Cloudy

- Leave the microphone stopped when voice is disabled. Constructing it, checking `is_running`, calling `stop()` and running `doctor()` require no optional imports or device access. Only call `devices()` when the user needs the picker.
- `doctor() -> dict[str, str]` reports presence under `sounddevice`, `numpy`, `onnx-asr`, `onnxruntime` and `model`. It returns no paths, device labels or exception details. A present package can still lack a native library. Startup reports an unavailable runtime separately from missing or damaged model files.
- `devices() -> list[tuple[int, str]]` returns the current input indices and display names. An empty list can mean there is no available input or PortAudio could not initialize. Refresh the list before selecting a device. Device labels belong in the picker only.
- Construct `Microphone(on_text, on_status, on_level, device=None, *, text_callback_for_turn=None)`. The default resolves at stream open. An explicit index stays on that device, including format retries. Changing the selection requires stopping the old instance and constructing another. The module never changes OS or sounddevice defaults.
- `start()` returns immediately. `is_running` includes model preparation and waiting for input. Repeated starts while running do nothing. Reuse the instance to keep the model warm between turns and restarts.
- In continuous mode the optional `text_callback_for_turn` factory runs on the capture thread at the first voiced frame. For push-to-talk it runs synchronously on the caller's thread at press time. Return a function that accepts the joined text and uses the selected mode. Read thread-safe state without calling Tk. This callback replaces `on_text` for that turn, including across multiple decode jobs.
- Callbacks are serialized on background workers. Return quickly and dispatch UI updates on the UI thread. `on_level` receives a float from 0 to 1 about 20 times a second. `on_text` receives one nonempty final per recognized turn, including repeated identical requests. Check `is_running` to distinguish a recoverable warning from a stopped session.
- `stop()` cancels unfinished work, drops queued input and waits up to 500 ms total for the workers. It emits no final text or stop event. Reset the meter in the caller. An existing native call or callback can finish later. Old workers cannot dispatch further events. Discard previously queued UI updates when switching sessions.

## Optional local push-to-talk

Use the same `Microphone` instance and callbacks. The voice module provides the API only. The caller owns the press and release events.

- On press, call `token = mic.begin_push_to_talk()`. Keep the opaque token until key-up. A busy mic returns `None`, including during continuous listening, a held press or pending recognition. Ignore repeated key-down events so they cannot overwrite a valid token.
- On release, call `mic.end_push_to_talk(token)` once. It returns `True` for an accepted release and `False` for an absent, stale or repeated press. Acceptance means recognition is pending. It does not guarantee text.
- On cancellation, focus loss or closing the app, invalidate the caller's session and call `mic.stop()` for the owned press. Stop discards unfinished input. It does not commit the hold.

Capture starts in parallel with local model preparation so the first words survive a cold load. Wait for **Listening** on an active input. A tap released before capture yields a no-audio message. Pauses stay inside one hold. Key-up drains only the samples already reported available by the driver and closes the device before inference. Audio that the driver has yet to report at release can fall outside the hold. The module never reconnects during a hold.

**Transcribing push-to-talk.** signals that capture ended. A success delivers one text callback followed by **Push-to-talk finished.** Silence, insufficient speech, a blank result, a capture error or a decoder failure instead produces a terminal status without text. A hold is limited to 120 seconds. A 30-second deadline after release rejects stalled results, even if a native operation finishes later. No partial turn is sent on timeout. Use shorter holds on slower devices.

Queue events in order with a caller-owned session identifier. A successful final may already be queued when `is_running` becomes false. Accept it for the matching, uncancelled session before processing its completion status. Discard stale events after a stop or replacement. Reset the meter on release and completion.

## Microphone readiness and recovery

In continuous mode the model loads before capture starts. **Listening** appears after the first complete, finite input frame with a nonzero signal. That frame also goes through speech detection. A noise gate can hold the signal at exactly zero until you speak. After two seconds of digital silence Cloudy displays a warning and keeps the stream open. Check the mute switch and selected input. A returning signal restores **Listening** automatically.

Continuous mode allows 60 seconds for local model verification and loading. Each piece has 15 seconds from submission, including time in the queue, for recognition. Idle listening has no recognition deadline. A timeout stops capture, clears the queue and reports **Local recognition timed out.** Cloudy checks the deadline again before delivering text, drops late results and discards the stalled model when the native call returns.

Continuous input and push-to-talk share one recognition worker at a time across microphone instances. A native operation can outlive cancellation. One restart can wait up to five seconds for it to return. Further attempts report a busy session. Once it returns, choose **Listen** or start a fresh hold. Cloudy never replays discarded audio. If a native call never returns, restart the app.

If an active continuous stream delivers no frames for two seconds at startup or while idle, Cloudy can reconnect **once per listening session**. It shows **No microphone signal. Reconnecting to the same input.** while it closes the old stream. It checks the original input index, name, host API, channel capacity and default rate again, then tries only the previously working format. Even a system default stays pinned to the original index. The new stream starts with empty audio buffers and must deliver a valid nonzero frame before **Listening** returns.

Stopping cancels recovery. Cloudy stops without retrying if the input is unknown or changed, if a phrase may have started, or if recognition is unfinished. An inactive stream, partial or malformed input, overflow, failed reconnect or second stall also stops capture and discards pending recognition. Check the app for any action already sent, then choose **Listen** to restart. Cloudy never replays an interrupted phrase. A new capture waits up to five seconds for the prior input to close, including after a device change.

Capture tries 16 kHz, the reported input rate, 48 kHz and 44.1 kHz on the same device. The opened stream's actual supported rate goes to onnx-asr for local resampling. Cloudy tries up to eight input channels, then stereo and mono where available. Each frame uses the strongest channel so an unused first port or opposite channel polarities cannot silence a working input.

## Continuous speech boundaries

Both modes can learn a quiet background from 120 ms of steady input. This lets a soft first command and repeated commands stand out even when they are only twice as loud as the room. A flat low signal at startup becomes the baseline. The minimum energy and duration requirements still apply. Energy alone cannot distinguish speech from all music or changing background noise. Wait for a brief quiet interval before speaking in a new session.

The adaptive energy gate keeps up to 180 ms of pre-roll. Six voiced windows in 80 ms establish onset, allowing brief gaps between fast syllables. A turn still needs 120 ms of voiced input. Short turns end after 300 ms of quiet (the Mac's 295 ms rounded up). After 2.5 seconds of voiced input, a 1.25 second pause allows for a breath. Requests separated by shorter pauses can be grouped together. This policy uses acoustic timing only. It has no Mac caption previews or language-specific command parser.

Long turns split for inference near a low-energy point between seven and nine seconds. Only a real endpoint releases the joined result. Capture continues during inference. The pending queue holds 12 pieces and a turn can contain up to 32 decoded pieces. Both modes ignore punctuation-only results and common standalone noise tags such as `[BLANK_AUDIO]` and `(coughing)`. Bracketed text inside a request is preserved.

An empty multipart segment, a full queue, an overlong turn or a transient decoder error skips the affected request. Listening continues, and the next request starts with no text from the skipped turn. A blank single turn produces no callback. Three consecutive decoder errors stop the session and clear the model so that the next start reloads it. Lost microphone input or an unavailable device also stops the session.

## Offline checks

From `Portable`, run `python3.12 -IB -m unittest discover -s tests -p 'test_voice*.py'` for the voice and headless session tests. They use scalar levels, counts and mocked states. They never generate audio, open a device, load weights or download files. Hardware latency and transcription accuracy require separate validation on Windows and Linux.
