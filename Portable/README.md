# Cloudy portable preview for Windows and Linux

Cloudy takes typed or spoken requests. **Native** is the default planner. The microphone and image sharing are off by default. Select **Guide only** to preview a request before letting Cloudy act.

This preview uses a Tk window and a fixed set of English commands. Drawings appear on Cloudy’s own temporary panel. Voice input delivers a completed phrase. The Mac app’s live captions and language-specific command parsing are absent.

## Set up Python 3.12

Open a terminal in the source tree’s `Portable` folder or the extracted ZIP’s `Cloudy-Portable` folder. If `python -m cloudy_portable --help` lists only a launcher, use the current source tree for the full CLI.

Use Python with Tk for the window. Basic typed commands need no third-party Python packages. Create a [virtual environment](https://docs.python.org/3.12/library/venv.html) once. In later terminals, repeat only the activation command.

**Windows PowerShell** (Python launcher)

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

Your distribution may package the matching Python venv and Tk modules separately.

## Try it without controlling an app

```sh
python -m cloudy_portable --help
python -m cloudy_portable --doctor
python -m cloudy_portable --plan "Open Chrome then open a new tab"
python -m cloudy_portable --run "Open calculator" --guide
```

`--doctor` checks desktop capabilities, speech components and whether it can find the Codex executable. It does not record audio or test an app. `--plan` prints the local route and actions without contacting a planner. A `native` route means Cloudy recognized the words. The current desktop may still reject the action.

## Run a request

Open the window with `python -m cloudy_portable`. Select **Guide only**, type **Open calculator** and press **Run**. Clear **Guide only** to request a real launch. The equivalent one-shot command is `python -m cloudy_portable --run "Open calculator"`.

For shortcuts, put the intended app in front before switching to Cloudy. Cloudy minimizes for typed requests. Try **New tab** in a supported browser or **Scroll down**. Direct typing is limited to recognized editors and notes apps. A terminal can only be launched. **Sent** means the request was dispatched. Check the result in the app.

| Desktop | What to expect |
| --- | --- |
| [Windows](docs/windows.md) | Use an unlocked local interactive desktop. Unsupported app identities, changed focus and Windows permission boundaries can block input. |
| [Linux X11](docs/linux.md) | Requires a local X11 session and an EWMH window manager. Some apps ignore synthetic events. Keep the pointer over the target when scrolling. |
| [Linux Wayland](docs/linux.md#wayland) | One app launch per request via GIO. No focus confirmation, shortcuts, typing, clicks or scrolling. Visual Guide can request one user-selected window through the ScreenCast portal where supported. |

## Optional local voice

In the same environment, install the [optional packages](requirements-optional.txt) and download the speech model. The first two commands download packages and model files on a fresh setup.

```sh
python -m pip install -r requirements-optional.txt
python -m cloudy_portable.voice --install-model
python -m cloudy_portable.voice
```

The installer downloads and verifies the pinned Parakeet v3 files from Hugging Face. The last command checks presence only. Linux may also need PortAudio. See [voice setup](docs/voice.md) for model locations and offline provisioning.

Allow microphone access. In Cloudy, set **Guide only** and your planner before listening. Use **Find inputs** or keep the default. Select **Listen** and wait for **Listening**. Each completed utterance enters the same queue as typed requests. **Mute** ends listening. **Stop** clears queued requests, mutes the microphone and requests cancellation. A step already in progress may finish. Reopen Cloudy to press **Stop**, or say **stop** while listening.

## Planners and privacy

Recognized commands stay local even when another planner is selected. **Native** stops on unmatched requests. Other planners can receive the entire unmatched request, including transcribed speech, along with the platform, app identifier when available and recent step descriptions. **Guide only** prevents desktop actions but can still send this context.

- **Ollama** uses the local service at `127.0.0.1:11434`. Choose an installed model with **Find models**.
- **Codex** requires the native CLI on PATH and a ChatGPT sign-in. The model field can stay blank.
- **OpenAI** requires `OPENAI_API_KEY` in the environment and a model ID. Keep credentials out of requests.

Codex and OpenAI can send request data off the device. In the CLI, `--provider` accepts `native`, `ollama`, `codex` or `openai`. Use it and the optional `--model`, `--guide` and `--visual` flags only with `--run`. The window has separate controls.

Speech recognition runs locally on the CPU. Cloudy’s speech module does not save recordings or transcript logs. Shell history can retain typed CLI requests.

Enabling images requires Pillow from the optional packages. On Windows and X11, each visual planning step can share visible pixels, including overlapping windows. On Wayland, visual Guide asks for one window. Close sensitive content before sharing.

## Offline checks

Leave `CLOUDY_PORT_SMOKE` unset and run `python -IB -m unittest discover -s tests`. The offline tests use mocks. They cannot establish native input delivery, microphone accuracy, portal compatibility or live provider connectivity.
