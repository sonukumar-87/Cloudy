"""First-run help. Only the launcher decides to show it automatically."""

from __future__ import annotations

import os
from pathlib import Path
import sys
import threading

from . import voice
from .commands import local_plan
from .engine import describe


def _flag() -> Path:
    windows = sys.platform == "win32"
    folder = Path(os.getenv("LOCALAPPDATA" if windows else "XDG_CONFIG_HOME") or "")
    if not folder.is_absolute():
        folder = Path.home() / ("AppData/Local" if windows else ".config")
    return folder / "Cloudy" / "welcome.finished"


def should_show() -> bool:
    if any(os.getenv(name, "").lower() in ("true", "1", "yes", "on")
           for name in ("CI", "GITHUB_ACTIONS", "CLOUDY_PORT_SMOKE", "CLOUDY_NO_WELCOME")):
        return False
    try:
        return not _flag().is_file()
    except (OSError, RuntimeError, ValueError):
        return True


def _finish() -> bool:
    # The presence of an empty file is the entire preference.
    try:
        flag = _flag()
        flag.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        if not flag.is_file():
            flag.touch(mode=0o600, exist_ok=False)
        return True
    except (OSError, RuntimeError, ValueError):
        return False


def _install(events, cancel):
    """The worker owns no widgets and never posts paths or exception messages."""
    def progress(done, total):
        if not cancel.is_set():
            events.put(("setup", cancel, (done, total)))

    try:
        if not cancel.is_set():
            voice.install_model(progress, cancel)
        result = "verified"
    except InterruptedError:
        result = "cancelled"
    except Exception:
        result = "failed"
    events.put(("setup", cancel, "cancelled" if cancel.is_set() else result))


_OLLAMA_DOWNLOAD = "https://ollama.com/download"
_PLANNERS = {
    "Native": "Ready now. No account, key or model needed. Native handles built-in commands locally "
              "and stops on other requests. Links and searches still use your browser.",
    "Ollama": f"Get Ollama at {_OLLAMA_DOWNLOAD} and install a local model. "
              "Start Ollama, then select it here. In Cloudy, choose Find models to see installed models. "
              "Cloudy talks to the local service at 127.0.0.1:11434.",
    "Codex": "Install the native Codex CLI on PATH and sign in with ChatGPT. Leave Model blank "
             "for the default. Requests go to OpenAI through Codex.",
    "OpenAI": "Set OPENAI_API_KEY in your environment before starting Cloudy. Enter a model ID "
              "in Model. Requests go to OpenAI. Charges may apply.",
    "OpenRouter": "Set OPENROUTER_API_KEY before starting Cloudy. Enter a model ID or use Find models "
                  "to fetch the public catalog online without a key. OpenRouter and the model provider "
                  "receive requests. Charges may apply.",
}
_PACKAGES = ("sounddevice", "numpy", "onnx-asr", "onnxruntime")
_NAVY, _MUTED, _BLUE, _TINT = "#182540", "#52647e", "#2855cf", "#eaf0ff"
_TABS = ("Welcome", "Planner", "Listening", "Modes", "Try it")


def _speech_check(*, verified=False):
    try:
        report = voice.doctor()
    except Exception:
        return "Couldn’t check local speech files. Typing is still available."
    missing = [name for name in _PACKAGES if report.get(name) != "present"]
    packages = "Check " + ", ".join(missing) if missing else "Packages found"
    model = {"present (unchecked)": "Model verified" if verified else "Model found, unverified",
             "missing": "Model missing",
             "incomplete": "Model incomplete"}.get(report.get("model"), "Model unavailable")
    return f"{model}  ·  {packages}"


class Welcome:
    """One non-modal window per preview. Going to a control keeps the current page."""

    def __init__(self, app):
        from tkinter import ttk

        self.app = app
        self.token = None
        self.link_token = None
        self.checked = False
        tk = app.tk
        win = self.window = tk.Toplevel(app.root, bg="white")
        win.withdraw()
        win.title("Set up Cloudy")
        win.transient(app.root)
        win.protocol("WM_DELETE_WINDOW", self.hide)
        win.bind("<Escape>", self.hide)

        def button(parent, title, command, primary=False):
            return tk.Button(parent, text=title, command=command, font=app.bold,
                             bg=_BLUE if primary else _TINT, fg="white" if primary else _BLUE,
                             activebackground="#dae5ff", activeforeground=_NAVY, relief="flat",
                             highlightthickness=2, highlightcolor=_NAVY, bd=0, padx=10, pady=5,
                             takefocus=True, cursor="hand2")

        def line(parent, text, font=None, color=_NAVY, **options):
            label = tk.Label(parent, text=text, bg="white", fg=color, anchor="w", justify="left",
                             wraplength="348p", font=font or app.normal, **options)
            label.pack(fill="x", pady=(0, 8))
            return label

        banner = tk.Frame(win, bg=_TINT, padx=16, pady=10)
        banner.pack(fill="x")
        if app.logo:
            tk.Label(banner, image=app.logo, bg=_TINT).pack(side="left", padx=(0, 8))
        tk.Label(banner, text="Set up Cloudy", font=(app.normal[0], 15, "bold"),
                 bg=_TINT, fg=_NAVY).pack(side="left")
        self.counter = tk.Label(banner, bg=_TINT, fg=_BLUE, font=app.bold)
        self.counter.pack(side="right")

        self.tabs = ttk.Notebook(win, takefocus=True)
        self.tabs.pack(fill="both", expand=True, padx=14, pady=(12, 0))
        pages = []
        for title in _TABS:
            page = tk.Frame(self.tabs, bg="white", padx=14, pady=12)
            self.tabs.add(page, text=title)
            pages.append(page)
        intro, planner, listening, modes, practice = pages
        heading = (app.normal[0], 14, "bold")

        line(intro, "Welcome. Let’s start small.", heading)
        line(intro, "Type a short request like “Open calculator”. You can preview what Cloudy "
                    "would do before letting it act.")
        line(intro, "Ready with just your keyboard", app.bold, _BLUE)
        line(intro, "Native understands built-in commands without an account. A planner for other "
                    "requests and a microphone for voice are both optional.")
        line(intro, "Nothing starts as you look around. Skip any time and come back with Set up.",
             app.normal, _MUTED)
        line(intro, "Done or Skip remembers only that you finished this tour.", app.small, _MUTED)

        line(planner, "How should Cloudy help?", heading)
        line(planner, "Explore the options, then press Use to apply your choice for this session. "
                      "Switching planners turns off image sharing.", app.small, _MUTED)
        self.provider = ttk.Combobox(planner, values=tuple(_PLANNERS), state="readonly", font=app.bold)
        current = app.provider_name.get()
        self.provider.set(current)
        self.provider.pack(fill="x", pady=(0, 6))
        self.detail = line(planner, _PLANNERS[current], height=5)
        self.provider.bind("<<ComboboxSelected>>", self._details)
        line(planner, "Built-in commands skip the planner. Even in Guide, a selected planner can receive "
                      "unmatched requests or transcripts, platform, app context and recent steps. "
                      "Images, if enabled, can show private or overlapping windows. Keep keys out of "
                      "the request and model fields.", app.small, _MUTED)
        self.planner_hint = ("On Wayland, select Guide only before applying a planner." if app.launch_only else
                             "Choose a model in the main window if needed. Use Set up to return.")
        self.planner_note = line(planner, self.planner_hint, app.small, _MUTED)
        choices = tk.Frame(planner, bg="white")
        choices.pack(fill="x")
        self.apply_planner = button(choices, f"Use {current}", self._planner, True)
        self.apply_planner.pack(side="left")
        self.ollama_download = button(choices, "Open Ollama download page", self._ollama)
        if current == "Ollama":
            self.ollama_download.pack(side="right")

        line(listening, "Speak when you’re ready", heading)
        line(listening, "Optional · We recommend Parakeet v3 for local speech recognition. "
                        "The words follow the same rules as typed requests.")
        line(listening, "Install optional packages from Cloudy’s folder in the same Python environment. "
                        "Linux may need PortAudio. See docs/voice.md.", app.small, _MUTED)
        self.command = tk.StringVar(win, "python -m pip install -r requirements-optional.txt")
        ttk.Entry(listening, textvariable=self.command, state="readonly", font=app.normal).pack(
            fill="x", pady=(0, 6))
        self.health = line(listening, "", app.small, _MUTED, height=2)
        line(listening, "The button checks files and downloads what’s needed from Hugging Face "
                        "(about 670 MB on first use). It won’t start the mic.", app.small, _MUTED)
        actions = tk.Frame(listening, bg="white")
        actions.pack(fill="x", pady=(0, 6))
        self.download = button(actions, "Download / verify Parakeet", self.start)
        self.download.pack(side="left")
        self.choose_input = button(actions, "Choose input", self._input)
        self.choose_input.pack(side="right")
        self.progress = ttk.Progressbar(listening, mode="determinate", maximum=1)
        self.progress.pack(fill="x", pady=(0, 4))
        self.note = line(listening, "Keep Default input or use Find inputs. Hold F8 to speak and release to send. "
                         "Listen submits phrases until muted.", app.small, _BLUE, height=2)

        line(modes, "Choose how much to do", heading)
        line(modes, "Guide only   ·   Alt+G", app.bold, _BLUE)
        line(modes, "See the next step without taking an action. An optional planner can still receive data.")
        line(modes, "Act   ·   Alt+A", app.bold, _BLUE)
        line(modes, "Run real commands. Keep the intended app just behind Cloudy. "
                    "Your browser contacts websites and sends searches to Google or YouTube.")
        line(modes, "Background   ·   Alt+B", app.bold, _BLUE)
        line(modes, "Append a single “Type …” request to a supported editor you pick. No planner or images.")
        line(modes, "Wayland supports launches, web requests and drawing in Act. Background is unavailable."
             if app.launch_only else "Stop or Esc in Cloudy clears the queue and mutes the mic.", app.small, _MUTED)

        line(practice, "Try a preview", heading)
        line(practice, "Pick a sample to see the local steps. Nothing runs and your draft stays as it is.")
        for sample in ("Open calculator", "Open notes then save", "Draw a star"):
            button(practice, sample, lambda text=sample: self._sample(text)).pack(anchor="w", pady=(0, 5))
        self.example = line(practice, "Your preview will appear here.", app.bold, _BLUE, height=2)
        line(practice, "For your own request, choose Done, select Guide only in Cloudy and type your words. "
                       "Switch to Act when you’re ready.", app.normal, _MUTED)

        footer = tk.Frame(win, bg="white", padx=14, pady=12)
        footer.pack(fill="x")
        self.skip = button(footer, "Skip", self.finish)
        self.skip.pack(side="left")
        self.next = button(footer, "Next", self.advance, True)
        self.next.pack(side="right")
        self.back = button(footer, "Back", lambda: self.tabs.select(self.index - 1))
        self.back.pack(side="right", padx=8)
        self.tabs.bind("<<NotebookTabChanged>>", self._page)
        self._page()

    def show(self):
        self.window.deiconify()
        self.window.lift()
        self.tabs.focus_set()

    def hide(self, event=None):
        self.cancel()
        self.window.withdraw()
        return "break"

    def finish(self):
        if self.installing:
            return
        if not _finish():
            self.counter.configure(text="Couldn’t save · Close with Esc")
            return
        self.hide()
        self.tabs.select(0)

    def _page(self, event=None):
        self.index = self.tabs.index("current")
        self.counter.configure(text=f"{self.index + 1} of {len(_TABS)}")
        self.back.configure(state="normal" if self.index else "disabled")
        last = self.index == len(_TABS) - 1
        self.next.configure(text="Done" if last else "Next",
                            state="disabled" if last and self.installing else "normal")
        if self.index == 2 and not self.checked:
            self.health.configure(text=_speech_check())
            self.checked = True

    def advance(self):
        if self.index == len(_TABS) - 1:
            self.finish()
        else:
            self.tabs.select(self.index + 1)

    def _details(self, event):
        name = self.provider.get()
        self.detail.configure(text=_PLANNERS.get(name, "Choose a planner from the list."))
        self.planner_note.configure(text=self.planner_hint)
        self.apply_planner.configure(text=f"Use {name}" if name in _PLANNERS else "Choose a planner",
                                     state="normal" if name in _PLANNERS else "disabled")
        if name == "Ollama":
            self.ollama_download.pack(side="right")
        else:
            self.ollama_download.pack_forget()

    def _busy(self):
        app = self.app
        if app.closed:
            return True
        if self.installing:
            self.tabs.select(2)
            return True
        if app.mic is not None or app.stopping_mic or app.current is not None or app.pending:
            self.planner_note.configure(text="Mute the microphone and finish queued tasks first.")
            return True
        if app.model_scan is not None or self.link_token is not None:
            self.planner_note.configure(text="Wait for the current setup step to finish, then try again.")
            return True
        return False

    def _planner(self):
        # The main window stays interactive, so check its live state at click time.
        app = self.app
        if self._busy():
            return
        if app.background_mode:
            self.planner_note.configure(text="Leave Background mode in Cloudy before choosing a planner.")
            return
        if app.launch_only and not app.guide.get():
            self._focus(app.guide_choice)
            return
        name = self.provider.get()
        if name not in _PLANNERS:
            return
        if name != app.provider_name.get():
            app.provider_name.set(name)
            app._provider()  # Use the same model and image consent handling as the main picker.
        self.planner_note.configure(text=self.planner_hint)
        self._focus(app.providers if name == "Native" else app.model_box)

    def _ollama(self):
        if self.link_token is not None or self._busy() or self.provider.get() != "Ollama":
            return
        from .gui import _background

        desktop = self.app.desktop

        def open_page():
            desktop.open_web(_OLLAMA_DOWNLOAD, browser="browser")
            return True

        self.link_token = object()
        self.ollama_download.configure(state="disabled")
        self.planner_note.configure(text=self.planner_hint)
        try:
            _background(self.app.events, "setup", self.link_token, open_page)
        except RuntimeError:
            self.receive(self.link_token, None)

    def _input(self):
        if self.app.mic is not None or self.app.stopping_mic:
            self.note.configure(text="Mute the microphone before changing inputs.")
            return
        self._focus(self.app.device if self.app.inputs[1:] else self.app.scan)

    def _focus(self, widget):
        if self.installing:
            self.tabs.select(2)
            return
        self.window.withdraw()
        self.app.root.lift()
        widget.focus_set()

    def _sample(self, text):
        steps = local_plan(text)
        self.example.configure(text=" → ".join(describe(step) for step in steps) if steps else "No local steps.")

    @property
    def installing(self):
        return self.token is not None

    def start(self):
        if self.installing or self.app.closed:
            return
        if self.app.mic is not None or self.app.stopping_mic:
            self.note.configure(text="Mute the microphone before checking the model.")
            return
        self.token = threading.Event()
        self.download.configure(state="disabled")
        self.choose_input.configure(state="disabled")
        self.skip.configure(text="Cancel download", command=self.cancel)
        self.note.configure(text="Checking Parakeet files… Closing setup cancels the download.")
        self.progress.configure(maximum=1, value=0)
        try:
            # On quit Tk closes immediately. Let the installer finish rollback or staging cleanup.
            threading.Thread(target=_install, args=(self.app.events, self.token),
                             name="CloudyParakeet", daemon=False).start()
        except RuntimeError:
            self.receive(self.token, "failed")

    def cancel(self):
        if self.installing:
            self.token.set()
            if not self.app.closed:
                self.skip.configure(text="Cancelling…", state="disabled")
                self.note.configure(text="Waiting for the download to stop…")

    def receive(self, token, value):
        if token is not None and token is self.link_token:
            self.link_token = None
            self.ollama_download.configure(state="normal")
            if self.provider.get() == "Ollama":
                self.planner_note.configure(text=self.planner_hint if value else
                                            f"Couldn’t open the browser. Visit {_OLLAMA_DOWNLOAD}")
            return
        if token is None or token is not self.token:
            return
        if isinstance(value, tuple):
            if not token.is_set():
                done, total = value
                self.progress.configure(maximum=total, value=done)
                self.note.configure(text=f"{done} of {total} files verified")
            return
        if token.is_set():
            value = "cancelled"
        self.token = None
        self.download.configure(state="normal")
        self.choose_input.configure(state="normal")
        self.skip.configure(text="Skip", command=self.finish, state="normal")
        self._page()
        self.health.configure(text=_speech_check(verified=value == "verified"))
        if value == "verified":
            self.progress.configure(maximum=1, value=1)
            self.note.configure(text="Parakeet files verified. Check the packages above, then use Find inputs "
                                "or keep Default input. Hold F8 to speak and release to send.")
        else:
            self.progress.configure(maximum=1, value=0)
            self.note.configure(text="Download cancelled. Choose Download / verify to try again."
                                if value == "cancelled" else "Couldn’t verify Parakeet. Check your connection, "
                                "free space and file permissions, then retry.")
