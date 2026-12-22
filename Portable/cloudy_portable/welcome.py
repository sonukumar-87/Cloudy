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
_OLLAMA_DOCS = "https://docs.ollama.com/"
_OLLAMA_MODEL = "qwen3-vl:2b"
_OLLAMA_HINT = ("Empty list? Check that Ollama is running at 127.0.0.1:11434. "
                "After the download finishes, try Find models again.")
_PLANNERS = {
    "Native": "Ready now. No account, model or API fee. Native handles built-in commands locally "
              "and stops on other requests. Links and searches still use your browser. "
              "For a local AI planner, choose Ollama above.",
    "Ollama": f"1. Install and start Ollama ({_OLLAMA_DOWNLOAD}).\n"
              "2. Copy the ollama pull command above.\n"
              "3. Run it in PowerShell or a terminal to get the model.\n"
              "4. Choose Use Ollama, then Find models.\n"
              f"5. Select {_OLLAMA_MODEL} to run locally without API fees.",
    "Codex": "Install the Codex CLI on PATH. Run codex login and sign in with ChatGPT. "
             "Use Find models or leave Model blank for the default. Requests go to OpenAI. "
             "Your account limits apply.",
    "OpenAI": "Set OPENAI_API_KEY in your environment before starting Cloudy. Enter a model ID "
              "in Model. OpenAI bills API use separately from ChatGPT.",
    "OpenRouter": "Set OPENROUTER_API_KEY before starting Cloudy. Enter a model ID or use Find models "
                  "to fetch the public catalog online without a key. OpenRouter and the model provider "
                  "receive requests. Costs depend on the model.",
}
_PACKAGES = ("sounddevice", "numpy", "onnx-asr", "onnxruntime")
_NAVY, _MUTED, _BLUE, _TINT = "#182540", "#52647e", "#2855cf", "#eaf0ff"
_TABS = ("Welcome", "Planner", "Listening", "Modes", "Try it")
_LISTEN_HELP = ("Hold F8 in Cloudy to talk. Release to send. Listen submits each phrase until Mute. "
                "Anyone nearby can be heard.")


def _speech_check(*, verified=False):
    try:
        report = voice.doctor()
    except Exception:
        return "Couldn’t check Parakeet files. Typing is still available."
    missing = [name for name in _PACKAGES if report.get(name) != "present"]
    if repair := voice.bundled_repair():
        packages = f"Speech libraries missing. {repair}" if missing else "Speech libraries found"
    else:
        packages = "Check " + ", ".join(missing) if missing else "Packages found"
    model = {"present (unchecked)": "Model verified" if verified else "Model found, unverified",
             "missing": "Model missing",
             "incomplete": "Model incomplete"}.get(report.get("model"), "Model unavailable")
    return f"Parakeet  ·  {model}  ·  {packages}"


class Welcome:
    """One non-modal window per preview. Going to a control keeps the current page."""

    def __init__(self, app):
        from tkinter import ttk

        self.app = app
        self.token = None
        self.link_token = None
        self.checked = False
        self._speech_choice = getattr(app, "speech_choice", None)
        tk = app.tk
        win = self.window = tk.Toplevel(app.root, bg="white")
        win.withdraw()
        win.maxsize(600, 640)
        win.title("Set up Cloudy")
        win.transient(app.root)
        win.protocol("WM_DELETE_WINDOW", self.hide)
        win.bind("<Escape>", self._escape)

        # Keep the tour within its client area at higher DPI. Negative sizes
        # are pixels in Tk and don't change other windows' scaling or fonts.
        large = int(win.winfo_pixels("10p")) > 15
        wrap = min(516, int(win.winfo_pixels("348p")))

        def fit(face):
            if not large:
                return face
            family, points, *style = face
            return (family, -round(points * 1.5), *style)

        def button(parent, title, command, primary=False):
            return tk.Button(parent, text=title, command=command, font=fit(app.bold),
                             bg=_BLUE if primary else _TINT, fg="white" if primary else _BLUE,
                             activebackground="#dae5ff", activeforeground=_NAVY, relief="flat",
                             highlightthickness=2, highlightcolor=_NAVY, bd=0, padx=10, pady=5,
                             takefocus=True, cursor="hand2")

        def line(parent, text, font=None, color=_NAVY, **options):
            label = tk.Label(parent, text=text, bg="white", fg=color, anchor="w", justify="left",
                             wraplength=wrap, font=fit(font or app.normal), **options)
            label.pack(fill="x", pady=(0, 4 if parent is listening else 8))
            return label

        banner = tk.Frame(win, bg=_TINT, padx=16, pady=10)
        banner.pack(fill="x")
        if app.logo:
            tk.Label(banner, image=app.logo, bg=_TINT).pack(side="left", padx=(0, 8))
        tk.Label(banner, text="Set up Cloudy", font=fit((app.normal[0], 15, "bold")),
                 bg=_TINT, fg=_NAVY).pack(side="left")
        self.counter = tk.Label(banner, bg=_TINT, fg=_BLUE, font=fit(app.bold))
        self.counter.pack(side="right")

        # Leave room for the notebook theme's own margins at high DPI.
        inset = 6 if large else 14
        self.tabs = ttk.Notebook(win, takefocus=True)
        self.tabs.pack(fill="both", expand=True, padx=inset, pady=(12, 0))
        pages = []
        for title in _TABS:
            page = tk.Frame(self.tabs, bg="white", padx=inset, pady=12)
            self.tabs.add(page, text=title)
            pages.append(page)
        intro, planner, listening, modes, practice = pages
        heading = (app.normal[0], 14, "bold")

        line(intro, "Start with a preview", heading)
        line(intro, "Cloudy starts in Act, which runs commands. To preview instead, select Guide only "
                    "(Alt+G) in the main window. Type a request and press Enter.")
        self.try_sample = button(intro, "Preview “Open calculator”", self._try_sample)
        self.try_sample.pack(anchor="w", pady=(0, 10))
        line(intro, "Typing works right away", app.bold, _BLUE)
        line(intro, "Native handles built-in commands without an account. For local AI, "
                    "open Planner and choose Ollama. For voice input or spoken replies, open Listening.")
        line(intro, "Done or Skip saves only that you finished this tour. Close with × to leave it "
                    "unfinished. Reopen anytime with Set up.", app.small, _MUTED)

        line(planner, "How should Cloudy help?", heading)
        line(planner, "Press Use to choose a planner for this session. Switching planners turns off "
                      "image sharing and paid speech.", app.small, _MUTED)
        picker = tk.Frame(planner, bg="white")
        picker.pack(fill="x", pady=(0, 6))
        self.provider = ttk.Combobox(picker, values=tuple(_PLANNERS), state="readonly",
                                     width=14, font=fit(app.bold))
        current = self._active_planner = app.provider_name.get()
        self.provider.set(current)
        self.provider.pack(side="left", fill="x", expand=True)
        self.detail = line(planner, _PLANNERS[current], height=5)
        self.provider.bind("<<ComboboxSelected>>", self._details)
        line(planner, "Built-in commands skip the planner. Even in Guide, a selected planner can receive "
                      "unmatched requests or transcripts, platform, app context and recent steps. "
                      "Images, if enabled, can show private or overlapping windows. Keep keys out of "
                      "the request and model fields.", app.small, _MUTED)
        self.planner_hint = self._hint(current)
        self.planner_note = line(planner, self.planner_hint, app.small, _MUTED)
        choices = tk.Frame(planner, bg="white")
        choices.pack(fill="x")
        self.apply_planner = button(choices, f"Use {current}", self._planner, True)
        self.apply_planner.pack(side="left")
        self.ollama_download = button(choices, "Download page", self._ollama)
        self.ollama_docs = self.pull_command = None
        self.pull = tk.StringVar(win, f"ollama pull {_OLLAMA_MODEL}")

        def links(name):
            if name == "Ollama" and self.ollama_docs is None:
                # A selectable example only. Cloudy never runs the command or changes the clipboard.
                self.pull_command = ttk.Entry(picker, textvariable=self.pull, state="readonly",
                                              width=26, font=fit(app.normal), exportselection=False)
                self.pull_command.pack(side="left", padx=(6, 0), fill="x", expand=True)
                self.ollama_download.pack(side="left", padx=6)
                self.ollama_docs = button(choices, "Ollama docs", lambda: self._ollama(docs=True))
                self.ollama_docs.pack(side="left")
                if self.link_token is not None:
                    self.ollama_docs.configure(state="disabled")
            elif name != "Ollama" and self.ollama_docs is not None:
                self.pull_command.destroy()
                self.pull_command = None
                self.ollama_download.pack_forget()
                self.ollama_docs.destroy()
                self.ollama_docs = None

        self._links = links
        links(current)

        speech = tk.Frame(listening, bg="white")
        speech.pack(fill="x", pady=(0, 6))
        tk.Label(speech, text="Input and replies", bg="white", fg=_NAVY, font=fit(heading)).pack(side="left")
        self.voice_options = button(speech, "Voice options", self._voice_options, True)
        self.voice_options.pack(side="right")
        line(listening, "Parakeet v3 recognizes speech locally. Replies start off.")
        system_voice = "Windows has a built-in voice." if sys.platform == "win32" else "Linux needs espeak-ng."
        line(listening, "For spoken status, open Voice options, choose System and press Apply. "
                        f"{system_voice} No Parakeet download needed for replies.", app.small)
        line(listening, "OpenAI bills GPT Live (streamed mic audio) and GPT replies (status text) "
                        "separately from ChatGPT. Both need OPENAI_API_KEY.", app.small, _MUTED)
        if getattr(sys, "frozen", False):
            audio = " Linux may need PortAudio (libportaudio2 on Ubuntu)." if sys.platform.startswith("linux") else ""
            line(listening, f"Speech libraries are included.{audio}", app.small, _MUTED)
        else:
            line(listening, "For speech input or GPT replies, run this in Cloudy’s folder and Python "
                            "environment. Linux may need PortAudio. See docs/voice.md.", app.small, _MUTED)
            self.command = tk.StringVar(win, "python -m pip install -r requirements-optional.txt")
            ttk.Entry(listening, textvariable=self.command, state="readonly", font=fit(app.normal)).pack(
                fill="x", pady=(0, 6))
        self.health = line(listening, "", app.small, _MUTED, height=2)
        line(listening, "For local input, choose Download / verify Parakeet. It gets missing or damaged files "
                        "from Hugging Face (about 670 MB initially). The mic stays off.", app.small, _MUTED)
        actions = tk.Frame(listening, bg="white")
        actions.pack(fill="x", pady=(0, 6))
        self.download = button(actions, "Download / verify Parakeet", self.start)
        self.download.pack(side="left")
        self.choose_input = button(actions, "Choose input", self._input)
        self.choose_input.pack(side="right")
        self.progress = ttk.Progressbar(listening, mode="determinate", maximum=1)
        self.progress.pack(fill="x", pady=(0, 4))
        self.note = line(listening, _LISTEN_HELP, app.small, _BLUE, height=2)
        win.bind("<FocusIn>", self.refresh_voice)

        line(modes, "Choose a mode for new requests", heading)
        line(modes, "Guide only   ·   Alt+G", app.bold, _BLUE)
        line(modes, "Preview without acting. A planner can receive your request and enabled images."
             if app.launch_only else
             "A planner can receive your request and enabled images. Cloudy can point without clicking.")
        line(modes, "Act   ·   Alt+A", app.bold, _BLUE)
        line(modes, "On Wayland, open apps or websites, search or draw. Choose Guide only to use a planner."
             if app.launch_only else "Run commands. Keep the target app just behind Cloudy for foreground actions.")
        line(modes, "Your browser contacts sites and sends searches to Google or YouTube.", app.small, _MUTED)
        if app.launch_only:
            line(modes, "Background is unavailable on Wayland.", app.bold, _BLUE)
        else:
            line(modes, "Background   ·   Alt+B", app.bold, _BLUE)
            editors = ("Use classic Notepad on Windows. Put the caret at the end."
                       if sys.platform == "win32" else "On X11, use gedit, Xed or Mousepad with AT-SPI.")
            line(modes, f"{editors} Leave the editor visible behind Cloudy. Choose Find editors, "
                        "pick a document and enter “Type hello”. Append sends it immediately without "
                        "switching apps. No planner or images.")
            line(modes, "Add edit prepares up to four edits, one per app process. For two edits, "
                        "leave the request box empty and choose Run 2.", app.small, _MUTED)
        line(modes, "Stop or Esc in Cloudy clears the queue and mutes the mic.", app.small, _MUTED)

        line(practice, "Try a preview", heading)
        line(practice, "Pick a sample to see the local steps. Nothing runs and your draft stays as it is.")
        for sample in ("Open calculator", "Open notes then save", "Draw a star"):
            button(practice, sample, lambda text=sample: self._sample(text)).pack(anchor="w", pady=(0, 5))
        self.example = line(practice, "Your preview will appear here.", app.bold, _BLUE, height=2)
        line(practice, "For your own request, choose Done, select Guide only in Cloudy and type your words. "
                       "Switch to Act when you’re ready.", app.normal, _MUTED)

        footer = tk.Frame(win, bg="white", padx=14, pady=12)
        footer.pack(side="bottom", before=self.tabs, fill="x")
        self.skip = button(footer, "Skip", self.finish)
        self.skip.pack(side="left")
        self.next = button(footer, "Next", self.advance, True)
        self.next.pack(side="right")
        self.back = button(footer, "Back", lambda: self.tabs.select(self.index - 1))
        self.back.pack(side="right", padx=8)
        self.tabs.bind("<<NotebookTabChanged>>", self._page)
        self._page()

    def show(self):
        # Keep a mid-tour preview only while the main picker is unchanged.
        current = self.app.provider_name.get()
        if current != self._active_planner:
            self._active_planner = current
            self.provider.set(current)
            self._details()
        elif self.app.launch_only:
            # Guide can be enabled in the main window while setup is hidden.
            self.planner_hint = self._hint(self.provider.get())
            self.planner_note.configure(text=self.planner_hint)
        self.refresh_voice()
        self.window.deiconify()
        self.window.lift()
        self.tabs.focus_set()

    def hide(self, event=None):
        self.cancel()
        self.window.withdraw()
        return "break"

    def _escape(self, event):
        self.app._stop()
        return self.hide()

    def finish(self):
        if self.installing:
            return
        if not _finish():
            self.counter.configure(text="Couldn’t save · Use × to close")
            return
        self._active_planner = None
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

    def _hint(self, name):
        if self.app.launch_only and not self.app.guide.get():
            return f"On Wayland, select Guide only in Cloudy, then reopen Set up → Planner and click Use {name}."
        if name == "Ollama":
            return _OLLAMA_HINT
        return "Choose a model in the main window if needed. Use Set up to return."

    def _details(self, event=None):
        name = self.provider.get()
        self.detail.configure(text=_PLANNERS.get(name, "Choose a planner from the list."))
        self.planner_hint = self._hint(name)
        self.planner_note.configure(text=self.planner_hint)
        self.apply_planner.configure(text=f"Use {name}" if name in _PLANNERS else "Choose a planner",
                                     state="normal" if name in _PLANNERS else "disabled")
        self._links(name)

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
        self._active_planner = name
        self.planner_note.configure(text=self.planner_hint)
        target = app.providers if name == "Native" else app.model_box
        if name == "Ollama" and not app.model.get().strip() and not app.model_box.cget("values"):
            # Leave discovery to the separate Find models click.
            target = app.scan_models
        self._focus(target)

    def _ollama(self, *, docs=False):
        if self.link_token is not None or self._busy() or self.provider.get() != "Ollama":
            return
        from .gui import _background

        desktop = self.app.desktop
        url = self._link_url = _OLLAMA_DOCS if docs else _OLLAMA_DOWNLOAD
        cancelled = self.link_token = threading.Event()

        def open_page():
            if cancelled.is_set():
                return None
            desktop.open_web(url, browser="browser")
            return True

        self.ollama_download.configure(state="disabled")
        self.ollama_docs.configure(state="disabled")
        self.planner_note.configure(text=self.planner_hint)
        try:
            _background(self.app.events, "setup", cancelled, open_page)
        except RuntimeError:
            self.receive(cancelled, None)

    def _voice_options(self):
        if self.app.closed or self.installing:
            return
        self.hide()
        self.app._open_voice_options()

    def refresh_voice(self, event=None):
        """Discard notices from the previous speech choice without hiding install progress."""
        choice = getattr(self.app, "speech_choice", None)
        if not self.app.closed and not self.installing and choice != self._speech_choice:
            self._speech_choice = choice
            self.note.configure(text=_LISTEN_HELP)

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

    def _try_sample(self):
        self.tabs.select(len(_TABS) - 1)
        self._sample("Open calculator")
        self.tabs.focus_set()

    def _sample(self, text):
        steps = local_plan(text)
        self.example.configure(text=" → ".join(describe(step) for step in steps) if steps else "No local steps.")

    @property
    def installing(self):
        return self.token is not None

    def _sync_voice_options(self):
        self.voice_options.configure(state="disabled" if self.installing else "normal")
        # The main window can open Voice options independently of this tour.
        if self.app.voice_options is not None:
            self.app.voice_options._refresh()

    def start(self):
        if self.installing or self.app.closed:
            return
        if self.app.mic is not None or self.app.stopping_mic:
            self.note.configure(text="Mute the microphone before checking the model.")
            return
        self.token = threading.Event()
        self.download.configure(state="disabled")
        self.choose_input.configure(state="disabled")
        self._sync_voice_options()
        self.skip.configure(text="Cancel download", command=self._cancel_download)
        self.note.configure(text="Checking Parakeet files… Closing setup cancels the download.")
        self.progress.configure(maximum=1, value=0)
        try:
            # On quit Tk closes immediately. Let the installer finish rollback or staging cleanup.
            threading.Thread(target=_install, args=(self.app.events, self.token),
                             name="CloudyParakeet", daemon=False).start()
        except RuntimeError:
            self.receive(self.token, "failed")

    def cancel(self):
        """Stop pending setup work. A browser launch already handed to the OS cannot be recalled."""
        if self.link_token is not None:
            self.link_token.set()
        self._cancel_download()

    def _cancel_download(self):
        if self.installing and not self.token.is_set():
            self.token.set()
            if not self.app.closed:
                self.skip.configure(text="Cancelling…", state="disabled")
                self.note.configure(text="Waiting for the download to stop…")

    def receive(self, token, value):
        if token is not None and token is self.link_token:
            self.link_token = None
            self.ollama_download.configure(state="normal")
            if self.ollama_docs is not None:
                self.ollama_docs.configure(state="normal")
            if not token.is_set() and self.provider.get() == "Ollama":
                failure = ("Couldn’t open the browser. Cloudy supports Chrome, Edge or Firefox "
                           "as the Windows default." if sys.platform == "win32"
                           else "Couldn’t open the browser.")
                self.planner_note.configure(text=self.planner_hint if value else
                                            f"{failure} Visit {self._link_url}")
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
        self._sync_voice_options()
        self.skip.configure(text="Skip", command=self.finish, state="normal")
        self._page()
        self.health.configure(text=_speech_check(verified=value == "verified"))
        if value == "verified":
            self.progress.configure(maximum=1, value=1)
            if getattr(sys, "frozen", False):
                self.note.configure(text="Parakeet files verified. Choose Parakeet in Voice options for local input.")
            else:
                self.note.configure(text="Parakeet files verified. Check the packages above. "
                                    "Choose local input in Voice options to use Parakeet.")
        else:
            self.progress.configure(maximum=1, value=0)
            self.note.configure(text="Download cancelled. Choose Download / verify to try again."
                                if value == "cancelled" else "Couldn’t verify Parakeet. Check your connection, "
                                "free space and file permissions, then retry.")
