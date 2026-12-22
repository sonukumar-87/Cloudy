# Voice on Windows and Linux

**Start with Parakeet v3 · Recommended and spoken replies Off.** These are the defaults. Parakeet recognizes speech on your CPU without an API key. Typing works without any voice setup.

## Before you start

Use [Python 3.12 with Tk](../README.md#set-up-python-312) in a graphical session. Open a terminal in the source tree’s `Portable` folder or the extracted ZIP’s `Cloudy-Portable` folder. Activate the virtual environment you use for Cloudy.

| Platform | Microphone and playback | **System** replies |
| --- | --- | --- |
| Windows | Allow desktop apps to use the microphone. The Windows `sounddevice` wheels include PortAudio. Select a working default output device for GPT replies. | Windows PowerShell and an installed SAPI voice. |
| Linux | Allow mic access in the desktop session. Install the distribution’s PortAudio runtime if needed, often `libportaudio2`. Check the default output for GPT replies. | Install `espeak-ng` and make sure it’s on PATH. |

## Make a first request

1. Install the [optional packages](../requirements-optional.txt) and launch the window. If Cloudy is already running, restart it after installing packages.

   ```sh
   python -m pip install -r requirements-optional.txt
   python -m cloudy_portable
   ```

2. Open **Set up → Listening**. Select **Download / verify Parakeet**. A fresh download from Hugging Face is about 670 MB. Progress counts verified files, including files already on disk. Wait for **Parakeet files verified**. You can cancel and retry. The installer leaves the microphone off.
3. Keep **Default input** or use **Choose input** to return to the main window, then **Find inputs** to select your mic. Check that the mic status reads **Local speech · Microphone off**.
4. For a local preview, select **Guide only** and keep **Native** as the planner. With Cloudy in front and continuous listening off, hold **F8** or **Hold to talk**, say “Open calculator” and release. Cloudy submits the final words automatically. Guide shows the step without opening the calculator. Losing focus or releasing the mouse outside the button cancels a hold.

For a series of requests, use **Listen** or **Alt+M**. Pause between phrases. Each recognized phrase can enter the queue, even while another app has focus. **Mute** ends listening. **Stop** or **Esc** in the main window also clears queued work and requests cancellation of the current task. Check any action already sent before repeating it.

## Voice options

Open **Voice options** in the main window or under **Set up → Listening**. Choose your planner first. Mute the mic and wait for tasks and any Parakeet installation to finish.

Pick input and replies independently. Use **Apply** for local choices or **Apply paid API** to opt in to the selected OpenAI speech services. Neither button starts the mic. **Cancel** discards edits. **Esc** also stops active work and mutes the microphone. The choices last until you quit. Installed model files remain on disk.

| Choice | What happens |
| --- | --- |
| **Parakeet v3 · Recommended** | Recognizes speech locally. After installation, transcription works offline. |
| **GPT Live · OpenAI API** | Streams detected speech to OpenAI for paid transcription, even with the **Native** planner or in **Guide only** mode. |
| **Spoken replies → Off** | Read results on screen. No speech synthesis. |
| **System · installed voice** | Uses the installed Windows SAPI voice through Windows PowerShell, or `espeak-ng` on Linux. This option needs no OpenAI key. |
| **gpt-realtime-2.1-mini** or **gpt-realtime-2.1** | Uses OpenAI for paid speech synthesis. **GPT voice** becomes available only for these replies. |

The default GPT voice is `marin`. You can also choose `cedar`, `alloy`, `ash`, `ballad`, `coral`, `echo`, `sage`, `shimmer` or `verse`.

## Optional paid speech

**OpenAI API usage is billed separately from ChatGPT.** Selecting a planner, installing the packages or browsing the options doesn’t enable paid speech. The explicit opt-in is **Apply paid API**.

1. Install the optional packages in Cloudy’s Python environment. They include `websocket-client>=1.9,<2` for both paid services. GPT Live uses `numpy` and `sounddevice` for input. GPT replies use `sounddevice` for playback. Neither requires the Parakeet model.
2. Set `OPENAI_API_KEY` in the environment that starts Cloudy and restart the app. Keep the key out of the request and model fields. A ChatGPT or Codex sign-in alone cannot authorize these API calls.
3. In **Voice options**, select **GPT Live**, a GPT reply model, or both. Review whether OpenAI will receive microphone audio, brief status text or both. Select **Apply paid API**. The main window shows a **Paid speech** notice naming the data you chose to send. When GPT Live is selected, the title and tray also identify it, even with the mic off.

**If Apply paid API is disabled**, check the missing packages or key shown in the window. Cloudy checks these locally when you select a paid option and again when you apply it. Neither step opens an audio device or contacts OpenAI. You can still select **Parakeet v3** with **Off** or **System**.

**Switching to a different planner clears paid speech.** Input returns to Parakeet and GPT replies turn off. An existing System reply choice stays in place. Changing modes or editing a model within the same planner leaves speech choices in place. Review **Voice options** before listening again.

**Mute** and **Stop** end capture but keep your speech choices. If GPT Live is selected, the next **Listen** or hold can send audio again. To turn off paid speech, choose **Parakeet v3** and **Off** or **System**, then **Apply**. A local recognition failure never switches to GPT Live automatically.

## Privacy and timing

### When does audio leave the device?

Parakeet keeps mic audio on the device. GPT Live detects speech locally, then streams it to OpenAI using `gpt-live-transcribe` over a fresh connection for each turn. Silence alone doesn’t open a turn. The audio can include a short lead-in, nearby conversations and background sounds that trigger speech detection.

**GPT Live can send audio before you release F8.** Releasing asks for a final transcript of the hold. Cancelling discards unfinished work but cannot recall audio already sent. The speech modules don’t save recordings or transcript logs. That describes Cloudy’s local behavior only.

### What happens to the words?

GPT Live can display the last 70 characters of a partial transcript in the mic status while you speak. Nearby people may see them. These words can change. Cloudy never submits the preview or puts it in **Recent tasks**. Only the final transcript can submit a request.

Both input choices follow the [same routing rules as typed requests](../README.md#planners-and-privacy). Even in Guide, an unmatched request can reach your selected planner with app context and any enabled images. Direct web commands can contact sites and search engines through your browser.

### What can Cloudy say back?

**Replies are one-way task statuses.** Cloudy maps the outcome of a typed or spoken request to a fixed sentence. For GPT replies, this sentence is the only task content sent for synthesis. Requests, transcripts, window titles, app contents and model answers stay out of the reply. Returned audio is for playback only. Its transcript is used to check the status and cannot trigger a command.

| Outcome on screen | Spoken status |
| --- | --- |
| Sent | “Sent.” |
| Guide | “The next step is on screen.” |
| Answer | “Your answer is ready.” |
| Your turn | “I need your input.” |
| Check result | “Please check the result.” |
| Target changed | “The target changed.” |
| Check setup | “I couldn’t finish that.” |
| Limit reached | “I reached the step limit.” |
| Timed out | “Time ran out.” |
| Drawing unavailable | “I couldn’t draw that.” |
| Finished | “Done.” |
| Stopped | Silent |

Cloudy skips cancelled tasks and stays quiet while the mic is open or closing, or if more tasks are queued. Starting the mic, submitting a new request, pressing **Stop** or quitting interrupts a pending reply. A skipped status doesn’t play later when you mute. Read **Current task** for details and check the target app before repeating an action.

### Why can there be a delay?

The first local request can take longer while Cloudy verifies and loads Parakeet. GPT Live adds connection and transcription time. Keep each turn under **45 seconds of transmitted audio**. While one final is pending, the next request can wait in a bounded queue. Each packet keeps a 15-second deadline from capture. A stalled send can stop the session after six seconds. An acknowledged blank result keeps continuous listening open. After committing a turn, the speech client waits up to 12 seconds for a final transcript. Actual response times vary.

GPT replies wait for the complete audio and a matching returned transcript before playback. Cloudy compares the words and numbers in that transcript with the requested status. This check can reject a reply even after the API has processed the request.

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| Apply is unavailable or the choice didn’t change | Mute and wait for queued tasks and model installation to finish. Both paid options need `OPENAI_API_KEY`, `websocket-client>=1.9,<2` and `sounddevice`. GPT Live also needs `numpy`. Run `python -m pip install -r requirements-optional.txt` in Cloudy’s environment if needed, then restart Cloudy. Package checks cannot verify API access or native audio drivers. |
| Paid speech turned off | Changing planners or restarting Cloudy clears paid choices. Reopen **Voice options**, review the disclosure and select **Apply paid API** if you want to enable them again. |
| Parakeet is missing, incomplete or unverified | Run **Download / verify Parakeet**. Check free space, file permissions and connectivity if files need repair. A package presence check alone cannot verify the weights or load native libraries. |
| No microphone signal | Check the hardware mute switch, OS permission and selected input. Speak briefly. Some inputs report exact silence until you speak. If the stream stops, mute, refresh **Find inputs** and try again. |
| GPT Live stops or times out | Check microphone input, connectivity and OpenAI API access. Try a shorter turn. Cloudy drops a failed turn instead of replaying it. Check the current task before retrying. |
| Audio output unavailable | Before each GPT reply, Cloudy checks whether the default output supports 24 kHz mono, 16-bit PCM. If the check fails, Cloudy skips the synthesis request. Check `sounddevice`, PortAudio and your default speakers or headphones. A device can still disconnect or fail after a successful check, when API usage may already have been billed. |
| No spoken status | Mute and let the queue empty. Check the selected reply and default audio output. For System, check the installed Windows voice or that `espeak-ng` is on the Linux PATH. For GPT, check API access. Cloudy skips playback if the returned transcript fails the status check. Trying a typed request in Guide with GPT replies enabled can incur API charges. |

## Parakeet runtime reference

The local input module and its unit tests use Python 3.10+ and the standard library. Parakeet loads four optional packages on demand. Use compatible wheels for the target Python and OS. The following versions are source references for the requirements maintainer.

| Package | Purpose and upstream source | License |
| --- | --- | --- |
| sounddevice | [0.5.5 input stream example](https://github.com/spatialaudio/python-sounddevice/blob/528c482c65342bbc3a86ee249101003e7fac0911/examples/rec_unlimited.py) and [stream implementation](https://python-sounddevice.readthedocs.io/en/0.5.5/_modules/sounddevice.html) | [MIT](https://github.com/spatialaudio/python-sounddevice/blob/528c482c65342bbc3a86ee249101003e7fac0911/LICENSE) |
| numpy | [Float32 arrays and per-window energy](https://github.com/numpy/numpy/blob/v2.5.5/numpy/_core/multiarray.py) | [BSD-3-Clause](https://github.com/numpy/numpy/blob/v2.5.5/LICENSE.txt) |
| onnx-asr | [0.13.0 model loader](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/src/onnx_asr/loader.py), [offline resolution](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/src/onnx_asr/resolver.py) and [NumPy recognition](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/src/onnx_asr/adapters.py) | [MIT](https://github.com/istupakov/onnx-asr/blob/caa76298c5e42c970feabffb27dbfb39d103944a/LICENSE) |
| onnxruntime | [CPU session and telemetry controls](https://github.com/microsoft/onnxruntime/blob/v1.32.0/onnxruntime/__init__.py) | [MIT](https://github.com/microsoft/onnxruntime/blob/v1.32.0/LICENSE) |

- [onnx-asr 0.13.0 requires Python 3.11+](https://github.com/istupakov/onnx-asr/blob/v0.13.0/pyproject.toml). For Python 3.10 use [0.12.0](https://github.com/istupakov/onnx-asr/blob/v0.12.0/pyproject.toml), which also supports [local loading](https://github.com/istupakov/onnx-asr/blob/v0.12.0/src/onnx_asr/resolver.py), with compatible [NumPy](https://pypi.org/project/numpy/2.2.6/) and [CPU runtime](https://pypi.org/project/onnxruntime/1.23.2/) wheels. The package manager handles transitive dependencies.
- Windows sounddevice wheels include [PortAudio](https://github.com/PortAudio/portaudio/blob/v19.7.0/LICENSE.txt). Linux may need the distribution's PortAudio runtime, often called `libportaudio2`. See [sounddevice installation](https://python-sounddevice.readthedocs.io/en/0.5.5/installation.html). Allow microphone input for the process in the OS.

## Install the model

From the same folder you use to launch Cloudy, run `python -m cloudy_portable.voice` with the virtual environment active to check package and model presence. This does not start capture, hash the weights, load the model or use the network.

The following command runs the same installer as **Download / verify Parakeet**. It contacts Hugging Face and its HTTPS download hosts only for missing or damaged files. It does not install packages or start recognition.

```sh
python -m cloudy_portable.voice --install-model
```

| Platform | Model directory |
| --- | --- |
| Windows | `%LOCALAPPDATA%\Cloudy\LocalSpeech\parakeet-v3-int8` |
| Linux | `$XDG_DATA_HOME/Cloudy/LocalSpeech/parakeet-v3-int8`, defaulting to `~/.local/share/Cloudy/LocalSpeech/parakeet-v3-int8` |

Cloudy uses [revision 676e7df](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/tree/676e7dfc730a954fba4463b3c03611ab513fa273). The four SHA-256 digests are pinned in [voice.py](../cloudy_portable/voice.py).

- [config.json](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/config.json) and [vocab.txt](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/vocab.txt)
- [encoder-model.int8.onnx](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/encoder-model.int8.onnx) and [decoder_joint-model.int8.onnx](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx/blob/676e7dfc730a954fba4463b3c03611ab513fa273/decoder_joint-model.int8.onnx)

The installer reuses verified files and stages the complete model before replacing the installed directory. Rerun the same command after an interruption. An offline deployment can provision the same four files directly. Keep this dedicated directory free of links and other files. The first load checks all four digests again. A missing or invalid model stops local recognition without fetching anything.

[NVIDIA Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3), © NVIDIA, is licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). [Ilya Stupakov's ONNX conversion](https://huggingface.co/istupakov/parakeet-tdt-0.6b-v3-onnx) supplies the quantized weights and associated files. Cloudy leaves them unchanged. No upstream implementation is vendored.

## Integrate local Parakeet input with Cloudy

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

The **Transcribing push-to-talk** status signals that capture ended. A success delivers one text callback followed by **Push-to-talk finished.** Silence, insufficient speech, a blank result, a capture error or a decoder failure instead produces a terminal status without text. A local hold is limited to 120 seconds. A 30-second deadline after release rejects stalled results, even if a native operation finishes later. No partial turn is sent on timeout. Use shorter holds on slower devices.

Queue events in order with a caller-owned session identifier. A successful final may already be queued when `is_running` becomes false. Accept it for the matching, uncancelled session before processing its completion status. Discard stale events after a stop or replacement. Reset the meter on release and completion.

## Local microphone readiness and recovery

In continuous mode the model loads before capture starts. **Listening** appears after the first complete, finite input frame with a nonzero signal. That frame also goes through speech detection. A noise gate can hold the signal at exactly zero until you speak. After two seconds of digital silence Cloudy displays a warning and keeps the stream open. Check the mute switch and selected input. A returning signal restores **Listening** automatically.

Continuous mode allows 60 seconds for local model verification and loading. Each piece has 15 seconds from submission, including time in the queue, for recognition. Idle listening has no recognition deadline. A timeout stops capture, clears the queue and reports **Local recognition timed out.** Cloudy checks the deadline again before delivering text, drops late results and discards the stalled model when the native call returns.

Continuous input and push-to-talk share one recognition worker at a time across microphone instances. A native operation can outlive cancellation. One restart can wait up to five seconds for it to return. Further attempts report a busy session. Once it returns, choose **Listen** or start a fresh hold. Cloudy never replays discarded audio. If a native call never returns, restart the app.

If an active continuous stream delivers no frames for two seconds at startup or while idle, Cloudy can reconnect **once per listening session**. It shows **No microphone signal. Reconnecting to the same input.** while it closes the old stream. It checks the original input index, name, host API, channel capacity and default rate again, then tries only the previously working format. Even a system default stays pinned to the original index. The new stream starts with empty audio buffers and must deliver a valid nonzero frame before **Listening** returns.

Stopping cancels recovery. Cloudy stops without retrying if the input is unknown or changed, if a phrase may have started, or if recognition is unfinished. An inactive stream, partial or malformed input, overflow, failed reconnect or second stall also stops capture and discards pending recognition. Check the app for any action already sent, then choose **Listen** to restart. Cloudy never replays an interrupted phrase. A new capture waits up to five seconds for the prior input to close, including after a device change.

Capture tries 16 kHz, the reported input rate, 48 kHz and 44.1 kHz on the same device. The opened stream's actual supported rate goes to onnx-asr for local resampling. Cloudy tries up to eight input channels, then stereo and mono where available. Each frame uses the strongest channel so an unused first port or opposite channel polarities cannot silence a working input.

## Local continuous speech boundaries

If a long quiet stretch lowers the baseline, Cloudy checks for steady room noise when sound returns. This can prevent an air conditioner or fan from holding the next command open. With F8, releasing after at least 120 ms of speech can finish a short word while that check is still in progress.

Both modes can learn a quiet background from 120 ms of steady input. This lets a soft first command and repeated commands stand out even when they are only twice as loud as the room. A flat low signal at startup becomes the baseline. The minimum energy and duration requirements still apply. Energy alone cannot distinguish speech from all music or changing background noise. Wait for a brief quiet interval before speaking in a new session.

The adaptive energy gate keeps up to 180 ms of pre-roll. Six voiced windows in 80 ms establish onset, allowing brief gaps between fast syllables. A turn still needs 120 ms of voiced input. Short turns end after 300 ms of quiet. After 2.5 seconds of voiced input, a 1.25 second pause allows for a breath. Requests separated by shorter pauses can be grouped together. This policy uses acoustic timing only.

Long turns split for inference near a low-energy point between seven and nine seconds. Only a real endpoint releases the joined result. Capture continues during inference. The pending queue holds 12 pieces and a turn can contain up to 32 decoded pieces. Both modes ignore punctuation-only results and common standalone noise tags such as `[BLANK_AUDIO]` and `(coughing)`. Bracketed text inside a request is preserved.

An empty multipart segment, a full queue, an overlong turn or a transient decoder error skips the affected request. Listening continues, and the next request starts with no text from the skipped turn. A blank single turn produces no callback. Three consecutive decoder errors stop the session and clear the model so that the next start reloads it. Lost microphone input or an unavailable device also stops the session.

## How the window handles optional speech

[Voice options](../cloudy_portable/speech_options.py) passes an immutable session choice to [the window](../cloudy_portable/gui.py) on Apply. A successful change retires earlier tray Listen events. [GPT Live](../cloudy_portable/live_input.py) reports previews and final transcripts separately. The window checks the microphone session and, for a hold, the matching release before submitting the final text.

The window selects the phrase from `_SPOKEN_STATUS` using the outcome code. [Replies.play](../cloudy_portable/replies.py) accepts a printable line of up to 100 characters. [OpenAI speech](../cloudy_portable/openai_speech.py) checks the returned transcript before releasing the audio. Neither the playback worker nor the verification step submits requests.

## Offline checks

From the folder containing `cloudy_portable` in the Python 3.12 environment, run these isolated suites. They use simulated audio and services without opening a microphone, playing sound, contacting a provider or downloading weights. Hardware latency and transcription accuracy require separate validation on Windows and Linux.

```sh
python -IB -m unittest discover -s tests -p "test_voice*.py"
python -IB -m unittest discover -s tests -p "test_speech*.py"
python -IB -m unittest discover -s tests -p "test_live_input.py"
python -IB -m unittest discover -s tests -p "test_openai_speech.py"
python -IB -m unittest discover -s tests -p "test_replies.py"
```
