"""Cloudy's portable Tk preview. Importing this module opens no windows or devices."""

from __future__ import annotations

import math
import queue
import sys
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from urllib.parse import urlsplit

from . import engine, voice
from .openai_speech import MODELS, VOICES
from .replies import Replies
from .speech_options import VOICE_SETUP_PENDING as _VOICE_SETUP_PENDING, SpeechChoice, VoiceOptions
from .commands import SHAPES, local_plan, request_shape
from .planners import _valid_model, codex_models, installed_models, openrouter_catalog, planner_for
from .tray import (IMAGE_RECIPIENTS as _RECIPIENTS, TASK_CATEGORIES as _CATEGORIES,
                   TASK_OUTCOMES as _OUTCOMES, PACE_LABEL, QuickTray, RecentTask)


_PROVIDERS = {"Native": "native", "Ollama": "ollama", "Codex": "codex", "OpenAI": "openai",
              "OpenRouter": "openrouter"}
_BG, _CARD, _INK, _MUTED = "#f2f5fa", "#ffffff", "#182540", "#52647e"
_BLUE, _TINT, _EDGE, _GREEN = "#2855cf", "#eaf0ff", "#d9e0ed", "#087862"
# Match both "mic" and "microphone", including progress text after the name.
_MIC_STARTING = ("Preparing local speech", "Starting mic", "Reconnecting mic")
_SAVED_LIMIT = 6
_MINIMIZE_TIMEOUT = 1.6
_MINIMIZE_POLL_MS = 40
_SLOW_SETTLE = 0.46
# No model text, user words or window titles in a spoken status.
_SPOKEN_STATUS = {
    "guide": "The next step is on screen.", "sent": "Sent.", "answer": "Your answer is ready.",
    "ask": "I need your input.", "changed": "The target changed.", "failed": "I couldn’t finish that.",
    "limit": "I reached the step limit.", "timeout": "Time ran out.", "unverified": "Please check the result.",
    "drawing_error": "I couldn’t draw that.", "finished": "Done.",
}


def _web_hint(action, guide):
    # Use the parsed route, never copy the address or query into a label.
    if guide:
        return "Guide only · Preview the browser request without opening it."
    url = urlsplit(action.value)
    search = {("www.google.com", "/search"): "Google", ("www.youtube.com", "/results"): "YouTube"}
    service = search.get((url.hostname, url.path))
    detail = f"Your browser sends the search to {service}." if service else "Your browser contacts the requested site."
    return detail + " No planner or images."


@dataclass(eq=False)
class _VoiceToken:
    # Worker callbacks can read this flag without touching Tk variables.
    guide: bool
    waiting_for_signal: bool = False
    hold: str | int | None = None
    handle: object = field(default=None, repr=False)
    released: bool = False
    preview_turn: object = field(default_factory=object, repr=False)


@dataclass(eq=False)
class _Job:
    text: str = field(repr=False)
    spoken: bool
    provider: str
    model: str = field(repr=False)
    images: bool
    guide: bool
    cancel: threading.Event = field(default_factory=threading.Event)
    error: str = ""
    target: object = field(default=None, repr=False)
    started: float = field(default_factory=time.monotonic)
    in_window: bool = False
    minimize_deadline: float | None = None
    dispatched: bool = False
    slow: bool = False
    process: int | None = None
    group: list[str] | None = None
    slot: int = 0
    edit_done: threading.Event = field(default_factory=threading.Event, init=False, repr=False)
    draw_done: threading.Event = field(default_factory=threading.Event, init=False, repr=False)
    stop_requested: bool = field(default=False, init=False)
    guide_mark: tuple[engine.Surface, tuple[int, int]] | None = field(default=None, init=False, repr=False)

    def finish(self, events, result):
        # Publish completion before notifying Tk. Stop can run between these
        # two operations, or while the notification is still in the queue.
        if self.target is not None:
            self.edit_done.set()
        events.put(("done", self, result))

    def needs_minimize(self, launch_only):
        # Local instructions and the Wayland chooser don't need foreground context.
        if (self.spoken and not self.in_window) or self.target is not None:
            return False
        plan = local_plan(self.text)
        if plan and all(step.kind == "draw" for step in plan):
            return False
        if plan and plan[0].kind == "web":
            return False  # The browser receives a URL directly, including on Wayland.
        if self.guide and (launch_only or self.provider == "native" or plan):
            return False
        return True

    def summary(self, plan) -> tuple[str, str]:
        # Never interpolate a command, target, model, transcript or reply into history.
        if not plan:
            code = "planner" if self.provider != "native" else "other"
        elif len(plan) > 1:
            code = "steps"
        else:
            code = plan[0].kind if plan[0].kind in _CATEGORIES else "local"
        category = f"{len(plan)} local steps" if code == "steps" else _CATEGORIES[code]
        source = "Voice" if self.spoken else "Typed"
        mode = "Background" if self.target is not None else "Guide" if self.guide else "Act"
        return ("append" if self.target is not None else code), f"{source}  ·  {mode}  ·  {category}"


def _show_marker(x=None, y=None):
    if sys.platform == "win32":
        from .windows_marker import show
    elif sys.platform == "linux":
        from .linux_marker import show
    else:
        raise RuntimeError("No desktop marker on this platform.")
    return show(x, y)


def _capture(surface):
    if sys.platform != "win32":
        return engine.capture(surface)
    # bounds() restores its caller's context. ImageGrab runs later on this thread.
    import ctypes as C
    change = C.WinDLL("user32", winmode=0x800).SetThreadDpiAwarenessContext
    change.argtypes, change.restype = (C.c_void_p,), C.c_void_p
    previous = change(-4)
    if not previous:
        raise engine.Changed("Physical capture coordinates unavailable.")
    try:
        return engine.capture(surface)
    finally:
        if not change(previous):
            raise engine.Changed("Could not restore capture coordinates.")


class _WindowsWindow:
    """Only the Tk thread may act on its own, still-current wrapper window."""

    def __init__(self, root):
        import ctypes as C
        user = self.user = C.WinDLL("user32", winmode=0x800)
        user.GetAncestor.argtypes, user.GetAncestor.restype = (C.c_void_p, C.c_uint32), C.c_void_p
        user.GetWindowThreadProcessId.argtypes = (C.c_void_p, C.c_void_p)
        user.GetWindowThreadProcessId.restype = C.c_uint32
        user.PostMessageW.argtypes = (C.c_void_p, C.c_uint32, C.c_size_t, C.c_ssize_t)
        user.PostMessageW.restype = C.c_int
        user.IsIconic.argtypes, user.IsIconic.restype = (C.c_void_p,), C.c_int
        user.GetForegroundWindow.argtypes, user.GetForegroundWindow.restype = (), C.c_void_p
        user.ShowWindowAsync.argtypes, user.ShowWindowAsync.restype = (C.c_void_p, C.c_int), C.c_int
        self.hwnd = self._wrapper(root)

    def _wrapper(self, root):
        hwnd = self.user.GetAncestor(root.winfo_id(), 2)  # GA_ROOT
        if not hwnd or self.user.GetWindowThreadProcessId(hwnd, None) != threading.get_native_id():
            raise RuntimeError("Cloudy window unavailable")
        return hwnd

    def minimize(self):
        # Let Tk return from the button/key callback before Windows delivers
        # FocusOut and Unmap. WM_SYSCOMMAND / SC_MINIMIZE yields foreground.
        if not self.user.PostMessageW(self.hwnd, 0x0112, 0xF020, 0):
            raise RuntimeError("Cloudy could not minimize")

    def ready(self, root):
        return (self._wrapper(root) == self.hwnd and self.user.IsIconic(self.hwnd)
                and self.user.GetForegroundWindow() != self.hwnd)

    def restore(self, root):
        if self._wrapper(root) == self.hwnd and self.user.IsIconic(self.hwnd):
            # Tk deiconify can activate the window on Windows. SW_SHOWNOACTIVATE
            # leaves the user's chosen app in front.
            if not self.user.ShowWindowAsync(self.hwnd, 4):
                raise RuntimeError("Cloudy could not restore")


def _minimize(root):
    if sys.platform != "win32":
        root.iconify()
        return None
    window = _WindowsWindow(root)
    window.minimize()
    return window


def _editor_api():
    if sys.platform == "win32":
        from . import windows_background as api
    elif sys.platform == "linux":
        from . import linux_background as api
    else:
        raise RuntimeError("No supported editor")
    return api


def _append_edit(job, text):
    changed = engine.Result("changed", 0, 0, 0, "The selected editor changed or closed. Choose it again.")
    try:
        editor = _editor_api()
        # A picker pin can expire between Run and the worker's first turn.
        pid = editor.process_key(job.target)
        if job.process is not None and (type(pid) is not int or pid != job.process):
            return changed
    except ValueError:
        return changed
    except Exception:
        return "Could not start background editing. Check the editor setup."
    if job.cancel.is_set():
        return None
    try:
        editor.append(job.target, text)
    except Exception as error:
        # Only explicit adapter codes establish that no insert was sent.
        # Never copy native error text into results or infer success on timeout.
        if isinstance(error, RuntimeError) and len(error.args) == 1 and type(error.args[0]) is str:
            if error.args[0] == "background-changed":
                return changed
            if error.args[0] in ("background-invalid", "background-busy"):
                return "Could not start the edit. Check the request and selected editor."
        return engine.Result("unverified", 0, 0, 0,
                             "Could not verify the edit. Check the document before retrying.")
    return engine.Result("sent", 1, 0, 0, "Appended text in the selected editor.")


def _execute(desktop, job, events):
    """Worker boundary. Only plain data crosses into Tk's event loop."""
    planner = None
    result = None

    def post(kind, value):
        if not job.cancel.is_set():
            events.put((kind, job, value))

    def suggest(surface, point):
        # Tk checks focus once more after the worker has closed the planner.
        job.guide_mark = (surface, point)

    def draw(shape):
        job.draw_done.clear()
        post("draw", shape)
        # A standalone local drawing is already ordered before its "done"
        # message. A chain or planner must wait for Tk before taking another
        # action. In particular, never send a key after a failed highlight.
        if not use_planner and len(local_plan(job.text) or ()) == 1:
            return
        deadline = time.monotonic() + 3
        while not job.cancel.is_set() and not job.draw_done.wait(0.04):
            if time.monotonic() >= deadline and not job.cancel.is_set():
                job.error = "The drawing window didn’t respond. Try again."
                job.cancel.set()

    try:
        if job.cancel.is_set():
            return
        if job.target is not None:
            plan = local_plan(job.text)
            if job.guide or not plan or len(plan) != 1 or plan[0].kind != "type":
                result = "Background accepts only a single Type request."
                return
            result = _append_edit(job, plan[0].value)
            return
        use_planner = request_shape(job.text) == "planner" and job.provider != "native"
        if use_planner:
            try:
                planner = planner_for(job.provider, job.model)
            except ValueError:
                result = "Check the selected planner and model name."
                return
        visual = use_planner and job.images
        if not job.cancel.is_set():
            runner = engine.Engine(
                desktop, planner=planner, visual=visual, guide=job.guide, grab=_capture,
                guide_point=suggest if job.guide and visual else None,
                draw=draw, status=lambda text: post("status", text),
                **({"settle": _SLOW_SETTLE} if job.slow else {}),
            )
            result = runner.run(job.text, job.cancel)
    except Exception:
        # Keep input, system paths and provider errors out of logs.
        result = "Couldn’t finish the request. Check the planner and the active app."
    finally:
        if planner is not None:
            try:
                planner.close()
            except Exception:
                result = "Planner cleanup failed. Check the active app before retrying."
        job.finish(events, result)


def _background(events, kind, token, function):
    def work():
        try:
            value = function()
        except Exception:
            value = None
        events.put((kind, token, value))
    threading.Thread(target=work, daemon=True).start()


def _mark(tk, parent):
    folder = Path(__file__).resolve().parent
    for path in (folder / "CloudMark.png", folder.parent.parent / "App" / "Resources" / "CloudMark.png"):
        try:
            if path.is_file():
                # Automatic format detection can select a system icon on Tk Aqua.
                image = tk.PhotoImage(master=parent, file=str(path), format="png")
                factor = max(1, math.ceil(max(image.width(), image.height()) / 44))
                return image.subsample(factor, factor)
        except (OSError, tk.TclError):
            continue
    return None


class _Preview:
    def __init__(self, root, desktop):
        import tkinter as tk
        from tkinter import font, ttk

        self.root, self.desktop, self.tk = root, desktop, tk
        self.setup = self.voice_options = None
        self.speech_choice = SpeechChoice()
        self._local_recognizer = voice.LocalRecognizer()
        self.spoken_replies = Replies()
        self.reply_epoch = None
        self._reply_error = None
        self.events, self.pending = queue.SimpleQueue(), deque()
        # The Tk thread owns admission and completion. current stays occupied
        # until the last concurrent edit retires, keeping foreground work serial.
        self._peers: list[_Job] = []
        self._staged: list[_Job] = []
        self._held = deque()
        events = self.events
        self.launch_only = getattr(desktop, "launch_only", lambda: False)() is True
        self.slow_next = False
        self.tray_epoch = {"session": object(), "mic": object(), "pace": object()}
        epoch = self.tray_epoch

        def bind_action(name):
            owner = epoch.get(name, epoch["session"])
            return owner, lambda: events.put(("tray", owner, name))

        self.tray = QuickTray(lambda name: events.put(("tray", epoch.get(name, epoch["session"]), name)),
                              foreground=True, allow_background=not self.launch_only, bind_mic=bind_action,
                              bind_pace=None if self.launch_only else bind_action)
        self.tray_active = True
        self._tray_installing = False
        self._review_edit = False
        self._attention = ""
        self.pressed = {}
        self.background_mode = False
        self.selected_mode = tk.StringVar(root, "act")
        self.target_scan = None
        self.editors = []
        self.one_shot = sys.platform == "linux"
        self._history: deque[tuple[str, RecentTask]] = deque(maxlen=10)
        self.saved: list[str] = []  # Explicit drafts only. Never copy jobs, targets or voice turns.
        self.current = self.mic = self.voice_token = self.overlay = None
        self._marker = self._marker_timer = self._marker_check = None
        self.listening = False
        self.no_signal = False
        self.device_scan = None
        self.mute_token = None
        self.restore = self.closed = self.stopping_mic = False
        self._windows_window = None
        self._start_timer = self._restore_timer = None
        self.inputs = [None]
        # Only OpenRouter has separate input-filtered catalogs. Keep both
        # selections and the last successful lists local to this window.
        self.models: dict[tuple[str, bool], str] = {}
        self.router_catalogs: dict[bool, tuple[str, ...]] = {}
        self._image_publisher = ""
        self._changed_publisher = False
        self.model_scan = self._codex_scan = None
        self.catalog_note = ""
        self.provider = "native"
        self.provider_name = tk.StringVar(root, "Native")
        self.model = tk.StringVar(root)
        self.guide, self.images = tk.BooleanVar(root), tk.BooleanVar(root)
        self.state = tk.StringVar(root, "Ready")
        self.queue_size = tk.StringVar(root)
        self.voice_state = tk.StringVar(root, "Local speech · Microphone off")
        self.notice = tk.StringVar(root)

        root.title("Cloudy · Mic off")
        root.configure(bg=_BG)
        family = font.nametofont("TkDefaultFont", root=root).actual("family")
        self.normal, self.small = (family, 10), (family, 9)
        self.bold = (family, 10, "bold")
        self.logo = _mark(tk, root)
        if self.logo:
            root.iconphoto(True, self.logo)
        page = tk.Frame(root, bg=_BG, padx=18, pady=12)
        page.pack(fill="both", expand=True)
        page.columnconfigure(0, weight=1)
        page.rowconfigure(4, weight=1)

        def label(parent, text, face=None, color=_INK, **options):
            widget = tk.Label(parent, text=text, bg=parent["bg"], fg=color, anchor="w",
                              font=face or self.normal, **options)
            if "wraplength" in options:
                # Let the grid allocate width, even for a very long status.
                widget.configure(width=1)
                widget.bind("<Configure>", lambda event: widget.configure(wraplength=max(1, event.width - 6)))
            return widget

        def button(parent, title, command, bg=_TINT, fg=_BLUE):
            return tk.Button(parent, text=title, font=self.bold, command=command,
                             bg=bg, fg=fg, activebackground="#d9e5ff", activeforeground=_INK,
                             relief="flat", bd=0, takefocus=True, highlightthickness=2,
                             highlightbackground=bg, highlightcolor=_INK,
                             cursor="hand2", padx=10, pady=4)

        def section(row, color=_CARD):
            box = tk.Frame(page, bg=color, padx=12, pady=8,
                           highlightthickness=1, highlightbackground=_EDGE)
            box.grid(row=row, column=0, sticky="nsew", pady=(8, 0))
            return box

        header = tk.Frame(page, bg=_BG)
        header.grid(row=0, column=0, sticky="ew")
        if self.logo:
            label(header, "", image=self.logo).pack(side="left", padx=(0, 8))
        label(header, "Cloudy", (family, 19, "bold")).pack(side="left")
        label(header, "Wayland preview" if self.launch_only else "Preview",
              self.small, _MUTED).pack(side="left", padx=10)
        button(header, "Stop  Esc", self._stop, "#ffe8eb", "#a12239").pack(side="right")
        self.setup_button = button(header, "Set up", self._open_setup)
        self.setup_button.pack(side="right", padx=(0, 8))
        self.voice_settings = button(header, "Voice options", self._open_voice_options)
        self.voice_settings.pack(side="right", padx=(0, 8))
        label(header, "", self.small, _MUTED, textvariable=self.queue_size).pack(side="right", padx=10)

        task = section(1)
        task.columnconfigure(0, weight=1)
        modes = tk.Frame(task, bg=_CARD)
        modes.grid(row=0, column=0, columnspan=2, sticky="ew")
        label(modes, "Request", self.bold).pack(side="left")
        label(modes, "Ctrl+L  ·  F6 sections", self.small, _MUTED).pack(side="left", padx=6)
        for title, mode in (("Guide only", "guide"), ("Background", "background"), ("Act", "act")):
            if mode == "background" and self.launch_only:
                continue
            choice = tk.Radiobutton(modes, text=title, variable=self.selected_mode, value=mode,
                                    command=lambda m=mode: self._select_mode(m == "guide", m == "background"),
                                    bg=_CARD, activebackground=_CARD,
                                    selectcolor=_TINT, fg=_BLUE, font=self.bold, underline=0,
                                    takefocus=True, highlightcolor=_INK)
            choice.pack(side="right", padx=(6, 0))
            if mode == "guide":
                self.guide_choice = choice
        self.mode_hint = label(task, "", self.small, _MUTED, justify="left", wraplength=465)
        self.mode_hint.grid(row=1, column=0, columnspan=2, sticky="ew", pady=(2, 0))
        self.draft = tk.StringVar(root)
        self.entry = tk.Entry(task, textvariable=self.draft, font=(family, 12), fg=_INK, relief="flat",
                              highlightthickness=1, highlightbackground=_EDGE,
                              highlightcolor=_BLUE, insertbackground=_BLUE, exportselection=False)
        self.entry.grid(row=2, column=0, sticky="ew", ipady=7, pady=8, padx=(0, 10))
        self.run_button = button(task, "Run  ↵", self._typed, _BLUE, "white")
        self.run_button.grid(row=2, column=1, sticky="ew")
        self.entry.bind("<Return>", self._typed)
        self.entry.bind("<KP_Enter>", self._typed)
        examples = tk.Frame(task, bg=_CARD)
        examples.grid(row=3, column=0, columnspan=2, sticky="ew")
        label(examples, "Try", self.small, _MUTED).pack(side="left", padx=(0, 6))
        for example in ("Open notes", "Open calculator" if self.launch_only else "New tab", "Draw a star"):
            chip = button(examples, example, lambda text=example: self._example(text), _BG)
            chip.configure(font=self.small, pady=2, padx=6)
            chip.pack(side="left", padx=(0, 6))

        if not self.launch_only:
            self.pace_choice = tk.BooleanVar(root)
            self.pace_button = tk.Checkbutton(
                examples, text=PACE_LABEL, variable=self.pace_choice, command=self._toggle_pace,
                font=self.small, bg=_CARD, activebackground=_CARD, fg=_INK,
                takefocus=True, highlightcolor=_INK, bd=0, pady=0,
            )
            self.pace_button.pack(side="right")

        self.examples = examples
        self.editor_row = tk.Frame(task, bg=_CARD)
        self.editor_row.columnconfigure(0, weight=1)
        self.editor_box = ttk.Combobox(self.editor_row, state="readonly", font=self.normal)
        self.editor_box.grid(row=0, column=0, sticky="ew", padx=(0, 6))
        self.editor_box.bind("<<ComboboxSelected>>", self._refresh_hint)
        self.scan_editors = button(self.editor_row, "Find editors", self._scan_editors, _BG)
        self.scan_editors.grid(row=0, column=1)
        self.add_edit = button(self.editor_row, "Add edit", self._stage_edit, _BG)
        self.undo_edit = button(self.editor_row, "Undo add", self._undo_edit, _BG)
        for col, control in enumerate((self.add_edit, self.undo_edit), 2):
            control.configure(font=self.small, padx=6)
            control.grid(row=0, column=col, padx=(6, 0))
        audio = section(2)
        audio.columnconfigure(2, weight=1)
        self.listen = button(audio, "Listen  Alt+M", self._toggle_mic)
        self.listen.bind("<KeyPress-space>", self._mic_shortcut)
        self.listen.grid(row=0, column=0, sticky="ew", padx=(0, 10))
        self.hold_button = button(audio, "Hold to talk  F8", None)
        self.hold_button.grid(row=0, column=1, padx=(0, 10))
        self.hold_button.bind("<ButtonPress-1>", self._hold_press)
        self.hold_button.bind("<ButtonRelease-1>", self._hold_release)
        self.hold_button.bind("<KeyPress-space>", self._hold_key)
        self.device = ttk.Combobox(audio, state="readonly", width=12, values=("Default input",), font=self.normal)
        self.device.current(0)
        self.device.grid(row=0, column=2, sticky="ew", ipady=3)
        self.scan = button(audio, "Find inputs", self._devices, _BG)
        self.scan.grid(row=0, column=3, padx=(10, 0))
        self.level = ttk.Progressbar(audio, maximum=1, length=74, mode="determinate")
        self.level.grid(row=1, column=0, sticky="ew", pady=(9, 0), padx=(0, 10))
        label(audio, "", self.small, _MUTED, textvariable=self.voice_state, wraplength=400,
              justify="left").grid(row=1, column=1, columnspan=3, sticky="ew", pady=(9, 0))

        options = section(3)
        options.columnconfigure(1, weight=1)
        label(options, "Planner", self.bold).grid(row=0, column=0, sticky="w")
        label(options, "Model", self.bold).grid(row=0, column=1, sticky="w")
        self.providers = ttk.Combobox(options, textvariable=self.provider_name, width=12,
                                       values=tuple(_PROVIDERS), state="readonly", font=self.normal)
        self.providers.grid(row=1, column=0, sticky="ew", pady=6, ipady=3, padx=(0, 10))
        self.providers.bind("<<ComboboxSelected>>", self._provider)
        self.model_box = ttk.Combobox(options, textvariable=self.model, font=self.normal, width=18)
        self.model_box.grid(row=1, column=1, sticky="ew", ipady=3, pady=6)
        self.scan_models = button(options, "Find models", self._models, _BG)
        self.scan_models.grid(row=1, column=2, padx=(10, 0))
        self.image_box = tk.Checkbutton(
            options, variable=self.images, anchor="w", justify="left", wraplength=460,
            font=self.normal, bg=_CARD, activebackground=_CARD, fg=_INK, command=self._images_changed,
        )
        self.image_box.grid(row=2, column=0, columnspan=3, sticky="ew")
        self.image_box.bind("<Configure>", lambda event: self.image_box.configure(
            wraplength=max(1, event.width - 40)))
        self.help = label(options, "", self.small, _MUTED, textvariable=self.notice,
                          justify="left", wraplength=480)
        self.help.grid(row=3, column=0, columnspan=3, sticky="ew", pady=(3, 0))

        # Share the result area so recent tasks also fit on shorter displays.
        self.activity = ttk.Notebook(page, takefocus=True)
        self.activity.grid(row=4, column=0, sticky="nsew", pady=(8, 0))
        activity = self.result_page = tk.Frame(self.activity, bg="#e8eef9", padx=12, pady=8)
        self.activity.add(activity, text="Current task")
        activity.columnconfigure(0, weight=1)
        activity.rowconfigure(1, weight=1)
        label(activity, "", self.bold, _BLUE, textvariable=self.state, wraplength=460,
              justify="left").grid(row=0, column=0, columnspan=2, sticky="ew")
        self.output = tk.Text(activity, width=42, height=3, wrap="word", font=self.normal,
                              bg=activity["bg"], fg=_INK, relief="flat", bd=0, takefocus=True,
                              highlightcolor=_BLUE, highlightbackground=activity["bg"], highlightthickness=1)
        self.output.grid(row=1, column=0, sticky="nsew", pady=(5, 0))
        scroll = ttk.Scrollbar(activity, command=self.output.yview)
        scroll.grid(row=1, column=1, sticky="ns")
        self.output.configure(yscrollcommand=scroll.set)
        # Keep an uncertain edit visible even when a queued success replaces
        # the result. This notice holds no transcript, app or editor details.
        self.edit_notice = button(activity, "Check for partial text before retrying   ·   Dismiss",
                                  self._acknowledge_edit, "#fff3da", "#684004")

        self.review_queue = button(activity, "", self._review_next, "#fff3da", "#684004")

        # Tk Text normally consumes Tab even when it is read-only.
        self.output.bind("<Tab>", self._leave_output)
        self.output.bind("<Shift-Tab>", lambda event: self._leave_output(event, reverse=True))
        if sys.platform == "linux":
            self.output.bind("<ISO_Left_Tab>", lambda event: self._leave_output(event, reverse=True))
        history = self.history_page = tk.Frame(self.activity, bg=_CARD, padx=12, pady=8)
        self.activity.add(history, text="Recent tasks  Alt+R")
        history.columnconfigure(0, weight=1)
        history.rowconfigure(1, weight=1)
        label(history, "This session only · Newest first", self.small, _MUTED).grid(
            row=0, column=0, sticky="w")
        self.clear_recent = button(history, "Clear recent", self._clear_recent, _BG)
        self.clear_recent.configure(font=self.small, pady=2)
        self.clear_recent.grid(row=0, column=1, columnspan=2, sticky="e")
        self.history_list = tk.Listbox(
            history, height=3, width=1, font=self.normal, bg=_CARD, fg=_INK, bd=0,
            takefocus=True, exportselection=False, highlightcolor=_BLUE, highlightbackground=_EDGE,
            selectbackground=_BLUE, selectforeground="white",
        )
        self.history_list.grid(row=1, column=0, columnspan=2, sticky="nsew", pady=(5, 0))
        recent_scroll = ttk.Scrollbar(history, command=self.history_list.yview)
        recent_scroll.grid(row=1, column=2, sticky="ns", pady=(5, 0))
        self.history_list.configure(yscrollcommand=recent_scroll.set)
        self._refresh_recent()

        # Reuse the activity area. Long drafts must not set the window's minimum size.
        saved = self.saved_page = tk.Frame(self.activity, bg=_CARD, padx=12, pady=8)
        self.activity.add(saved, text="Saved  Alt+S")
        saved.columnconfigure(0, weight=1)
        saved.rowconfigure(1, weight=1)
        self.saved_note = label(saved, "Only until quit", self.small, _MUTED, justify="left", wraplength=180)
        self.saved_note.grid(row=0, column=0, sticky="ew")
        self.pin_button = button(saved, "Pin draft  Alt+P", self._pin_draft)
        self.load_button = button(saved, "Load", self._load_saved, _BG)
        self.remove_button = button(saved, "Remove", self._remove_saved, _BG)
        for column, control in enumerate((self.pin_button, self.load_button, self.remove_button), 1):
            control.configure(font=self.small, padx=6, pady=2)
            control.grid(row=0, column=column, padx=(4, 0))
        self.saved_list = tk.Listbox(
            saved, height=3, width=1, font=self.normal, bg=_CARD, fg=_INK, bd=0,
            takefocus=True, exportselection=False, selectmode="browse", highlightcolor=_BLUE,
            highlightbackground=_EDGE, selectbackground=_BLUE, selectforeground="white",
        )
        self.saved_list.grid(row=1, column=0, columnspan=4, sticky="nsew", pady=(5, 0))
        saved_scroll = ttk.Scrollbar(saved, command=self.saved_list.yview)
        saved_scroll.grid(row=1, column=4, sticky="ns", pady=(5, 0))
        self.saved_list.configure(yscrollcommand=saved_scroll.set)
        for control, handler in ((self.saved_list, self._load_saved), (self.load_button, self._load_saved),
                                 (self.pin_button, self._pin_draft), (self.remove_button, self._remove_saved)):
            control.bind("<Return>", handler)
            control.bind("<KP_Enter>", handler)
        self.saved_list.bind("<Delete>", self._remove_saved)
        self._refresh_saved()
        # Tk variables also cover menu paste, mouse edits and programmatic changes.
        self.draft.trace_add("write", lambda *_: self._refresh_hint(draft=self.draft.get()))
        self.model.trace_add("write", self._model_changed)
        shortcuts = ("Alt+A selects Act and Alt+G Guide only." if self.launch_only else
                     "Alt+A selects Act, Alt+G Guide only and Alt+B Background.")
        self._message("Ready", "F6 moves between request, setup and result. Shift+F6 goes back. "
                      f"{shortcuts} Examples fill the request box. "
                      "Esc stops work, clears the queue and mutes the microphone.")
        self._settings()
        root.protocol("WM_DELETE_WINDOW", self._close)
        root.bind("<Escape>", self._stop)
        root.bind("<Control-l>", self._focus_request)
        root.bind("<F6>", self._cycle_sections)
        root.bind("<Shift-F6>", lambda event: self._cycle_sections(event, reverse=True))
        root.bind("<Alt-r>", self._show_recent)
        root.bind("<Alt-s>", self._show_saved)
        root.bind("<Alt-p>", self._pin_draft)
        root.bind("<Alt-a>", lambda event: self._select_mode(False))
        root.bind("<Alt-g>", lambda event: self._select_mode(True))
        root.bind("<Alt-m>", self._mic_shortcut)
        root.bind("<KeyPress-F8>", self._hold_key)
        root.bind("<KeyRelease>", self._release_key)
        root.bind("<FocusOut>", self._lost_focus)
        root.bind("<Unmap>", self._lost_focus)
        if not self.launch_only:
            root.bind("<Alt-b>", lambda event: self._select_mode(False, True))
        root.update_idletasks()
        root.minsize(max(root.winfo_reqwidth(), 520), root.winfo_reqheight())
        self.entry.focus_set()
        self._poll_timer = root.after(35, self._poll)

    def _open_setup(self):
        if self.closed:
            return
        if self.setup is None:
            from .welcome import Welcome
            self.setup = Welcome(self)
        self.setup.show()

    def _open_voice_options(self):
        if self.closed:
            return
        if self.voice_options is None:
            self.voice_options = VoiceOptions(self)
        self.voice_options.show()

    def _apply_speech_choice(self, choice):
        if (self.closed or self.mic or self.stopping_mic or self.current or self.pending
                or self.setup is not None and self.setup.installing):
            return False
        if (not isinstance(choice, SpeechChoice) or type(choice.live) is not bool
                or choice.reply not in ("off", "system", *MODELS) or choice.voice not in VOICES):
            return False
        self._choose_voice(choice)
        return True

    def _choose_voice(self, choice):
        self._stop_reply()
        if choice.live:
            self._local_recognizer.clear()
        self.speech_choice = choice
        # An old tray Listen click must never start a new paid route.
        self.tray_epoch.update(mic=object(), mute=object())
        self.voice_state.set(self._mic_idle())
        self._mic_title()
        self._settings()
        if self.setup is not None:
            self.setup.refresh_voice()

    def _mic_idle(self):
        if self.speech_choice.live:
            return "GPT Live · OpenAI API · Microphone off"
        return "Local speech · Microphone off"

    def _stop_reply(self):
        self.reply_epoch = None
        self.spoken_replies.stop()

    def _speak_status(self, outcome):
        choice = self.speech_choice
        if (choice.reply == "off" or outcome not in _SPOKEN_STATUS or self.pending
                or self.closed or self.mic is not None or self.stopping_mic):
            return
        epoch = self.reply_epoch = object()
        events = self.events
        self.spoken_replies.play(_SPOKEN_STATUS[outcome], choice.reply, choice.voice,
                                 lambda message: events.put(("reply", epoch, message)))

    def _acknowledge_edit(self):
        self._review_edit = False
        self.edit_notice.grid_remove()
        self._update_tray()

    def _message(self, status, text):
        self.state.set(status)
        self.output.configure(state="normal")
        self.output.delete("1.0", "end")
        self.output.insert("1.0", text)
        self.output.configure(state="disabled")

    @staticmethod
    def _leave_output(event, reverse=False):
        target = event.widget.tk_focusPrev() if reverse else event.widget.tk_focusNext()
        if target:
            target.focus_set()
        return "break"

    @property
    def recent(self):
        return tuple(line for line, _ in self._history)

    def _refresh_recent(self):
        lines = self.recent
        self.history_list.delete(0, "end")
        self.history_list.insert("end", *(lines or ("No finished tasks yet.",)))
        self.clear_recent.configure(state="normal" if lines else "disabled")
        self.activity.tab(self.history_page, text=f"Recent tasks ({len(lines)})  Alt+R")

    def _clear_recent(self):
        self._history.clear()
        self._refresh_recent()
        self._update_tray()
        self.history_list.focus_set()

    def _show_recent(self, event=None):
        self.activity.select(self.history_page)
        self.history_list.focus_set()
        return "break"

    def _refresh_saved(self, index=0):
        self.activity.tab(self.saved_page, text=f"Saved ({len(self.saved)}/{_SAVED_LIMIT})  Alt+S")
        self.saved_list.delete(0, "end")
        for number, draft in enumerate(self.saved, 1):
            preview = " ".join(draft.split())
            if len(preview) > 52:
                preview = preview[:35] + "…" + preview[-16:]
            self.saved_list.insert("end", f"{number}  ·  {preview}")
        if self.saved:
            index = min(index, len(self.saved) - 1)
            self.saved_list.selection_set(index)
            self.saved_list.activate(index)
            self.saved_list.see(index)
        else:
            self.saved_list.insert("end", "Type a request above, then choose Pin draft.")
        state = "normal" if self.saved else "disabled"
        self.load_button.configure(state=state)
        self.remove_button.configure(state=state)

    def _show_saved(self, event=None):
        if not self.closed:
            self.activity.select(self.saved_page)
            self.saved_note.configure(text="Only until quit")
            (self.saved_list if self.saved else self.pin_button).focus_set()
        return "break"

    def _pin_draft(self, event=None):
        if self.closed or not self._first_press(event):
            return "break"
        self._show_saved()
        draft = self.entry.get()
        if not draft.strip() or len(draft) > 4096 or "\x00" in draft:
            self.saved_note.configure(text="Type 1–4096 characters.")
            self.entry.focus_set()
        elif draft in self.saved:
            self._refresh_saved(self.saved.index(draft))
            self.saved_note.configure(text="Already pinned.")
        elif len(self.saved) >= _SAVED_LIMIT:
            self.saved_note.configure(text="Remove a pin first.")
        else:
            self.saved.insert(0, draft)
            self._refresh_saved()
            self.saved_note.configure(text="Pinned until quit.")
            self.saved_list.focus_set()
        return "break"

    def _saved_index(self):
        selected = self.saved_list.curselection()
        if selected and 0 <= selected[0] < len(self.saved):
            return selected[0]
        self.saved_note.configure(text="Select a pinned draft.")
        return None

    def _load_saved(self, event=None):
        # Latch Return before moving focus to the entry. Auto-repeat must not submit.
        if self.closed or not self._first_press(event):
            return "break"
        index = self._saved_index()
        if index is None:
            return "break"
        if self.entry.get():
            self.saved_note.configure(text="Clear the draft first.")
            self.entry.focus_set()
            return "break"
        self.entry.insert(0, self.saved[index])
        self.entry.icursor(0)
        self.entry.xview_moveto(0)
        return self._focus_request()

    def _remove_saved(self, event=None):
        if self.closed or not self._first_press(event):
            return "break"
        index = self._saved_index()
        if index is not None:
            del self.saved[index]
            self._refresh_saved(index)
            self._show_saved()
        return "break"

    def _forget_saved(self):
        self.saved.clear()
        try:
            self.draft.set("")
            self.saved_list.delete(0, "end")
        except self.tk.TclError:
            pass  # The window may already have been destroyed by the host.

    def _focus_request(self, event=None):
        self.activity.select(self.result_page)
        self.entry.focus_set()
        return "break"

    def _cycle_sections(self, event, reverse=False):
        # Move focus only. Leave modified shortcuts and the current task alone.
        if event.state & (0x0004 | 0x0008 | 0x0040 | 0x0080 | 0x20000):
            return
        if self.closed or not self._first_press(event):
            return "break"
        if event.widget is self.entry or event.widget is self.run_button:
            target = self.output if reverse else self._setup_target or self.output
        elif event.widget is self.output:
            target = (self._setup_target or self.entry) if reverse else self.entry
        else:
            target = self.entry if reverse else self.output
        if target is self.output:
            self.activity.select(self.result_page)
        target.focus_set()
        return "break"

    def _example(self, text):
        self.entry.delete(0, "end")
        self.entry.insert(0, text)
        self._focus_request()

    @staticmethod
    def _process_key(token):
        try:
            pid = _editor_api().process_key(token)
        except (RuntimeError, ValueError, OSError, ImportError):
            return None
        return pid if type(pid) is int and pid > 0 else None

    def _drop_staged(self):
        for job in self._staged:
            job.text = ""
        self._staged.clear()

    def _stage_edit(self):
        # Staging never starts a worker. Only Run edits may commit the group.
        if (not self.background_mode or self.closed or self.mic or self.stopping_mic
                or self.current or self.pending or self.target_scan or len(self._staged) >= 4):
            return
        text = self.entry.get().lstrip()
        plan, problem = self._assess(text, self.guide.get())
        if problem or not plan or plan[0].kind != "type":
            self._message(*(problem or ("Add edit", "Enter one Type command.")))
            return
        token = self._selected_editor()
        pid = self._process_key(token)
        if pid is None or any(j.process == pid for j in self._staged):
            self._message("Pick another editor", "Use one document per app process. Choose another editor or undo the last addition.")
            return
        self._staged.append(_Job(text, False, "native", "", False, False, target=token, process=pid))
        self.entry.delete(0, "end")
        self.editor_box.set("")
        self._settings()
        self._show_staged()
        self._focus_request()

    def _show_staged(self):
        names = {id(token): label for token, label in self.editors}
        self._message("Ready to run", "\n".join(
            f"{i}. {names.get(id(j.target), 'Editor changed')}" for i, j in enumerate(self._staged, 1)))

    def _undo_edit(self):
        if self._staged:
            self._staged.pop().text = ""
            self._settings()
            if self._staged:
                self._show_staged()
            else:
                self._message("Edit removed", "No text sent.")

    def _run_edits(self):
        if (not self.background_mode or self.closed or self.mic or self.stopping_mic
                or not self._staged or self.current or self.pending or self.target_scan):
            return
        if any(self._process_key(j.target) != j.process for j in self._staged):
            self._drop_staged()
            self._settings()
            self._message("Editor changed", "No text sent. Find editors and choose the documents again.")
            return
        self._stop_reply()
        outcomes = ["Waiting"] * len(self._staged)
        for i, job in enumerate(self._staged):
            job.started = time.monotonic()
            job.group, job.slot = outcomes, i
            self.pending.append(job)
        self._staged.clear()
        self._next()

    def _scan_editors(self):
        if (not self.background_mode or self.mic or self.target_scan is not None or self._staged
                or self.current and self.current.group is not None):
            return
        self.editors = []
        self.editor_box.set("")
        self.editor_box.configure(values=())
        self.target_scan = threading.Event()
        self._settings()
        token = self.target_scan
        _background(self.events, "editors", token, lambda: [] if token.is_set() else _editor_api().targets())

    def _cancel_editor_scan(self):
        if self.target_scan is not None:
            self.target_scan.set()
            self.target_scan = None

    def _selected_editor(self):
        index = self.editor_box.current()
        if type(index) is int and 0 <= index < len(self.editors):
            return self.editors[index][0]
        return None

    def _select_mode(self, guide, background=False, *, from_tray=False):
        previous = "background" if self.background_mode else "guide" if self.displayed_guide else "act"
        if background and self.launch_only:
            self.selected_mode.set(previous)
            return "break"
        if self.background_mode != background and (self.mic or self.stopping_mic):
            self.selected_mode.set(previous)
            self._message("Mute first", "Mute the microphone before changing the destination editor.")
            return "break"
        # Window selections supersede queued clicks. Tray clicks already arrive in order.
        if not from_tray:
            self.tray_epoch.update(foreground=object(), guide=object(), background=object())
        self.tray_epoch["pace"] = object()
        self.selected_mode.set("background" if background else "guide" if guide else "act")
        if self.background_mode != background or guide != self.displayed_guide:
            self.guide.set(guide)
            self.background_mode = background
            self.images.set(False)
            self._reset_catalog()
            if self.voice_token is not None and self.voice_token.hold is None:
                self.voice_token.guide = guide
            if background:
                self.examples.grid_remove()
                self.editor_row.grid(row=3, column=0, columnspan=2, sticky="ew")
                self._scan_editors()
            else:
                if self._staged:
                    self._drop_staged()
                    self._message("Edits cleared", "Unsent additions discarded.")
                self.editors = []
                self._cancel_editor_scan()
                self.editor_box.set("")
                self.editor_box.configure(values=())
                self.editor_row.grid_remove()
                self.examples.grid()
            self._settings()
            self._mic_title()
        else:
            self._update_tray()
        return "break"

    def _first_press(self, event):
        if event is None:
            return True
        held = event.keycode in self.pressed
        self.pressed[event.keycode] = object()
        return not held

    def _release_key(self, event):
        code = event.keycode
        token = self.pressed.get(code)
        if token is None:
            return

        # X11 auto-repeat can deliver a release/press pair in one event batch.
        def release():
            if self.pressed.get(code) is token:
                self.pressed.pop(code)
                self._end_hold(code)
        self.root.after_idle(release)

    def _lost_focus(self, event):
        if event.widget is self.root:
            self.pressed.clear()
            if self.voice_token and self.voice_token.hold is not None:
                self._mic_off("Voice request cancelled when Cloudy lost focus.")

    def _hold_key(self, event):
        # Window bindings only. Leave modified function keys and editing keys alone.
        if event.state & (0x0001 | 0x0004 | 0x0008 | 0x0040 | 0x0080 | 0x20000):
            return
        if self._first_press(event):
            self._start_mic(hold=event.keycode)
        return "break"

    def _hold_press(self, event):
        self._start_mic(hold="button")
        return "break"

    def _hold_release(self, event):
        if self.voice_token and self.voice_token.hold == "button":
            if 0 <= event.x < event.widget.winfo_width() and 0 <= event.y < event.widget.winfo_height():
                self._end_hold("button")
            else:
                self._mic_off("Voice request cancelled.")
        return "break"

    def _end_hold(self, source):
        token = self.voice_token
        if self.closed or token is None or token.hold != source or token.released:
            return
        # The worker may finish before end_push_to_talk returns to Tk.
        token.released = True
        try:
            released = self.mic.end_push_to_talk(token.handle)
        except Exception:
            self._mic_off("Could not finish voice input. Hold again to retry.")
            return
        if not released:
            token.released = False
            if self.mic.is_running:
                self._mic_off("Voice request cancelled. Hold again to retry.")
            return  # An already closed worker can have a more specific error queued.
        self.tray_epoch["mic"] = object()
        self.listening = self.no_signal = False
        self.level.configure(value=0)
        self.voice_state.set("Finishing voice request…")
        self.hold_button.configure(text="Finishing…", state="disabled")
        self._mic_title()
        self._update_tray()

    def _mic_shortcut(self, event=None):
        if self._first_press(event):
            self._toggle_mic()
        return "break"

    def _mic_title(self):
        # Taskbar text stays useful when typing a request minimizes the window.
        if self.stopping_mic:
            status = "Muting mic"
        elif self.voice_token and self.voice_token.released:
            status = "Finishing voice request"
        elif self.mic is None or not self.mic.is_running:
            status = "Mic off"
        elif self.no_signal:
            status = "No mic signal"
        elif not self.listening:
            status = "Starting mic"
        else:
            status = "Listening · " + ("Background" if self.background_mode else
                                       "Guide only" if self.guide.get() else "Act")
        if self.speech_choice.live:
            status += " · GPT Live (OpenAI)"
        self.root.title("Cloudy · " + status)

    def _can_set_pace(self):
        return not (self.closed or self.launch_only or self.guide.get() or self.background_mode
                    or self.current or self.pending)

    def _toggle_pace(self):
        if self._can_set_pace():
            self.tray_epoch["pace"] = object()
            self.slow_next = not self.slow_next
            self.pace_choice.set(self.slow_next)
            self._update_tray()

    def _update_tray(self):
        if not self.closed and self.tray_active:
            installing = self.setup is not None and self.setup.installing
            if installing != self._tray_installing:
                self._tray_installing = installing
                self.tray_epoch["mic"] = object()
            flags = {}
            if self._review_edit or self._attention:
                flags["attention"] = "edit" if self._review_edit else self._attention
            if self.slow_next:
                flags["slow_next"] = True
            if self.speech_choice.live:
                flags["live"] = True
            if self.stopping_mic:
                flags["mic_status"] = "muting"
            elif self.voice_token and self.voice_token.released:
                flags["mic_status"] = "finishing"
            elif self.voice_token and self.voice_token.waiting_for_signal:
                flags["mic_status"] = "silent" if self.no_signal else "starting"
            elif installing:
                flags["mic_status"] = "installing"
            if self.current and self.current.images:
                flags["image_provider"] = self.current.provider
            elif self.current is None and self.images.get():
                flags["image_provider"] = self.provider
            try:
                self.tray.update(listening=self.listening, guide=self.guide.get(),
                                 busy=bool(self.current or self.pending),
                                 recent=tuple(task for _, task in self._history),
                                 background=self.background_mode, **flags)
            except Exception:
                self._stop_tray()

    def _stop_tray(self):
        if self.tray_active:
            self.tray_active = False
            try:
                self.tray.stop()
            except Exception:
                pass  # A broken optional host must never prevent microphone shutdown.

    def _tray_action(self, name):
        # Tray callbacks enqueue only. All window and input changes belong to Tk.
        if name == "foreground":
            self._select_mode(False, from_tray=True)
        elif name == "pace":
            self._toggle_pace()
        elif name == "background":
            self._select_mode(False, not self.background_mode, from_tray=True)
            if self.background_mode:
                self._tray_action("show")
        elif name in ("show", "recent"):
            if self.root.state() in ("withdrawn", "iconic"):
                self.root.deiconify()
            self.root.lift()
            if name == "recent":
                self._show_recent()
            else:
                self._focus_request()
        elif name == "mute":
            if self.mic is not None:
                self._mic_off()
        elif name == "mic":
            if self.mic is None or self.listening or (self.voice_token and
                    (self.voice_token.waiting_for_signal or self.voice_token.released)):
                self._toggle_mic()
            else:
                # A second Listen arrived before the worker reported startup.
                self._tray_action("show")
        elif name == "guide":
            self._select_mode(not self.guide.get(), from_tray=True)
        elif name == "stop":
            self._stop()
        elif name == "quit":
            self._close()

    def _provider(self, event=None):
        previous = self.provider
        self.provider = _PROVIDERS[self.provider_name.get()]
        if previous != self.provider:
            choice = self.speech_choice
            if choice.live or choice.reply in MODELS:
                # Switching planners never carries over an earlier API consent.
                self._choose_voice(SpeechChoice(reply="system" if choice.reply == "system" else "off"))
                self.voice_state.set("Planner changed · API speech off. Choose Voice options to enable it again.")
        self._image_publisher = ""
        self._changed_publisher = False
        self.images.set(False)
        self.model_box.configure(values=())
        self.model.set(self.models.get((self.provider, False), ""))
        self._reset_catalog()
        self._settings()

    def _model_changed(self, *_):
        if self.closed:
            return
        visual = self.provider == "openrouter" and self.images.get()
        key = (self.provider, visual)
        model = self.model.get()
        if visual and (identifier := model.strip()):
            # An OpenRouter ID starts with its publisher. An empty edit
            # between selections must not forget who was approved.
            publisher = identifier.partition("/")[0].casefold() or identifier.casefold()
            if self._image_publisher and self._image_publisher != publisher:
                self.images.set(False)
                self._changed_publisher = True
                self._image_publisher = ""
                self.model_box.configure(values=self.router_catalogs.get(False, ()))
                # Leave the new selection in view. A vision-only model
                # remains ineligible until images are explicitly enabled.
                if not self._router_mismatch(identifier):
                    self.models["openrouter", False] = model
            else:
                self._image_publisher = publisher
        # An untouched input mode can inherit a manual ID. A cleared choice
        # must stay empty when the user switches back to that mode.
        if self.provider != "openrouter" or model or key in self.models:
            self.models[key] = model
        self._refresh_hint()
        if self.provider == "openrouter":
            if self.model_scan is None and model.strip():
                self.catalog_note = ""
            self._notice()

    def _router_mismatch(self, model):
        visual = self.images.get()
        return (model in self.router_catalogs.get(not visual, ())
                and model not in self.router_catalogs.get(visual, ()))

    def _cancel_scan(self):
        if self._codex_scan is not None:
            self._codex_scan.set()
            self._codex_scan = None
        self.model_scan = None
        self.catalog_note = ""

    def _reset_catalog(self):
        self._cancel_scan()
        if self.provider == "openrouter":
            visual = self.images.get()
            self.model_box.configure(values=self.router_catalogs.get(visual, ()))
            # An unlisted manual ID may work in either mode. Never carry a
            # catalog choice across modes without matching input evidence.
            choice = self.models.get(("openrouter", visual), self.model.get())
            if self._router_mismatch(choice.strip()):
                choice = ""
            self.model.set(choice)

    def _images_changed(self):
        self._image_publisher = ""
        self._changed_publisher = False
        self._reset_catalog()
        self._settings()

    def _router_note(self, hint):
        visual = self.images.get()
        kind = "image" if visual else "text"
        model = self.model.get().strip()
        if not model:
            return self.catalog_note or f"Choose a model for {kind} input or enter an ID. {hint}"
        if self._router_mismatch(model):
            return f"Choose a model listed for {kind} input or use Find models."
        note = self.catalog_note or hint
        if model not in self.router_catalogs.get(visual, ()):
            return f"Manual ID · {kind.capitalize()} support unknown. {note}"
        return note

    def _notice(self):
        context = "Unmatched requests" if self.launch_only else "Unmatched requests and app context"
        caption = "Window images off"
        if self.background_mode:
            details = "Local edits only. Add up to four edits in separate app processes. Switching modes clears staged edits."
        elif self.launch_only and not self.guide.get():
            details = ("Wayland uses Guide for planners and window sharing. Your browser opens links "
                       "and sends searches to Google or YouTube.")
        elif self.provider == "native":
            details = ("Native uses no model or images. Your browser contacts the requested site "
                       "or search engine (Google or YouTube).")
        else:
            recipient = _RECIPIENTS[self.provider]
            hint = {"ollama": "Choose an installed model.", "codex": "Find models or leave blank for the Codex default. Sign in with ChatGPT.",
                    "openai": "Use OPENAI_API_KEY and a model ID.", "openrouter": "Use OPENROUTER_API_KEY."}[self.provider]
            # The unchecked control itself names the destination before consent.
            if self.launch_only:
                caption = f"Share one window with {recipient}"
                warning = "You choose one window per Guide request."
            else:
                caption = f"Share active window images with {recipient}"
                warning = "Images can include overlapping windows and private content at each step."
            state = f"Images on for {recipient}." if self.images.get() else "Images off."
            note = self._router_note(hint) if self.provider == "openrouter" else self.catalog_note or hint
            if self.provider == "openrouter" and self._changed_publisher and not self.images.get():
                warning = "Model publisher changed. Turn sharing on again to send images."
            details = f"{state} {warning}\n{context} go to {recipient}. {note}"
        sharing = self.current and self.current.images
        if sharing and not self.images.get():
            details = f"Current task · Images for {_RECIPIENTS[self.current.provider]}.\nNew requests · {details}"
        self.image_box.configure(text=caption)
        if self.speech_choice.live or self.speech_choice.reply in MODELS:
            sent = []
            if self.speech_choice.live:
                sent.append("mic audio")
            if self.speech_choice.reply in MODELS:
                sent.append("spoken status text")
            details += "\nPaid speech · " + " and ".join(sent) + " to OpenAI."
        self.notice.set(details)
        self.help.configure(fg="#934619" if self.images.get() or sharing else _MUTED)

    def _settings(self):
        locked = bool(self.current or self.pending or self.mic)
        guide = self.displayed_guide = self.guide.get()
        locked = locked or self.background_mode or (self.launch_only and not guide)
        editor_locked = self.mic or self.current or self.pending or self.target_scan is not None
        if not self.launch_only:
            self.pace_choice.set(self.slow_next)
            self.pace_button.configure(state="normal" if self._can_set_pace() else "disabled")
        self.editor_box.configure(state="disabled" if editor_locked else "readonly")
        self.scan_editors.configure(state="disabled" if editor_locked or self._staged else "normal")
        local = self.provider == "native"
        self.providers.configure(state="disabled" if locked else "readonly")
        self.model_box.configure(state="disabled" if locked or local else "normal")
        self.image_box.configure(state="disabled" if locked or local else "normal")
        self._setup_target = None
        if self.background_mode and not editor_locked:
            self._setup_target = self.editor_box
        elif not locked:
            self._setup_target = self.providers if local else self.model_box
        can_scan = self.provider in ("ollama", "openrouter", "codex") and self.model_scan is None
        self.scan_models.configure(state="normal" if not locked and can_scan else "disabled")
        self._refresh_hint()
        counts = []
        if self.current and self.current.group is not None:
            counts.append(f"{1 + len(self._peers)} running")
        if self._held:
            counts.append(f"{len(self._held)} to review")
        if self.pending:
            counts.append(f"{len(self.pending)} queued")
        if self._staged:
            counts.append(f"{len(self._staged)}/4 ready")
        self.queue_size.set(" · ".join(counts))
        self._notice()
        self._update_tray()

    def _refresh_hint(self, event=None, *, draft=None):
        if self.closed:
            return
        text = (self.entry.get() if draft is None else draft).lstrip()
        guide = self.guide.get()
        ready = False
        label = "Append" if self.background_mode else "Guide" if guide else "Run"
        if text:
            plan, problem = self._assess(text, guide)
            ready = problem is None
            if problem:
                hint = problem[1]
            elif plan and plan[0].kind == "stop":
                hint = "Stop work, clear the queue and mute the microphone."
                label = "Stop"
            elif self.background_mode:
                hint = "Append to the selected editor without switching apps."
            elif plan and plan[0].kind == "web":
                hint = _web_hint(plan[0], guide)
            elif plan and len(plan) == 1 and plan[0].kind == "draw" and plan[0].value == "pointer":
                hint = ("Guide only · Preview the highlight without drawing it." if guide else
                        "Show a ring at the pointer for 3 seconds. No planner or images.")
            elif not plan:
                sharing = "Window images" if self.images.get() else "Text"
                hint = f"{'Guide only' if guide else 'Act'} · {sharing} for {_RECIPIENTS[self.provider]}."
            else:
                category = (_CATEGORIES.get(plan[0].kind, "Local command") if len(plan) == 1
                            else f"{len(plan)} local steps")
                route = "Guide only · No actions" if guide else "Act"
                hint = f"{route} · {category} · No planner or images."
        elif self.background_mode:
            hint = ("Looking for an editor…" if self.target_scan is not None else
                    "Open a supported editor and choose Find editors." if not self.editors else
                    "Pick a document, then say or enter “Type …” to append without switching apps.")
        elif guide:
            hint = ("Ask where to click. Cloudy can mark a target without clicking."
                    if self.images.get() and not self.launch_only else
                    "Show the next step without taking action.")
        elif self.launch_only:
            hint = "Wayland can open an app or link, search the web or draw. Use Guide for other tasks."
        else:
            hint = "Act uses the foreground app. Put the target window just behind Cloudy."
        if self.background_mode:
            can_add = (ready and label == "Append" and not self.current and not self.pending
                       and not self.mic and not self.stopping_mic and len(self._staged) < 4)
            self.add_edit.configure(state="normal" if can_add else "disabled")
            self.undo_edit.configure(state="normal" if self._staged else "disabled")
            if self._staged and label != "Stop":
                if not text:
                    label, ready = f"Run {len(self._staged)}", True
                    hint = "Run the staged edits together, or choose another editor and add an edit."
                elif ready:
                    label, hint = "Add edit", "Add this edit, then run the group with an empty draft."
                    ready = can_add
        if self.current or self.pending:
            hint += " Mode changes apply to new requests."
        self.mode_hint.configure(text=hint)
        self.run_button.configure(text=f"{label}  ↵", state="normal" if ready else "disabled")

    def _models(self):
        if (self.provider not in ("ollama", "openrouter", "codex") or self.current or self.pending or self.mic
                or self.background_mode or self.model_scan is not None or
                (self.launch_only and not self.guide.get())):
            return
        visual = self.images.get()
        # Each scan gets a fresh token, even on repeated scans of the same list.
        self.model_scan = (self.provider, visual)
        self.catalog_note = "Looking for models…"
        self._notice()
        self.scan_models.configure(state="disabled")
        if self.provider == "codex":
            cancel = self._codex_scan = threading.Event()

            def fetch():
                return codex_models(cancel)
        else:
            fetch = openrouter_catalog if self.provider == "openrouter" else installed_models
        _background(self.events, "models", self.model_scan, fetch)

    def _router_results(self, catalogs):
        if catalogs is None:
            self.catalog_note = "Couldn’t refresh models. Retry or enter an exact model ID."
            return
        # Both lists belong to the same response, even when one or both are
        # empty. Only IDs outside both the old and new catalogs are unverified.
        for mode in (False, True):
            key = ("openrouter", mode)
            model = self.models.get(key, "").strip()
            if not model or model in catalogs[mode]:
                continue
            if model in catalogs[not mode] or any(model in old for old in self.router_catalogs.values()):
                self.models[key] = ""
        self.router_catalogs = catalogs
        visual = self.images.get()
        choices = catalogs[visual]
        self.model_box.configure(values=choices)
        kind = "image" if visual else "text"
        if self.model.get() and not self.models.get(("openrouter", visual)):
            self.model.set("")
            self.catalog_note = f"Previous model no longer listed for {kind} input. Choose another or enter an ID."
        elif choices:
            self.catalog_note = f"Choose from {len(choices)} models for {kind} input or enter an ID."
        else:
            self.catalog_note = f"No models listed for {kind} input. Enter an ID or retry."

    def _devices(self):
        if self.mic or self.stopping_mic or self.device_scan is not None:
            return
        self.device_scan = object()
        self.scan.configure(state="disabled")
        _background(self.events, "devices", self.device_scan, voice.devices)

    def _toggle_mic(self):
        if self.mic:
            self._mic_off()
            return
        self._start_mic()

    def _finishing_edit(self):
        target = self._selected_editor()
        return any(j is not None and j.target is not None and
                   ((self.one_shot and (target is None or j.target is target))
                    or j.group is not None and j.target is target)
                   for j in (self.current, *self._peers, *self.pending))

    def _start_mic(self, *, hold=None):
        if self.closed or self.mic is not None or self.stopping_mic:
            return
        if self.setup is not None and self.setup.installing:
            self.voice_state.set(_VOICE_SETUP_PENDING)
            return
        if self._staged:
            self._message("Edits ready", "Run the staged edits or undo them before starting voice.")
            return
        if self.background_mode and self._finishing_edit():
            self._message("Finishing edit", "Wait for the change and choose the document again.")
            return
        if self.background_mode and self._selected_editor() is None:
            self._message("Pick an editor", "Choose a document before starting voice.")
            return
        index = self.device.current()
        if not 0 <= index < len(self.inputs):
            self.voice_state.set("Select a microphone first.")
            return
        if self.model_scan is not None:
            # A late catalog must not change the model during a voice turn.
            self._cancel_scan()
        self.device_scan = None
        # Mute belongs to this capture, including any signal loss or recovery.
        self.tray_epoch.update(mic=object(), mute=object())
        token = self.voice_token = _VoiceToken(self.guide.get(), hold=hold, waiting_for_signal=hold is not None)
        events = self.events
        self._stop_reply()
        if self._attention == "voice":
            self._attention = ""
        self.voice_state.set("Starting GPT Live · OpenAI API" if self.speech_choice.live else "Preparing local speech")
        self.listen.configure(text="Cancel  Alt+M" if hold is not None else "Mute  Alt+M", fg=_GREEN)
        if hold is not None:
            self.hold_button.configure(text="Release to send", fg=_GREEN)
        else:
            self.hold_button.configure(state="disabled")
        self.device.configure(state="disabled")
        self.scan.configure(state="disabled")

        live = self.speech_choice.live

        def for_turn(*, onset=True):
            kind = "guide_speech" if token.guide else "speech"
            if live and onset:
                # Retire queued previews as well as the currently painted one.
                # Earlier finals retain their mode and still run in order.
                token.preview_turn = object()
                events.put(("partial", token, (token.preview_turn, "")))
            turn = token.preview_turn

            def finish(text):
                if token.hold is None or token.released:
                    events.put((kind, token, (turn, text) if live else text))
            return finish

        try:
            source = voice.Microphone
            options = {}
            if self.speech_choice.live:
                from .live_input import Microphone
                source = Microphone
                options["on_partial"] = lambda text: events.put(("partial", token, (token.preview_turn, text)))
            else:
                options["recognizer"] = self._local_recognizer
            self.mic = source(
                on_text=lambda text: for_turn(onset=False)(text),
                text_callback_for_turn=for_turn,
                on_status=lambda status: events.put(("voice", token, status)),
                on_level=lambda level: events.put(("level", token, level)),
                device=self.inputs[index], **options,
            )
            if hold is None:
                self.mic.start()
            else:
                token.handle = self.mic.begin_push_to_talk()
                if token.handle is None:
                    self._mic_off("Voice input is busy. Hold again to retry.")
                    return
        except Exception:
            self._mic_off("GPT Live unavailable. Check Voice options." if self.speech_choice.live else
                          "Voice input unavailable. Check the local speech setup.")
            return
        self._mic_title()
        self._settings()

    def _mic_off(self, reason=None, *, keep_recognizer=False):
        mic, self.mic = self.mic, None
        if not keep_recognizer:
            self._local_recognizer.clear()
        self.tray_epoch.update(mic=object(), mute=object())
        self.device_scan = None
        self.voice_token = None
        self.listening = self.no_signal = False
        self.level.configure(value=0)
        self.hold_button.configure(text="Hold to talk  F8", fg=_BLUE,
                                   state="disabled" if mic or self.stopping_mic else "normal")
        if mic:
            self.stopping_mic = True
            self.mute_token = object()
            self.listen.configure(text="Muting…", fg=_BLUE, state="disabled")
            _background(self.events, "muted", self.mute_token, mic.stop)
        elif not self.stopping_mic:
            self.listen.configure(text="Listen  Alt+M", fg=_BLUE)
            self.device.configure(state="readonly")
            self.scan.configure(state="normal")
        if reason:
            self._attention = "voice"
        self.voice_state.set(reason or ("Muting microphone…" if self.stopping_mic else
                                       self._mic_idle()))
        self._mic_title()
        self._settings()

    def _typed(self, event=None):
        if not self._first_press(event):
            return "break"
        self.activity.select(self.result_page)
        if self._staged:
            text = self.entry.get().lstrip()
            if not text:
                self._run_edits()
                return "break"
            plan, _ = self._assess(text, False)
            if not plan or plan[0].kind != "stop":
                self._stage_edit()
                return "break"
        if self._submit(self.entry.get(), False):
            self.entry.delete(0, "end")
        else:
            # The selection may have changed since the last draft edit.
            self._refresh_hint()
        return "break"

    def _assess(self, text, guide):
        """Local checks shared by the live hint and submission. Never probe a service here."""
        try:
            route = request_shape(text)
        except ValueError:
            return None, ("Check your request", "Use 1 to 4096 characters.")
        plan = local_plan(text) if route == "native" else None
        if plan and plan[0].kind == "stop":
            return plan, None
        if self.background_mode:
            if self._finishing_edit():
                return plan, ("Finishing edit", "Wait for the change and choose the document again.")
            if self._selected_editor() is None:
                return plan, ("Pick an editor", "Choose a document before appending text.")
            if guide or not plan or len(plan) != 1 or plan[0].kind != "type":
                return plan, ("Background", "Try “Type buy coffee”. Use Act for other desktop commands.")
            return plan, None
        if self.launch_only and not guide and plan and any(
                step.kind == "draw" and step.value == "pointer" for step in plan):
            return plan, ("Wayland", "Cursor highlights need Windows or Linux X11. Try Draw a circle.")
        if self.launch_only and not guide and not (
                plan and (all(step.kind == "draw" for step in plan) or
                          (len(plan) == 1 and plan[0].kind in ("launch", "web")))):
            return plan, ("Wayland", "Open an app or link, search the web, draw or choose Guide only (Alt+G).")
        if route == "planner":
            mute = "Mute voice input first. " if self.mic else ""
            if self.provider == "native":
                return None, ("Choose a planner", mute + "Use an exact command or select a planner for this request.")
            model = self.model.get().strip()
            if not model and self.provider != "codex":
                return None, ("Choose a model", mute + "Enter a model name before making this request.")
            if model and not _valid_model(model):
                return None, ("Check the model", mute + "Use a model ID up to 160 characters with no spaces.")
            if self.provider == "openrouter" and self._router_mismatch(model):
                kind = "image" if self.images.get() else "text"
                return None, ("Check the model", mute + f"Choose an OpenRouter model listed for {kind} input.")
        return plan, None

    def _submit(self, text, spoken, *, guide_only=False, in_window=False):
        # Show both guidance and rejections, even when we were reviewing history.
        # Leave the active app alone. A hidden panel must never steal focus.
        if spoken and self.root.state() in ("normal", "zoomed"):
            self.activity.select(self.result_page)
        self._stop_reply()
        text = text.lstrip()
        guide = guide_only or self.guide.get()
        plan, problem = self._assess(text, guide)
        if problem:
            self._message(*problem)
            if spoken:
                self._attention = "request"
                self._update_tray()
            return False
        if self._attention == "request":
            self._attention = ""
        if plan and plan[0].kind == "stop":
            self._stop()
            return True
        self._cancel_scan()
        if self.background_mode:
            if self._staged:
                self._message("Edits ready", "Run or undo the staged edits first.")
                return False
            job = _Job(text, spoken, "native", "", False, False, target=self._selected_editor())
            if self.one_shot and self.mic is not None:
                self._mic_off()
        else:
            job = _Job(text, spoken, self.provider, self.model.get().strip(),
                       not plan and self.images.get(), guide, in_window=in_window)
            # Reserve at acceptance. Planners can iterate, while a single local
            # action has no between-step wait and leaves the choice armed.
            if self.slow_next and not guide and not self.launch_only and (not plan or len(plan) > 1):
                job.slow = True
                self.slow_next = False
        self.pending.append(job)
        self._next()
        return True

    def _next(self):
        # Both admission and completion retire menu clicks from the prior queue.
        self.tray_epoch["pace"] = object()
        self._settings()
        if self.current:
            return
        if not self.pending:
            self._schedule_restore()
            return
        job = self.current = self.pending.popleft()
        self._settings()
        status = "Voice request" if job.spoken else "Starting"
        if job.slow:
            status += " · Slower steps"
        if job.images:
            status += f" · Images on for {_RECIPIENTS[job.provider]}"
        plan = local_plan(job.text)
        if plan and plan[0].kind == "web":
            self._message(status, _web_hint(plan[0], job.guide))
        else:
            _, summary = job.summary(plan)
            self._message(status, summary)
        if job.images or self._marker is not None:
            self._clear()
        delay = 0
        if job.needs_minimize(self.launch_only):
            try:
                if self.root.state() in ("normal", "zoomed"):
                    self._windows_window = _minimize(self.root)
                    self.restore = True
                    job.minimize_deadline = time.monotonic() + _MINIMIZE_TIMEOUT
                    delay = 240  # Give the window manager a turn to transfer focus.
            except (RuntimeError, OSError, self.tk.TclError):
                self._start_timer = self.root.after_idle(
                    lambda: self._event("done", job, "Cloudy could not minimize."))
                return
        self._start_timer = self.root.after(delay, lambda: self._start(job))

    def _start(self, job):
        if self.closed or job is not self.current or job.dispatched or job.edit_done.is_set():
            return
        self._start_timer = None
        if job.cancel.is_set():
            self._event("done", job, None)
            return
        if job.needs_minimize(self.launch_only):
            # A posted command and Tk's window state can settle on different turns.
            # Only poll an outstanding request. Never minimize a second time.
            try:
                hidden = self.root.state() in ("iconic", "withdrawn")
                ready = hidden and (self._windows_window is None or self._windows_window.ready(self.root))
            except (RuntimeError, OSError, self.tk.TclError):
                self._event("done", job, "Could not check the Cloudy window.")
                return
            if self.closed or job is not self.current:
                return
            if job.cancel.is_set():
                self._event("done", job, None)
                return
            expired = job.minimize_deadline is not None and time.monotonic() >= job.minimize_deadline
            if not ready and job.minimize_deadline is not None and not expired:
                self._start_timer = self.root.after(_MINIMIZE_POLL_MS, lambda: self._start(job))
                return
            if not ready or expired:
                self._event("done", job, "Could not confirm the window switch. Select the target app and try again.")
                return
        if job.group is not None:
            # All targets were pinned and checked together. Do not admit an
            # unrelated request between group members, even if a thread fails.
            while self.pending and self.pending[0].group is job.group:
                self._peers.append(self.pending.popleft())
            self._settings()
        for worker in (job, *self._peers):
            if worker.group is not None:
                worker.group[worker.slot] = "Running"
            worker.dispatched = True
            try:
                threading.Thread(target=_execute, args=(self.desktop, worker, self.events), daemon=True).start()
            except (RuntimeError, OSError):
                worker.dispatched = False
                worker.finish(self.events, "Could not start the task worker.")

    def _schedule_restore(self):
        if self.restore and not self.closed and self._restore_timer is None and self._marker is None:
            self._restore_timer = self.root.after_idle(self._restore)

    def _restore(self):
        self._restore_timer = None
        if not self.restore or self.closed or self.current or self.pending or self._marker is not None:
            return
        self.restore = False
        window, self._windows_window = self._windows_window, None
        try:
            state = self.root.state()
            if window is not None and state != "withdrawn":
                # Stop may arrive before Tk has observed the native minimize.
                # The wrapper checks IsIconic and ownership again before restoring.
                window.restore(self.root)
            elif state == "iconic":
                self.root.deiconify()
        except (RuntimeError, OSError, self.tk.TclError):
            pass  # Never force activation or retry against a replaced window.

    def _review_next(self):
        if self.closed or not self._held:
            return
        if self.current or self.pending or self.mic or self.stopping_mic or self.background_mode or self.entry.get():
            self._message("Review pending", "Finish active work, mute, leave Background and clear the draft first.")
            return
        self.entry.insert(0, self._held.popleft())
        self._refresh_hold()
        self._message("Check the destination", "Select the right app, check the mode and run the draft when ready.")
        self._focus_request()

    def _refresh_hold(self):
        if self._held:
            self.review_queue.configure(text=f"Check target · Review next request ({len(self._held)})")
            self.review_queue.grid(row=3, column=0, columnspan=2, sticky="ew", pady=(4, 0))
        else:
            self.review_queue.grid_remove()

    def _hold_followups(self, owner, outcome, text):
        if owner.target is not None or owner.guide or owner.stop_requested or not self.pending:
            return
        # Failed drawings cancel their own sequence. Only an explicit Stop
        # clears the queue and separates later submissions from that failure.
        if owner.cancel.is_set() and outcome != "drawing_error":
            return
        actions = local_plan(owner.text)
        switch = not actions or any(a.kind in ("launch", "web", "window") or
                                    (a.kind == "key" and a.value in ("new_window", "new_tab",
                                      "next_tab", "previous_tab", "close_tab", "reopen_tab"))
                                    for a in actions)
        if not (outcome in ("changed", "unverified") or text == engine.EDIT_WARNING
                or (switch and outcome in ("failed", "timeout", "limit", "drawing_error"))):
            return
        # A new request must not bind itself to the old editor by accident.
        # Retain the draft only. Replaying old images or model choices on a
        # different window requires an explicit new submission.
        for _ in range(len(self.pending)):
            waiting = self.pending.popleft()
            plan = local_plan(waiting.text)
            independent = plan and all(a.kind in ("launch", "web", "draw") for a in plan)
            if waiting.target is not None or waiting.guide or waiting.cancel.is_set() or independent:
                self.pending.append(waiting)
            else:
                self._held.append(waiting.text)
                waiting.text = ""
                waiting.cancel.set()
        self._refresh_hold()

    def _cancel_jobs(self):
        self._held.clear()
        if not self.closed:
            self._refresh_hold()
        self._drop_staged()
        for job in (self.current, *self._peers):
            if job is None:
                continue
            job.stop_requested = True
            if job.edit_done.is_set():
                # Keep the worker's result and pin. Stop still mutes any reply.
                continue
            job.cancel.set()
            if job.target is not None and job.dispatched:
                try:
                    _editor_api().cancel_pending(job.target)
                except (RuntimeError, OSError, ImportError):
                    pass
        for job in self.pending:
            job.text = ""
            if job.group is not None:
                job.group[job.slot] = "Stopped"
        self.pending.clear()

    def _stop(self, event=None):
        if self.setup is not None:
            self.setup.cancel()
        self.tray_epoch.update(session=object(), foreground=object(), guide=object(), background=object(),
                               pace=object())
        self.slow_next = False
        self._cancel_editor_scan()
        self._stop_reply()
        self._cancel_jobs()
        self._clear()
        self.images.set(False)
        self._reset_catalog()
        self._mic_off()
        if self.current and not self.current.dispatched and self.current.minimize_deadline is not None:
            # A queued window check has no worker that could acknowledge Stop.
            self._cancel_timer(self._start_timer)
            self._event("done", self.current, None)
        elif self.current:
            self._message("Stopping", "Queue cleared. Waiting for the current step to finish.")
        else:
            self._message("Stopped", "Queue cleared.")
            self._schedule_restore()
        return "break"

    def _cancel_timer(self, timer):
        if timer is not None:
            try:
                self.root.after_cancel(timer)
            except self.tk.TclError:
                pass  # The host can destroy Tk before mainloop returns.

    def _end_timers(self):
        self.closed = True
        self._dismiss_marker()
        self._local_recognizer.clear()
        self._cancel_scan()
        self._cancel_editor_scan()
        self._stop_reply()
        if self.setup is not None:
            self.setup.cancel()
        self._cancel_jobs()
        if self.current and self.launch_only and self.current.images:
            from .wayland import wait_for_picker
            wait_for_picker(self.current.cancel)
        for timer in (self._start_timer, self._restore_timer, self._poll_timer):
            self._cancel_timer(timer)
        self._start_timer = self._restore_timer = self._poll_timer = None

    def _close(self):
        if self.closed:
            return
        self._end_timers()
        self._forget_saved()
        self._stop_tray()
        self._stop()
        self._history.clear()
        self.root.destroy()

    def _poll(self):
        if self.closed:
            return
        self._poll_timer = None
        # Setup starts on Tk, before its worker posts progress or completion.
        # Retire Listen even if completion is the first item in this poll.
        if self.setup is not None and self.setup.installing != self._tray_installing:
            self._update_tray()
        # Keep Tk responsive even when speech events arrive faster than rendering.
        for _ in range(64):
            try:
                event = self.events.get_nowait()
            except queue.Empty:
                break
            self._event(*event)
        if not self.closed:
            if self.mic is not None and not self.mic.is_running and self.events.empty():
                # Leave a turn for a terminal reason posted just after closure.
                token = self.voice_token
                self.root.after_idle(lambda: self._retire_mic(token))
            self._poll_timer = self.root.after(35, self._poll)

    def _retire_mic(self, token):
        if (not self.closed and token is self.voice_token and self.mic is not None
                and not self.mic.is_running and self.events.empty()):
            self._mic_off("Microphone stopped. Check the input and try again.")

    def _event(self, kind, owner, value):
        if self.closed:
            return
        if kind == "reply":
            if owner is self.reply_epoch and owner is not None:
                self.reply_epoch = None
                if self.mic is not None or self.stopping_mic:
                    return
                if value == "Spoken reply finished.":
                    # A device or setup notice may have replaced the earlier error.
                    if self.voice_state.get() == self._reply_error:
                        self.voice_state.set(self._mic_idle())
                    self._reply_error = None
                else:
                    self._reply_error = value
                    self.voice_state.set(value)
        elif kind == "setup":
            if self.setup is not None:
                installing = self.setup.installing
                self.setup.receive(owner, value)
                if installing != self.setup.installing:
                    self._local_recognizer.clear()
                    self._update_tray()
                if not self.setup.installing and self.voice_state.get() == _VOICE_SETUP_PENDING:
                    self.voice_state.set(self._mic_idle())
        elif kind == "tray":
            if self.tray_active and (owner is self.tray_epoch.get(value, self.tray_epoch["session"])
                                     or value in ("quit", "stop")):
                self._tray_action(value)
        elif kind == "editors":
            if not self.background_mode or owner is None or owner is not self.target_scan:
                return
            self.target_scan = None
            self.editors = value or []
            names = tuple(f"{i+1}. {label}" for i, (_, label) in enumerate(self.editors))
            self.editor_box.configure(values=names)
            self._settings()
        elif kind == "partial":
            # Preview only. Never submit a partial or retain it in Recent.
            if (owner is self.voice_token and self.mic and self.mic.is_running
                    and self.speech_choice.live and self.listening and not owner.released):
                turn, preview = value
                if turn is owner.preview_turn:
                    line = " ".join(preview.split())[-70:]
                    self.voice_state.set("GPT Live · " + (line or "Listening"))
        elif kind in ("speech", "guide_speech", "voice", "level"):
            if owner is not self.voice_token or self.mic is None:
                return
            turn = owner.preview_turn
            if kind in ("speech", "guide_speech") and isinstance(value, tuple):
                turn, value = value
            if owner.hold is not None:
                # Capture closes before recognition completes. Only a matching
                # release may commit a final, once, even if the worker has exited.
                if kind in ("speech", "guide_speech"):
                    if owner.released:
                        self._mic_off(keep_recognizer=not self.speech_choice.live)
                        self._submit(value, True, guide_only=owner.guide or kind == "guide_speech",
                                     in_window=True)
                    return
                if kind == "voice" and value in ("Transcribing push-to-talk.", "Push-to-talk finished."):
                    return
                if owner.released and self.mic.is_running:
                    return
            starting = kind == "voice" and value.startswith(_MIC_STARTING)
            no_signal = kind == "voice" and value.startswith(("No microphone signal", "No mic signal"))
            if not self.mic.is_running:
                # Failure closes the stream before enqueuing its reason. Skip
                # buffered text, meter readings and startup notices until then.
                if self.listening:
                    self.listening = False
                    self.tray_epoch["mic"] = object()
                    self.voice_state.set("Microphone stopped.")
                    self.level.configure(value=0)
                    self._mic_title()
                    self._update_tray()
                if (kind == "voice" and not starting and not no_signal
                        and value != "Listening" and not value.endswith("Still listening.")):
                    self._mic_off(value)
                return
            if kind in ("speech", "guide_speech"):
                # A final already in the mailbox must never upgrade from Guide to Act.
                if self.speech_choice.live and self.listening and turn is owner.preview_turn:
                    owner.preview_turn = object()
                    self.voice_state.set("Listening · GPT Live · OpenAI API")
                self._submit(value, True, guide_only=kind == "guide_speech")
            elif kind == "level":
                if not owner.waiting_for_signal:
                    self.level.configure(value=value)
            else:
                if value.endswith("Still listening.") and not self.listening:
                    return
                self.voice_state.set("Listening · GPT Live · OpenAI API" if (
                    self.speech_choice.live and value == "Listening") else value)
                if value == "Listening" or starting or no_signal:
                    # Retire generic Listen clicks on startup or a new reconnect.
                    # Recovery from a waiting state keeps the same Mute action.
                    if not owner.waiting_for_signal and (starting or not self.listening):
                        self.tray_epoch["mic"] = object()
                    self.listening = value == "Listening"
                    self.no_signal = no_signal
                    # Reconnection keeps the session token. A late meter sample
                    # must not revive the previous input before fresh signal.
                    owner.waiting_for_signal = not self.listening
                    if owner.waiting_for_signal:
                        self.level.configure(value=0)
                    self._mic_title()
                    self._update_tray()
        elif kind == "muted":
            if not self.stopping_mic or (owner is not None and owner is not self.mute_token):
                return
            self.stopping_mic = False
            self.mute_token = None
            self.tray_epoch["mic"] = object()
            self.listen.configure(text="Listen  Alt+M", state="normal")
            self.hold_button.configure(state="normal")
            if self.voice_state.get() == "Muting microphone…":
                self.voice_state.set(self._mic_idle())
            self._mic_title()
            self._update_tray()
            self.device.configure(state="readonly")
            self.scan.configure(state="normal")
            self._schedule_restore()
        elif kind == "devices":
            if self.mic or self.stopping_mic or owner is not self.device_scan:
                return
            self.device_scan = None
            choices = value or []
            self.inputs = [None] + [index for index, _ in choices]
            names = ["Default input"] + [f"{name} ({index})" for index, name in choices]
            self.device.configure(values=names)
            self.device.current(0)
            self.scan.configure(state="normal")
            if self.setup is not None and self.setup.installing:
                self.voice_state.set(_VOICE_SETUP_PENDING)
            else:
                self.voice_state.set("Choose an input, then Listen." if choices else "No extra inputs found.")
        elif kind == "models":
            if owner is self.model_scan and owner is not None:
                self.model_scan = self._codex_scan = None
                if owner != (self.provider, self.images.get()):
                    self._reset_catalog()
                elif self.provider == "openrouter":
                    self._router_results(value)
                elif self.provider == "codex":
                    self.model_box.configure(values=tuple(value or ()))
                    if value:
                        self.catalog_note = "Signed in. Choose a model or leave blank for the Codex default."
                    elif value is not None:
                        self.catalog_note = "Signed in. No models listed. Leave blank for the Codex default."
                    else:
                        self.catalog_note = "Check the Codex CLI and sign in with ChatGPT, then retry."
                elif value is None:
                    # Leave the last successful list and the typed ID intact.
                    self.catalog_note = "Couldn’t reach Ollama. Open it on this computer and retry Find models."
                else:
                    self.model_box.configure(values=tuple(value))
                    self.catalog_note = (f"Choose from {len(value)} models or enter a model ID." if value else
                                         "Ollama is running. Download a local model, then retry Find models.")
                self._settings()
        elif owner is not None and (owner is self.current or owner in self._peers):
            if kind == "done":
                if owner is self.current:
                    self._start_timer = None
                    self.current = self._peers.pop(0) if self._peers else None
                else:
                    self._peers.remove(owner)
                same_editor = (owner.target is not None and self.background_mode
                               and owner.target is self._selected_editor())
                last_in_group = owner.group is not None and self.current is None
                reusable = (not self.one_shot and not owner.cancel.is_set()
                            and isinstance(value, engine.Result) and value.outcome == "sent")
                if ((same_editor and not reusable)
                        or last_in_group and self.background_mode and
                        any(token is owner.target for token, _ in self.editors)):
                    if self.mic is not None:
                        self._mic_off()
                    self.editor_box.set("")
                    self.editors = []
                    self.editor_box.configure(values=())
                if owner.error:
                    outcome, text = "drawing_error", owner.error
                elif owner.cancel.is_set():
                    possible_edit = (isinstance(value, engine.Result) and value.typing_started
                                     or owner.target is not None and owner.dispatched)
                    outcome, text = "stopped", engine.EDIT_WARNING if possible_edit else "Task stopped."
                elif isinstance(value, engine.Result):
                    outcome = value.outcome if type(value.outcome) is str and value.outcome in _OUTCOMES else "finished"
                    text = value.text
                    # A planner can answer without taking a step. Keep the
                    # unused choice for a future submission, never a queued job.
                    if owner.slow and not value.actions and outcome in ("answer", "ask"):
                        self.slow_next = True
                else:
                    outcome, text = "failed", value or "Couldn’t finish the request."
                mark, owner.guide_mark = owner.guide_mark, None
                if (mark and outcome == "guide" and owner.guide and owner.images
                        and not self.launch_only and not self.pending
                        and callable(getattr(self.desktop, "validate_guide_point", None))):
                    surface, point = mark
                    try:
                        self._check_guide_target(surface, point)
                    except (RuntimeError, OSError, ValueError):
                        outcome, text = "changed", "The target moved or is covered. Show it and ask again."
                    else:
                        try:
                            self._highlight(*point, surface=surface)
                        except (ImportError, OSError, RuntimeError, self.tk.TclError):
                            self._dismiss_marker()  # Keep the textual directions.
                if text == engine.EDIT_WARNING or (owner.target is not None and outcome == "unverified"):
                    self._review_edit = True
                    self.edit_notice.grid(row=2, column=0, columnspan=2, sticky="ew", pady=(4, 0))
                status = _OUTCOMES[outcome]
                seconds = max(0.0, time.monotonic() - owner.started)
                self._hold_followups(owner, outcome, text)
                category, summary = owner.summary(local_plan(owner.text))
                task = RecentTask(category, outcome, round(seconds * 1000))
                self._history.appendleft((f"{summary}  ·  {task.result}  ·  {seconds:.1f} s", task))
                owner.text = ""
                self._refresh_recent()
                if self.one_shot and same_editor:
                    text += " Choose Find editors for the next edit."
                if isinstance(value, engine.Result) and (owner.images or value.calls):
                    # Local verification can take extra frames. A call is not proof of delivery.
                    frames = "image" if value.captures == 1 else "images"
                    calls = "call" if value.calls == 1 else "calls"
                    status += f" · {value.captures} {frames} captured · {value.calls} planner {calls}"
                    if owner.provider in _RECIPIENTS:
                        status += f" · {_RECIPIENTS[owner.provider]}"
                if owner.group is not None:
                    owner.group[owner.slot] = task.result
                    text = "  ·  ".join(f"{i}. {v}" for i, v in enumerate(owner.group, 1))
                    if self.current:
                        status = "Editing"
                    elif any(v != _OUTCOMES["sent"] for v in owner.group):
                        status = "Check editors"
                        if _OUTCOMES["failed"] in owner.group:
                            text += "\nEdits marked “Check setup” could not start."
                        text += "\nCheck each document before retrying."
                    else:
                        status = "Edits complete"
                    text += "\nChoose Find editors to refresh the list."
                self._message(status, text)
                if (not owner.cancel.is_set() and not owner.stop_requested
                        and not self.current and status != "Check editors"):
                    self._speak_status(outcome)
                self._next()
            elif not owner.cancel.is_set():
                if kind == "status":
                    if owner.images:
                        recipient = _RECIPIENTS[owner.provider]
                        if self.launch_only and value == "Choose one window to share with the planner":
                            value = f"Choose one window to share with {recipient}"
                        else:
                            value += f" · Images on for {recipient}"
                    self.state.set(value)
                elif kind == "draw":
                    try:
                        self._draw(value)
                    except (ImportError, OSError, RuntimeError, self.tk.TclError):
                        self._clear()
                        owner.error = "Check window manager support for overlays."
                        owner.cancel.set()
                    finally:
                        owner.draw_done.set()

    def _dismiss_marker(self):
        dismiss, self._marker = self._marker, None
        self._cancel_timer(self._marker_timer)
        self._cancel_timer(self._marker_check)
        self._marker_timer = self._marker_check = None
        if dismiss is not None:
            try:
                dismiss()
            except (RuntimeError, OSError):
                pass  # The display may already have closed.

    def _check_guide_target(self, surface, point):
        # Recheck identity, bounds and the topmost control at the marked
        # pixel together, without three extra desktop reads on Tk's thread.
        self.desktop.validate_guide_point(*point, identity=surface.identity, expected_bounds=surface.rect)

    def _highlight(self, x=None, y=None, *, surface=None):
        self._clear()
        dismiss = self._marker = _show_marker(x, y)

        def expire():
            if self._marker is dismiss:
                self._dismiss_marker()
                self._schedule_restore()

        def check_window():
            if self._marker is not dismiss:
                return
            self._marker_check = None
            try:
                self._check_guide_target(surface, (x, y))
            except (RuntimeError, OSError, ValueError):
                expire()
                return
            self._marker_check = self.root.after(180, check_window)

        if surface is not None:
            self._marker_check = self.root.after(180, check_window)
        self._marker_timer = self.root.after(3000, expire)

    def _clear(self):
        self._dismiss_marker()
        if self.overlay:
            self.overlay.destroy()
            self.overlay = None

    def _draw(self, shape):
        """A short-lived drawing board owned by Cloudy, never a mark in another app."""
        if shape == "pointer":
            self._highlight()
            return
        if shape not in SHAPES:
            return
        self._clear()
        if shape == "clear":
            return
        tk = self.tk
        panel = self.overlay = tk.Toplevel(self.root, takefocus=False, bg=_EDGE)
        panel.withdraw()
        panel.overrideredirect(True)
        panel.attributes("-topmost", True)
        if sys.platform == "linux":
            try:
                panel.attributes("-type", "notification")
            except tk.TclError:
                pass  # Older X11 window managers still support override-redirect.
        panel.geometry(f"210x194+{max(0, self.root.winfo_screenwidth()-244)}+52")
        board = tk.Canvas(panel, width=208, height=192, bg="#17284c",
                          highlightthickness=0, takefocus=False)
        board.pack(padx=1, pady=1)
        board.create_text(15, 17, text="Cloudy", fill="white", font=self.bold, anchor="w")
        board.create_text(189, 17, text="×", fill="#c4d3ff", font=self.bold)
        ink = "#89e8dd"
        if shape == "circle":
            board.create_oval(48, 49, 160, 161, width=6, outline=ink)
        elif shape == "star":
            points = []
            for i in range(10):
                angle, radius = math.pi * i / 5, (65 if i % 2 == 0 else 30)
                points.extend((104 + radius * math.sin(angle), 109 - radius * math.cos(angle)))
            board.create_polygon(*points, outline="#ffd87f", fill="", width=5, joinstyle="round")
        elif shape == "arrow":
            board.create_line(49, 150, 156, 57, fill=ink, width=7, arrow="last",
                              arrowshape=(24, 28, 11), capstyle="round")
        else:
            board.create_line(46, 108, 89, 147, 162, 64, fill=ink, width=8,
                              joinstyle="round", capstyle="round")
        panel.bind("<Button-1>", lambda event: self._clear())
        panel.deiconify()
        panel.after(6500, lambda: self._clear() if self.overlay is panel else None)


def run(desktop, *, first_run=False):
    """Start the preview on the caller's main thread."""
    try:
        import tkinter as tk
    except ImportError:
        raise RuntimeError("Cloudy needs Python with Tk support.") from None
    try:
        root = tk.Tk()
    except tk.TclError:
        raise RuntimeError("Cloudy needs a graphical desktop with Tk.") from None
    preview = _Preview(root, desktop)
    try:
        if first_run:
            root.after_idle(preview._open_setup)
        if preview.tray_active:
            try:
                if not preview.tray.start():
                    preview._stop_tray()
            except Exception:
                preview._stop_tray()
        root.mainloop()
    finally:
        if not preview.closed:
            preview._end_timers()
            preview._forget_saved()
            preview._stop_tray()
