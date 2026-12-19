"""Cloudy's portable Tk preview. Importing this module opens no windows or devices."""

from __future__ import annotations

import math
import queue
import sys
import threading
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path

from . import engine, voice
from .commands import SHAPES, local_plan, request_shape
from .planners import installed_models, planner_for


_PROVIDERS = {"Native": "native", "Ollama": "ollama", "Codex": "codex", "OpenAI": "openai"}
_BG, _CARD, _INK, _MUTED = "#f2f5fa", "#ffffff", "#182540", "#52647e"
_BLUE, _TINT, _EDGE, _GREEN = "#2855cf", "#eaf0ff", "#d9e0ed", "#087862"


@dataclass(eq=False)
class _Job:
    text: str
    spoken: bool
    provider: str
    model: str
    images: bool
    guide: bool
    cancel: threading.Event = field(default_factory=threading.Event)
    error: str = ""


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


def _minimize(root):
    if sys.platform != "win32":
        root.iconify()
        return
    # Tk 8.6 uses SW_SHOWMINNOACTIVE for iconify on Windows. SW_MINIMIZE lets
    # Windows activate the next window. Only touch our own Tk wrapper HWND.
    import ctypes as C
    user = C.WinDLL("user32", winmode=0x800)
    user.GetAncestor.argtypes, user.GetAncestor.restype = (C.c_void_p, C.c_uint32), C.c_void_p
    user.GetWindowThreadProcessId.argtypes = (C.c_void_p, C.c_void_p)
    user.GetWindowThreadProcessId.restype = C.c_uint32
    user.ShowWindow.argtypes, user.ShowWindow.restype = (C.c_void_p, C.c_int), C.c_int
    hwnd = user.GetAncestor(root.winfo_id(), 2)
    if not hwnd or user.GetWindowThreadProcessId(hwnd, None) != threading.get_native_id():
        raise RuntimeError("Cloudy window unavailable")
    user.ShowWindow(hwnd, 6)


def _execute(desktop, job, events):
    """Worker boundary. Only plain data crosses into Tk's event loop."""
    planner = None
    result = None

    def post(kind, value):
        if not job.cancel.is_set():
            events.put((kind, job, value))

    try:
        if job.cancel.is_set():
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
                draw=lambda shape: post("draw", shape), status=lambda text: post("status", text),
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
        events.put(("done", job, result))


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
                image = tk.PhotoImage(master=parent, file=str(path))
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
        self.events, self.pending = queue.SimpleQueue(), deque()
        self.current = self.mic = self.voice_token = self.overlay = None
        self.restore = self.closed = self.stopping_mic = False
        self.inputs = [None]
        self.models = {}
        self.provider = "native"
        self.provider_name = tk.StringVar(root, "Native")
        self.model = tk.StringVar(root)
        self.guide, self.images = tk.BooleanVar(root), tk.BooleanVar(root)
        self.state = tk.StringVar(root, "Ready")
        self.queue_size = tk.StringVar(root)
        self.voice_state = tk.StringVar(root, "Local speech · Microphone off")
        self.notice = tk.StringVar(root)

        root.title("Cloudy")
        root.configure(bg=_BG)
        family = font.nametofont("TkDefaultFont", root=root).actual("family")
        self.normal, self.small = (family, 10), (family, 9)
        self.bold = (family, 10, "bold")
        self.logo = _mark(tk, root)
        if self.logo:
            root.iconphoto(True, self.logo)
        page = tk.Frame(root, bg=_BG, padx=20, pady=16)
        page.pack(fill="both", expand=True)
        page.columnconfigure(0, weight=1)
        page.rowconfigure(4, weight=1)

        def label(parent, text, face=None, color=_INK, **options):
            return tk.Label(parent, text=text, bg=parent["bg"], fg=color, anchor="w",
                            font=face or self.normal, **options)

        def button(parent, title, command, bg=_TINT, fg=_BLUE):
            return tk.Button(parent, text=title, font=self.bold, command=command,
                             bg=bg, fg=fg, activebackground="#d9e5ff", activeforeground=_INK,
                             relief="flat", bd=0, highlightthickness=1,
                             highlightbackground=bg, highlightcolor=_BLUE,
                             cursor="hand2", padx=12, pady=6)

        def section(row, color=_CARD):
            box = tk.Frame(page, bg=color, padx=14, pady=12,
                           highlightthickness=1, highlightbackground=_EDGE)
            box.grid(row=row, column=0, sticky="nsew", pady=(10, 0))
            return box

        header = tk.Frame(page, bg=_BG)
        header.grid(row=0, column=0, sticky="ew")
        if self.logo:
            label(header, "", image=self.logo).pack(side="left", padx=(0, 8))
        label(header, "Cloudy", (family, 19, "bold")).pack(side="left")
        label(header, "Preview", self.small, _MUTED).pack(side="left", padx=10)
        button(header, "Stop", self._stop, "#ffe8eb", "#a12239").pack(side="right")
        label(header, "", self.small, _MUTED, textvariable=self.queue_size).pack(side="right", padx=10)

        task = section(1)
        task.columnconfigure(0, weight=1)
        label(task, "What would you like to do?", self.bold).grid(row=0, column=0, sticky="w")
        self.guide_box = tk.Checkbutton(task, text="Guide only", variable=self.guide, bg=_CARD,
                                        activebackground=_CARD, fg=_BLUE, font=self.bold)
        self.guide_box.grid(row=0, column=1, sticky="e")
        self.entry = tk.Entry(task, font=(family, 12), fg=_INK, relief="flat",
                              highlightthickness=1, highlightbackground=_EDGE,
                              highlightcolor=_BLUE, insertbackground=_BLUE)
        self.entry.grid(row=1, column=0, sticky="ew", ipady=7, pady=8, padx=(0, 10))
        button(task, "Run  ↵", self._typed, _BLUE, "white").grid(row=1, column=1, sticky="ew")
        self.entry.bind("<Return>", self._typed)
        self.entry.bind("<KP_Enter>", self._typed)
        examples = tk.Frame(task, bg=_CARD)
        examples.grid(row=2, column=0, columnspan=2, sticky="ew")
        label(examples, "Try", self.small, _MUTED).pack(side="left", padx=(0, 6))
        for example in ("Open notes", "New tab", "Draw a star"):
            chip = button(examples, example, lambda text=example: self._example(text), _BG)
            chip.configure(font=self.small, pady=2, padx=6)
            chip.pack(side="left", padx=(0, 6))

        audio = section(2)
        audio.columnconfigure(1, weight=1)
        self.listen = button(audio, "Listen", self._toggle_mic)
        self.listen.grid(row=0, column=0, sticky="ew", padx=(0, 10))
        self.device = ttk.Combobox(audio, state="readonly", values=("Default input",), font=self.normal)
        self.device.current(0)
        self.device.grid(row=0, column=1, sticky="ew", ipady=3)
        self.scan = button(audio, "Find inputs", self._devices, _BG)
        self.scan.grid(row=0, column=2, padx=(10, 0))
        self.level = ttk.Progressbar(audio, maximum=1, length=74, mode="determinate")
        self.level.grid(row=1, column=0, sticky="ew", pady=(9, 0), padx=(0, 10))
        label(audio, "", self.small, _MUTED, textvariable=self.voice_state, wraplength=400,
              justify="left").grid(row=1, column=1, columnspan=2, sticky="w", pady=(9, 0))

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
            options, text="Include images of the visible active window", variable=self.images,
            font=self.normal, bg=_CARD, activebackground=_CARD, fg=_INK, command=self._notice,
        )
        self.image_box.grid(row=2, column=0, columnspan=3, sticky="w")
        self.help = label(options, "", self.small, _MUTED, textvariable=self.notice,
                          justify="left", wraplength=480)
        self.help.grid(row=3, column=0, columnspan=3, sticky="ew", pady=(3, 0))
        options.bind("<Configure>", lambda event: self.help.configure(wraplength=max(200, event.width - 34)))

        activity = section(4, "#e8eef9")
        activity.columnconfigure(0, weight=1)
        activity.rowconfigure(1, weight=1)
        label(activity, "", self.bold, _BLUE, textvariable=self.state).grid(row=0, column=0, sticky="w")
        self.output = tk.Text(activity, width=51, height=3, wrap="word", font=self.normal,
                              bg=activity["bg"], fg=_INK, relief="flat", bd=0, highlightthickness=0)
        self.output.grid(row=1, column=0, sticky="nsew", pady=(5, 0))
        scroll = ttk.Scrollbar(activity, command=self.output.yview)
        scroll.grid(row=1, column=1, sticky="ns")
        self.output.configure(yscrollcommand=scroll.set)
        self._message("Ready", "Guide only shows the next step. Typed tasks minimize Cloudy. "
                      "Reopen it to stop, or say “stop” while listening.")
        self._settings()
        root.protocol("WM_DELETE_WINDOW", self._close)
        root.bind("<Escape>", self._stop)
        root.update_idletasks()
        root.minsize(max(root.winfo_reqwidth(), 520), root.winfo_reqheight())
        self.entry.focus_set()
        root.after(35, self._poll)

    def _message(self, status, text):
        self.state.set(status)
        self.output.configure(state="normal")
        self.output.delete("1.0", "end")
        self.output.insert("1.0", text)
        self.output.configure(state="disabled")

    def _example(self, text):
        self.entry.delete(0, "end")
        self.entry.insert(0, text)
        self.entry.focus_set()

    def _provider(self, event=None):
        self.models[self.provider] = self.model.get()
        self.provider = _PROVIDERS[self.provider_name.get()]
        self.model.set(self.models.get(self.provider, ""))
        self.model_box.configure(values=())
        self.images.set(False)
        self._settings()

    def _notice(self):
        details = {
            "native": "Runs exact commands locally. No planner, images or network requests.",
            "ollama": "Unmatched requests and app context go to local Ollama. Choose an installed model.",
            "codex": "Unmatched requests and app context go to Codex. Leave model blank for its default.",
            "openai": "Unmatched requests and app context go to OpenAI. Enter a model ID.",
        }[self.provider]
        if self.provider != "native":
            warning = ("Images ON. Overlapping windows and private content can be sent with each step."
                       if self.images.get() else
                       "Images can include overlapping windows and private content.")
            details = warning + "\n" + details
        self.notice.set(details)
        self.help.configure(fg="#934619" if self.images.get() else _MUTED)

    def _settings(self):
        locked = bool(self.current or self.pending or self.mic)
        local = self.provider == "native"
        self.providers.configure(state="disabled" if locked else "readonly")
        self.model_box.configure(state="disabled" if locked or local else "normal")
        self.image_box.configure(state="disabled" if locked or local else "normal")
        self.guide_box.configure(state="disabled" if locked else "normal")
        self.scan_models.configure(state="normal" if not locked and self.provider == "ollama" else "disabled")
        self.queue_size.set(f"{len(self.pending)} queued" if self.pending else "")
        self._notice()

    def _models(self):
        self.scan_models.configure(state="disabled")
        _background(self.events, "models", None, installed_models)

    def _devices(self):
        self.scan.configure(state="disabled")
        _background(self.events, "devices", None, voice.devices)

    def _toggle_mic(self):
        if self.mic:
            self._mic_off()
            return
        if self.stopping_mic:
            return
        index = self.device.current()
        if not 0 <= index < len(self.inputs):
            self.voice_state.set("Select a microphone first.")
            return
        token = self.voice_token = object()
        events = self.events
        self.voice_state.set("Preparing local speech")
        self.listen.configure(text="Mute", fg=_GREEN)
        self.device.configure(state="disabled")
        self.scan.configure(state="disabled")
        try:
            self.mic = voice.Microphone(
                on_text=lambda text: events.put(("speech", token, text)),
                on_status=lambda status: events.put(("voice", token, status)),
                on_level=lambda level: events.put(("level", token, level)),
                device=self.inputs[index],
            )
            self.mic.start()
        except Exception:
            self._mic_off("Voice input unavailable. Check the local speech setup.")
        self._settings()

    def _mic_off(self, reason="Local speech · Microphone off"):
        mic, self.mic = self.mic, None
        self.voice_token = None
        self.level.configure(value=0)
        self.voice_state.set(reason)
        self.listen.configure(text="Listen", fg=_BLUE)
        if mic:
            self.stopping_mic = True
            self.listen.configure(state="disabled")
            _background(self.events, "muted", None, mic.stop)
        elif not self.stopping_mic:
            self.device.configure(state="readonly")
            self.scan.configure(state="normal")
        self._settings()

    def _typed(self, event=None):
        if self._submit(self.entry.get(), False):
            self.entry.delete(0, "end")
        return "break"

    def _submit(self, text, spoken):
        text = text.lstrip()
        try:
            route = request_shape(text)
        except ValueError:
            self._message("Check your request", "Use 1 to 4096 characters.")
            return False
        if route == "native" and local_plan(text)[0].kind == "stop":
            self._stop()
            return True
        if (route == "planner" and self.provider in ("ollama", "openai")
                and not self.model.get().strip()):
            self._message("Choose a model", "Mute voice input to edit settings, then enter a model name."
                          if self.mic else "Enter a model name before making this request.")
            return False
        self.pending.append(_Job(text, spoken, self.provider, self.model.get().strip(),
                                 self.images.get() and self.provider != "native", self.guide.get()))
        self._next()
        return True

    def _next(self):
        self._settings()
        if self.current:
            return
        if not self.pending:
            if self.restore:
                self.root.after_idle(self._restore)
            return
        job = self.current = self.pending.popleft()
        self._settings()
        self._message("Voice request" if job.spoken else "Starting", job.text)
        if job.images:
            self._clear()
        delay = 0
        if not job.spoken and self.root.state() in ("normal", "zoomed"):
            try:
                _minimize(self.root)
            except (RuntimeError, OSError, self.tk.TclError):
                self.root.after_idle(lambda: self._event("done", job, "Cloudy could not minimize."))
                return
            self.restore = True
            delay = 240  # Let the window manager return focus before the first observation.
        self.root.after(delay, lambda: self._start(job))

    def _start(self, job):
        if job is not self.current or self.closed:
            return
        if job.cancel.is_set():
            self._event("done", job, None)
            return
        if not job.spoken and self.restore and self.root.state() not in ("iconic", "withdrawn"):
            self._event("done", job, "Cloudy is still visible. Select the target app and try again.")
            return
        try:
            threading.Thread(target=_execute, args=(self.desktop, job, self.events), daemon=True).start()
        except RuntimeError:
            self._event("done", job, "Could not start the task worker.")

    def _restore(self):
        if not self.restore or self.closed or self.current or self.pending:
            return
        self.restore = False
        if self.root.state() == "iconic":
            self.root.deiconify()

    def _stop(self, event=None):
        if self.current:
            self.current.cancel.set()
        self.pending.clear()
        self._clear()
        self.images.set(False)
        self._mic_off()
        if self.current:
            self._message("Stopping", "Queue cleared. Waiting for the current step to finish.")
        else:
            self._message("Stopped", "Queue cleared and microphone off.")
            self.root.after_idle(self._restore)
        return "break"

    def _close(self):
        self.closed = True
        self._stop()
        self.root.destroy()

    def _poll(self):
        # Keep Tk responsive even when speech events arrive faster than rendering.
        for _ in range(64):
            try:
                event = self.events.get_nowait()
            except queue.Empty:
                break
            self._event(*event)
        if not self.closed:
            self.root.after(35, self._poll)

    def _event(self, kind, owner, value):
        if self.closed:
            return
        if kind in ("speech", "voice", "level"):
            if owner is not self.voice_token or self.mic is None:
                return
            if kind == "speech":
                self._submit(value, True)
            elif kind == "level":
                self.level.configure(value=value)
            else:
                self.voice_state.set(value)
                if not self.mic.is_running:
                    # A fast setup failure may already have queued both startup
                    # and error messages. Drain those before retiring the token.
                    self.root.after_idle(lambda: self._retire_mic(owner))
        elif kind == "muted":
            self.stopping_mic = False
            self.listen.configure(state="normal")
            self.device.configure(state="readonly")
            self.scan.configure(state="normal")
            self.root.after_idle(self._restore)
        elif kind == "devices":
            if self.mic or self.stopping_mic:
                return
            choices = value or []
            self.inputs = [None] + [index for index, _ in choices]
            names = ["Default input"] + [f"{name} ({index})" for index, name in choices]
            self.device.configure(values=names)
            self.device.current(0)
            self.scan.configure(state="normal")
            self.voice_state.set("Choose an input, then Listen." if choices else "No extra inputs found.")
        elif kind == "models":
            if self.provider == "ollama":
                self.model_box.configure(values=tuple(value or ()))
                if not value and not self.current:
                    self._message("No models found", "Check that Ollama is running with a local model.")
                self._settings()
        elif owner is self.current and owner is not None:
            if kind == "done":
                self.current = None
                if owner.error:
                    self._message("Drawing unavailable", owner.error)
                elif owner.cancel.is_set():
                    self._message("Stopped", "No more actions queued.")
                elif isinstance(value, engine.Result):
                    status = {"guide": "Guide", "sent": "Sent", "answer": "Answer",
                              "ask": "Your turn", "changed": "Focus changed",
                              "failed": "Check setup", "limit": "Limit reached",
                              "stopped": "Stopped"}.get(value.outcome, "Finished")
                    if value.captures:
                        status += f"   ·   {value.captures} " + ("image" if value.captures == 1 else "images")
                    self._message(status, value.text)
                else:
                    self._message("Check setup", value or "Couldn’t finish the request.")
                self._next()
            elif not owner.cancel.is_set():
                if kind == "status":
                    self.state.set(value)
                elif kind == "draw":
                    try:
                        self._draw(value)
                    except self.tk.TclError:
                        self._clear()
                        owner.error = "Check window manager support for overlays."
                        owner.cancel.set()

    def _retire_mic(self, token):
        if token is self.voice_token and not self.closed:
            self._mic_off(self.voice_state.get())

    def _clear(self):
        if self.overlay:
            self.overlay.destroy()
            self.overlay = None

    def _draw(self, shape):
        """A short-lived drawing board owned by Cloudy, never a mark in another app."""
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


def run(desktop):
    """Start the preview on the caller's main thread."""
    try:
        import tkinter as tk
    except ImportError:
        raise RuntimeError("Cloudy needs Python with Tk support.") from None
    try:
        root = tk.Tk()
    except tk.TclError:
        raise RuntimeError("Cloudy needs a graphical desktop with Tk.") from None
    _Preview(root, desktop)
    root.mainloop()
