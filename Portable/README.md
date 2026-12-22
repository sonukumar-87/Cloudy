# Cloudy for Windows and Linux

**[Preview 5](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.5)** includes standalone x64 downloads. You can type a request immediately. The optional speech dependencies are bundled. Download the Parakeet model only if you want local voice input. Ollama models and the Codex CLI are separate.

| Platform | Standalone download | Checksum |
| --- | --- | --- |
| Windows x64 · unsigned | [Cloudy-0.1.0-preview.5-windows-x64.exe][windows-download] | [EXE.sha256][windows-sha] |
| Linux x64 · tested target Ubuntu 24.04 (X11) | [Cloudy-0.1.0-preview.5-linux-x64.tar.gz][linux-download] | [tar.gz.sha256][linux-sha] |

## Run the standalone preview

Save both files for your platform in the same folder. Open a terminal there and compare the computed digest with the 64 hexadecimal characters in the matching `.sha256` file. Letter case does not matter. If they differ, stop and download both files again.

**Windows PowerShell**

```powershell
Get-FileHash -Algorithm SHA256 .\Cloudy-0.1.0-preview.5-windows-x64.exe | Select-Object -ExpandProperty Hash
Get-Content .\Cloudy-0.1.0-preview.5-windows-x64.exe.sha256
```

If the hashes match, double-click **Cloudy-0.1.0-preview.5-windows-x64.exe** on an unlocked desktop. The EXE is unsigned, so Windows may warn about an unknown publisher. Allow desktop apps to use the microphone only if you want voice input. **System** replies require Windows PowerShell and an installed speech voice.

**Linux**

```sh
sha256sum Cloudy-0.1.0-preview.5-linux-x64.tar.gz
cat Cloudy-0.1.0-preview.5-linux-x64.tar.gz.sha256
```

If the hashes match, extract into a fresh directory. Keep the executable and its supporting files together.

```sh
tar -xzf Cloudy-0.1.0-preview.5-linux-x64.tar.gz
./Cloudy/Cloudy
```

Use a local X11 session with an EWMH window manager for foreground control. Check that XCB, xkbcommon-x11 (`libxkbcommon-x11-0` on Ubuntu) and GIO are installed. Audio may require the PortAudio runtime (`libportaudio2` on Ubuntu). **System** replies need `espeak-ng` on PATH. On Wayland, start with **Guide only** and leave window images off. [Linux limits](#run-a-request)

The standalone downloads require no Python installation. Any `pip` instructions shown in **Set up** apply only to [running from source](#set-up-python-312).

## First launch

Each session starts in **Act** with **Native** as the planner and **Parakeet v3** as the input choice. The microphone, spoken replies and image sharing start off. **Native** understands a fixed set of English commands. Drawings appear on Cloudy’s own temporary panel.

**Set up** opens on first launch and stays available in the main window. **Done** or **Skip** saves only a completion flag for your user account. Closing the tour midway leaves it available on the next launch.

1. Keep **Native** for built-in commands. Browsing **Planner** in the guide leaves your selection unchanged until you press the matching **Use** button. For example, start Ollama with an installed model, select **Use Ollama**, then **Find models**. On Wayland, select **Guide only** first to unlock planner settings.
2. For recommended local speech, open **Listening** and choose **Download / verify Parakeet**. It checks the files and fetches missing or damaged ones. You can cancel and retry. **Choose input** returns to the main window’s microphone controls. **Voice options** lets you choose input and replies independently.
3. Preview a sample under **Try it**. It leaves your draft alone and never opens another app. For your own requests, start with **Guide only**. Press **Esc** in the main window to stop work.

## Quick controls

With **Native** selected, choose **Guide only**, type **Open calculator** and press **Enter**. To launch it, choose **Act** and submit the request again. Switching modes alone never runs a request.

The **Try** buttons fill the request box. As you edit, the hint shows the recognized action, planner destination or missing setup. For individual requests, **Run**, **Guide** or **Append** stays disabled for an empty draft or a request that fails these local checks. Cloudy checks again on submission. A ready button does not verify credentials or access to the target app.

| Mode | What happens when you submit |
| --- | --- |
| **Act** · **Alt+A** | Cloudy can take real actions. For foreground commands, put the target app just behind Cloudy. Cloudy minimizes for typed and hold-to-talk foreground requests. Continuous listening leaves focus where it is. |
| **Guide only** · **Alt+G** | Cloudy previews recognized commands without performing them. For other requests, the selected planner can receive the request, app context and any enabled images to suggest a next step. |
| **Background** · **Alt+B** | Windows and X11 only. Each edit appends one **Type …** request to a selected document without switching apps. No planner or screenshots are used. [Try Background](#try-background) |

Mode changes apply to new requests. Queued tasks keep the mode, planner and image choice they had when accepted. Changing mode or planner turns off image sharing for new requests. Switching to a different planner also turns off paid speech. Changing mode alone leaves voice choices in place. Mute before entering or leaving Background.

On Windows and X11, select **Slow next task** beside **Try** or in the tray while **Act** is idle. For one local sequence or planner task, Cloudy waits 460 ms instead of 160 ms between steps. Single local actions, planner answers without actions, Guide and Background leave the choice available. Running and queued tasks keep their pace and the three-minute limit stays the same. **Stop** or quitting clears the choice.

### Keyboard and tray menu

These shortcuts work only inside Cloudy. Use the optional tray menu when Cloudy is minimized.

| Key | Action |
| --- | --- |
| **Ctrl+L** | Focus the request box and show **Current task**. |
| **F6** / **Shift+F6** | Move forward or back between the request, available planner or editor settings and the current result. Locked settings are skipped. |
| **Enter** in the request box | Submit using the current mode. |
| **Alt+M** | Start or mute continuous listening. During a hold, cancel the voice request. |
| **Hold F8** | Speak one request with continuous listening off. Release to submit. GPT Live can stream audio before release. |
| **Alt+R** | Open **Recent tasks**. |
| **Alt+P** / **Alt+S** | Pin the typed draft or open **Saved**. |
| **Esc** | Stop work, clear the queue, cancel a hold and mute the mic. A step already in progress may finish. |

The [optional tray menu](docs/tray.md) offers **Show Cloudy**, **Listen** or **Mute**, **Act (foreground)**, **Guide only**, **Background**, **Slow next task** (Windows and X11), **Stop**, **Recent tasks** and **Quit Cloudy**. Background and Slow next task are absent on Wayland. Choosing Background brings up the editor picker. See up to three recent action categories and outcomes in the tray. **Recent tasks** opens the full in-memory list in the window. The tray shows a count and status without request text. Linux tray support depends on a menu-capable backend. If the icon or menu is missing, use the window. Closing the window quits Cloudy.

### Saved drafts and recent tasks

**Saved** holds up to six distinct drafts in memory until quit. Press **Alt+P** to pin the text in the request box. To reuse it, empty the box, press **Alt+S**, choose a draft with the arrow keys and press **Enter** or **Load**. Review the text before submitting separately. Loading never runs a command or restores a previous mode, document, model or image setting. **Delete** or **Remove** unpins the selected draft.

**In source after Preview 5**, if a window switch fails or an edit may be partial, Cloudy holds queued requests that could act on the wrong window. Once idle, mute the mic, leave Background and clear the draft. Choose **Review next request** to load one request, then check the target, mode and planner before sending it. Stop clears held requests. Guide previews, independent app launches and pinned background edits keep their own destinations.

**Recent tasks** keeps the last ten task summaries for this session, newest first. Each shows the input method, mode, category, outcome and elapsed time including queueing. It omits requests, transcripts, document names, URLs, search terms and replies. **Clear recent** leaves saved drafts and running work alone. Quitting clears both lists.

| Outcome | What to check |
| --- | --- |
| **Guide** or **Step shown** in Recent | Cloudy provided a preview without sending a desktop action. |
| **Sent** | Cloudy dispatched the request. Check the result in the app. |
| **Check result** | Cloudy could not confirm that a step worked. For example, it leaves a tab open if it cannot tell whether the previous tab switch happened. |
| **Stopped** | Cancellation was requested. If typing had begun, check the document before trying again. The editor may already contain part of the text. |
| **Timed out** | The engine reached its three-minute time limit. Check the app before retrying to avoid repeating a change. The CLI reports `timeout` and exits with status 1. |
| **Limit reached** | The engine used its 24 steps. Review progress before continuing. |

### Try Background

**Preview 5 supports one edit at a time.** Try a practice document. Put the caret at the end with no text selected and leave the window visible behind Cloudy. Choose **Background → Find editors**, select the document, enter **Type buy coffee** and choose **Append**. This sends the edit immediately. Check the document before retrying.

- [Windows](docs/windows.md#optional-background-append) supports classic Notepad with a standard multiline EDIT control. Modern tabbed Notepad with RichEdit is unsupported.
- [Linux X11](docs/linux.md#optional-background-append-on-x11) supports eligible gedit, Xed and Mousepad documents. Use a [source environment](#set-up-python-312) with the AT-SPI accessibility bus, `pyatspi` and PyGObject. Cloudy reads candidate documents locally to detect changes. Each edit needs a fresh selection. Background is unavailable on Wayland.

#### Run several edits together

**Available only when [running source](#set-up-python-312) newer than Preview 5.** The Preview 5 downloads do not include these controls. You can prepare up to four typed edits, one per app process. Choose only one document from each process, even if it has multiple windows or tabs. Give the documents distinct titles so you can tell them apart.

1. Leave the editors visible and inactive. With Cloudy idle and the mic off, choose **Background → Find editors**.
2. Select an editor, enter **Type buy coffee**, then choose **Add edit**. This clears the request box without sending anything. For the first edit, **Append** or **Enter** would send it immediately.
3. Repeat for each additional editor. **Undo add** removes the most recent addition. Review the numbered list before running.
4. Leave the request box empty and choose **Run 2** for two edits, **Run 3** for three or **Run 4** for four. Pressing **Enter** with an empty box also runs the group. Results use the same numbering, even if the edits finish in a different order.

**Stop** clears staged and queued edits and requests cancellation of running ones. Leaving Background also discards unsent additions. Each edit can succeed or fail independently. Cloudy cannot undo an edit already sent. Check each document before retrying and use **Find editors** for the next group.

## Navigate and point

These additions are in the source build after Preview 5.

| Try this | What happens |
| --- | --- |
| **Press Tab twice, then Enter** | Cloudy sends two Tab presses and one Enter. Try it first in Guide to preview the sequence. |
| **Press the left arrow three times, then right** | Each key goes to the active supported window. Stop or a window switch interrupts the sequence. |
| **Zoom in twice, then zoom out once** | Cloudy uses the app’s keyboard shortcuts. Counts work for arrows, Tab and zoom, up to eight actions in a single request. |
| **Circle my cursor** | A ring appears for three seconds at the pointer’s current position. The pointer stays free. Use **Clear drawings** or **Stop** to remove it early. |

These commands run locally in **Act** on Windows and Linux X11. They need no planner or screen image. Drawing and clearing leave Cloudy’s window in place.

To get help with an unfamiliar control, select **Guide only**, choose a planner that accepts images and turn on window images. Put the target app behind Cloudy and ask **Where do I click to open the filter menu?** The selected planner receives the request and a window image. When it suggests a click, Cloudy can mark the location without moving the mouse or clicking. Text directions remain available if the ring cannot be shown.

If another window covers the target or you switch windows, Guide dismisses its ring. A drawing followed by a shortcut stays tied to the original control. If a drawing fails before Cloudy can open a new destination, review any held text before sending it.

The ring needs a local Windows desktop or an X11 server with SHAPE 1.1 and `libxcb-shape0` on Ubuntu. Wayland’s window picker supplies an image without a reliable global position. Guide shows text there, and **Draw a circle** still works on Cloudy’s drawing board.

## Move a window without a model

On Windows or X11, put the target window in front, then open Cloudy. Start with Guide to preview a command or Act to run it.

| Say or type | Result |
| --- | --- |
| Move Chrome to the left half of the screen | Tile Chrome if it is already the active app. |
| Put this window on the right | Use the right half of the working area. |
| Center it | Center the active window. |
| Maximize the window, then restore it | Request two native changes in sequence. |
| Move it to the next display | Use the next monitor. Previous and main display also work. |
| Move Chrome to the left monitor | Move the whole window to a physical neighbor. Right, above and below also work. |
| Send it to the other screen | Move to the one other monitor when exactly two displays are available. |

**Left half** tiles a window. **Left monitor** moves it to the nearest screen that shares part of its vertical span. Directional moves never wrap. If two monitors are equally good candidates, Cloudy leaves the window in place.

Window placement uses the desktop directly and skips the planner and screenshots. Your voice choices still apply. If the app changes, the layout is unsupported or the desktop cannot confirm the new position, Cloudy stops. Check the position before retrying. Wayland supports a preview in Guide only.

## Open a website or search the web

Try **Open Chrome and search NASA satellite photos**, **Visit example.org in Firefox**, or **Search YouTube for lunar eclipses**. Cloudy sends a single HTTPS address to the requested browser, even on Wayland. If you omit the browser name, Cloudy asks for your system’s default HTTPS browser.

**On Windows**, Cloudy can open links and searches only in a [recognized installation of Chrome, Edge or Firefox](docs/windows.md#adapter-contract). If Cloudy can’t verify your default browser, it stops without opening another one. You can name a supported browser in the request, such as **Open example.org in Edge**, without changing your default.

**Reload this tab** and **Reopen the last tab** need a focused browser on Windows or X11.

These direct commands skip the planner and screen capture. The browser contacts the site, and Google or YouTube receives your search. **Guide only** shows the destination host without opening it. A browser accepting a request does not confirm that the page loaded. The browser may keep its own history. If you include another task or refer to the contents of an app, the whole request may need your selected planner.

## Run a request

In **Act**, type **Open calculator** and press **Enter**. From the source CLI, use `python -m cloudy_portable --run "Open calculator"`. For foreground shortcuts, try **New tab** in a supported browser or **Scroll down**. Direct typing is limited to recognized editors and notes apps. A terminal can only be launched.

| Desktop | What to expect |
| --- | --- |
| [Windows](docs/windows.md) | Use an unlocked local interactive desktop. Unsupported app identities, changed focus and Windows permission boundaries can block input. |
| [Linux X11](docs/linux.md) | Requires a local X11 session and an EWMH window manager. Some apps ignore synthetic events. Keep the pointer over the target when scrolling. |
| [Linux Wayland](docs/linux.md#wayland) | Act can launch one app, open a website or search through a browser via GIO without a focused window. The GUI also supports drawings. No foreground shortcuts, typing, clicks, scrolling or Background edits. Use **Guide only** for planners. An optional [one-window snapshot](#window-images) requires a compatible ScreenCast portal. |

## Voice input and spoken replies

**Parakeet v3 is the recommended input.** The standalone downloads include the speech libraries. For a source run, install the [optional packages](#set-up-python-312) first. Choose **Set up → Listening → Download / verify Parakeet**. Wait for **Parakeet files verified**. The first download from Hugging Face is about 670 MB. The installer leaves the mic off.

The model stays on disk between launches. Windows uses `%LOCALAPPDATA%\Cloudy\LocalSpeech\parakeet-v3-int8`. Linux uses `$XDG_DATA_HOME/Cloudy/LocalSpeech/parakeet-v3-int8`, normally `~/.local/share/Cloudy/LocalSpeech/parakeet-v3-int8`. See the [voice guide](docs/voice.md) for the command-line installer, offline provisioning and troubleshooting.

Choose your planner first. Mute the mic and let work finish, then open **Voice options** in the main window or under **Set up → Listening**. Choose input and replies separately for this session.

| Setting | Choices |
| --- | --- |
| Speech input | **Parakeet v3** recognizes speech on your CPU. **GPT Live** streams detected microphone audio to OpenAI, even with Native or Guide only. |
| Spoken replies | **Off** is the default. **System** uses an installed voice. **gpt-realtime-2.1-mini** and **gpt-realtime-2.1** send brief status text to OpenAI for speech synthesis. Only GPT replies use the **GPT voice** picker. |

Use **Apply** for local choices. For either [paid speech option](docs/voice.md#optional-paid-speech), set `OPENAI_API_KEY` before starting Cloudy in an environment the app inherits. Source users also need `websocket-client>=1.9,<2` from the optional packages. Review the disclosure and select **Apply paid API** to opt in. OpenAI bills API speech separately. Applying settings leaves the mic off. A different planner or a new session clears paid speech choices.

**Spoken replies are one-way status updates.** Cloudy maps a task outcome to a [fixed phrase](docs/voice.md#what-can-cloudy-say-back) such as “Sent.” or “Your answer is ready.” The reply service receives no request text, app contents or model answer. Playback cannot submit commands. Cloudy skips replies while the mic is open or closing and while another task is queued. Check **Current task** and the target app for the actual result.

### Speak a request

Keep **Default input** or choose **Find inputs** and select a mic. In Background, pick a document first. **Anyone nearby can be heard while the mic is on.** Check the selected input service before speaking. The tray labels the paid input **Listen · GPT Live (paid)**.

- For one request, turn continuous listening off. With Cloudy in front, hold **F8** or **Hold to talk**. You can also tab to the button and hold **Space**. Speak, then release once to submit the final phrase. Losing focus, releasing the mouse outside the button or pressing **Esc** cancels the hold. **GPT Live can send audio before release.** Cancelling cannot recall audio already sent.
- For continuous listening, choose **Listen** or press **Alt+M**. Each completed phrase can enter the task queue, even while another app has focus. **Mute** ends listening. To cancel queued work too, use **Stop**, press **Esc** in the main window or say “stop” while listening.

**Listening** appears after Cloudy receives a non-silent audio signal. If **No microphone signal** persists, check mute and the selected input. Keep GPT Live turns under 45 seconds of transmitted audio. A preview can change before the final transcript arrives.

## Planners and privacy

Mute the mic and wait for the queue to clear before changing **Planner** or **Model**. Choose **Act** or **Guide only** on Windows and X11, or **Guide only** on Wayland. For environment keys or a changed PATH, fully quit Cloudy and launch it from the environment where you configured them. Never paste a key in the request or model field.

Recognized commands skip the planner and screen capture. Direct web commands still use the browser. **Native** stops on unmatched requests. Other planners can receive the entire unmatched request, including transcribed speech, along with the platform, app identifier when available and recent step descriptions. **Guide only** prevents desktop actions but can still send this context. Speech is independent of planning. An explicitly enabled GPT reply can send a status even for a typed, built-in command.

- **Ollama** uses the local service at `127.0.0.1:11434`. Install and start [Ollama](https://ollama.com/download), then run `ollama pull qwen3-vl:2b` to download an example vision model. Choose **Use Ollama → Find models** and select the installed ID. Use a locally running model to avoid hosted planner charges. Smart routing is Mac only.
- **Codex** requires the native [Codex CLI](https://developers.openai.com/codex/cli/) on PATH (`codex.exe` on Windows, `codex` on Linux). Run `codex login` and sign in with a ChatGPT account that has Codex access. Account limits apply. Select **Find models** to check sign-in and list model IDs available through the CLI. This sends no task or screenshot. Choose an ID or keep the model field blank for the CLI default.
- **OpenAI** requires `OPENAI_API_KEY` in the environment and a model ID. Enter the ID manually. API charges may apply.
- **[OpenRouter](#use-openrouter)** lets you browse its public model catalog before setting up a key.

Codex, OpenAI and OpenRouter can send request data off the device. In the source CLI, `--provider` accepts `native`, `ollama`, `codex`, `openai` or `openrouter`. Use it and the optional `--model`, `--guide` and `--visual` flags only with `--run`. The window has separate controls.

Cloudy’s speech modules do not save recordings or transcript logs. GPT Live previews may be visible on screen. Local transcription keeps audio on the device, but the resulting words follow the same routing rules as typed requests. Shell history can retain typed CLI requests.

### Use OpenRouter

Switching model publishers turns off image sharing. Check the new destination before enabling images again.

You can browse without a key. To send a planner request, set `OPENROUTER_API_KEY` in the environment before starting Cloudy. Keep the key out of the request and model fields. OpenRouter and the model provider can receive the request, context and any enabled images. Charges may apply.

1. Choose **OpenRouter** under **Planner** in Act or Guide. On Wayland, choose **Guide only** first. Mute the mic and let queued work finish to unlock planner settings.
2. Type a model ID, or choose **Find models** and select an ID. Only **Find models** contacts the public catalog. It sends no API key, request text or screenshot.
3. The list defaults to models advertising text input and output. To find models that also accept images, enable image sharing for the named recipient and choose **Find models** again. Cloudy remembers text and image choices separately during this session. If the catalog conflicts with a selection, choose a matching model. For a manual ID outside both lists, Cloudy cannot verify support. A listing does not confirm account access.

For a CLI request, use `--run` with `--provider openrouter --model MODEL_ID`. Replace `MODEL_ID` with the chosen ID. Add `--guide` for guidance without actions and `--visual` only if you intend to share images.

### Window images

On Windows and X11, Cloudy rechecks the window and focused control before sending each planned input. If you switch targets or press **Stop** while an input is waiting, check the last change in the app before resuming.

When a planner sends text or scrolls without a view of the result, Cloudy stops before another dependent action. With images enabled, a completely unchanged view after typing also stops the plan. If the planner reports success after a click but the view is identical, Cloudy asks you to check the result.

For a visual scroll, Cloudy compares the next frame with the previous one on your computer. It looks for movement in the requested direction in the same window. If the view has not settled, it can check once more without sending the failed frames to the planner or scrolling again. A resize, a static page or an unrelated repaint is not proof that a scroll worked. Native and text-only requests never switch on capture to check a scroll.

For a source run, install Pillow from the optional packages for Windows and X11 window images. Check the recipient named beside the sharing option before enabling it. On Windows and X11, each visual planning step can share visible pixels, including overlapping windows. Close sensitive content before sharing.

On Wayland, **Guide only** can request a single snapshot of a window you pick for that request. This requires a [compatible desktop portal](docs/linux.md#optional-guide-snapshot), PipeWire, libportal and GStreamer. The portal grants no desktop input. If the chooser is unavailable or you prefer text guidance, leave image sharing off.

Before requesting the first frame, Cloudy checks Codex sign-in or the presence of the selected API key. Ollama checks its local model list before sending a prompt. Cloudy keeps the task on the same window between steps unless it requests a new target. An unchanged visual scroll gets one local repaint check. If the pixels are still identical, Cloudy stops without sending that frame again. A short history also catches alternating actions on the same image.

**Current task** counts captured images separately from planner calls. Some captures are used for local checks. A visual change alone cannot prove that the intended action succeeded.

## Set up Python 3.12

**Source builds only.** Open a terminal in the source tree’s `Portable` folder or the extracted source preview ZIP’s `Cloudy-Portable` folder. You should see `cloudy_portable` and `requirements-optional.txt` there. Run the commands below from that folder.

Use Python with Tk for the window. Basic typed commands need no third-party Python packages. Create a [virtual environment](https://docs.python.org/3.12/library/venv.html) once. In later terminals, repeat only the activation command.

**Windows PowerShell** (Python launcher)

Use Python 3.12 with Tcl/Tk on an unlocked interactive desktop.

```powershell
py -3.12 -m venv .venv
.\.venv\Scripts\Activate.ps1
```

If PowerShell blocks activation, replace `python` in the commands below with `.\.venv\Scripts\python.exe`.

**Linux** (Bash or Zsh)

```sh
python3.12 -m venv .venv
source .venv/bin/activate
```

Your distribution may package the matching Python venv and Tk modules separately. For X11 background edits with system AT-SPI bindings, create the environment with `python3.12 -m venv --system-site-packages .venv` using a compatible system Python. See [Linux desktop requirements](docs/linux.md) for system libraries and optional accessibility bindings.

**Start Cloudy** from the activated environment with `python -m cloudy_portable`. For microphone input, GPT playback, window images or tray support, first install the [optional packages](requirements-optional.txt) in that environment with `python -m pip install -r requirements-optional.txt`. Restart Cloudy after installing packages. Use `python -m cloudy_portable --no-welcome` to bypass the setup guide once.

## Try it without controlling an app

For the source CLI, run these commands from the same environment.

```sh
python -m cloudy_portable --help
python -m cloudy_portable --doctor
python -m cloudy_portable --plan "Open Chrome then open a new tab"
python -m cloudy_portable --run "Open calculator" --guide
```

`--doctor` checks desktop capabilities, local speech package and model presence, and whether it can find the Codex executable. It does not record audio, verify model hashes or test API access. `--plan` prints the local route and actions without contacting a planner. A `native` route means Cloudy recognized the words. The current desktop may still reject the action.

## Offline checks

Leave `CLOUDY_PORT_SMOKE` unset and run `python -IB -m unittest discover -s tests`. The offline tests use mocks. They cannot establish native input delivery, microphone accuracy, portal compatibility or live provider connectivity.

[windows-download]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-windows-x64.exe
[windows-sha]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-windows-x64.exe.sha256
[linux-download]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-linux-x64.tar.gz
[linux-sha]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.5/Cloudy-0.1.0-preview.5-linux-x64.tar.gz.sha256
