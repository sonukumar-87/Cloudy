"""Session-only speech choices. This window never starts audio or a connection."""

from __future__ import annotations

from dataclasses import dataclass
import importlib.util
import os
import sys

from .openai_speech import MODELS, VOICES, valid_key_format
from .voice import PARAKEET_SETUP, bundled_repair


VOICE_SETUP_PENDING = "Finish or cancel the Parakeet download in Set up first."


@dataclass(frozen=True)
class SpeechChoice:
    live: bool = False
    reply: str = "off"
    voice: str = "marin"


_INK, _MUTED, _BLUE = "#182540", "#52647e", "#2855cf"
_TINT, _AMBER = "#eaf0ff", "#8c4012"


def _has_module(name: str) -> bool:
    # Importing sounddevice would initialize PortAudio on the settings thread.
    try:
        return importlib.util.find_spec(name) is not None
    except (ImportError, OSError, RuntimeError, ValueError):
        return False


def _has_transport() -> bool:
    # The separate "websocket" distribution also uses this import name.
    from importlib.metadata import version

    try:
        if not _has_module("websocket"):
            return False
        major, minor, *_ = (version("websocket-client") or "").split(".")
        return int(major) == 1 and int(minor) >= 9
    except (ImportError, OSError, ValueError):
        return False


def _setup_needed(*, live: bool) -> str:
    steps = []
    key = os.getenv("OPENAI_API_KEY", "")
    if not valid_key_format(key):
        steps.append("Set OPENAI_API_KEY and restart Cloudy." if not key.strip() else
                     "Fix OPENAI_API_KEY and restart Cloudy. Use 1–4096 printable ASCII characters without spaces.")
    # GPT replies use a raw output stream. Only Live also needs NumPy.
    required = ("sounddevice", "numpy") if live else ("sounddevice",)
    missing = [name for name in required if not _has_module(name)]
    if not _has_transport():
        missing.append('"websocket-client>=1.9,<2"')
    if missing:
        repair = bundled_repair()
        steps.append(f"Speech libraries missing. {repair}" if repair else
                     "Run python -m pip install " + " ".join(missing))
    return " ".join(steps)


class VoiceOptions:
    """A disposable draft of the current speech settings, reloaded on each show."""

    def __init__(self, app):
        self.app = app
        self._visible = False
        tk = app.tk
        ttk = tk.ttk  # The preview already loads Tk and ttk together.
        win = self.window = tk.Toplevel(app.root, bg="white")
        win.withdraw()
        win.title("Voice options")
        win.transient(app.root)
        win.protocol("WM_DELETE_WINDOW", self.close)
        win.bind("<Escape>", self._escape)
        win.columnconfigure(0, weight=1)
        win.rowconfigure(0, weight=1)

        self.live = tk.BooleanVar(win)
        self.reply = tk.StringVar(win, "off")
        self.voice = tk.StringVar(win, "marin")

        # Only the options scroll. Consent, setup issues and actions stay in view.
        canvas = self.canvas = tk.Canvas(win, bg="white", highlightthickness=0,
                                        width=1, height=1, yscrollincrement=12)
        canvas.grid(row=0, column=0, sticky="nsew")
        rail = ttk.Scrollbar(win, orient="vertical", command=canvas.yview)
        rail.grid(row=0, column=1, sticky="ns")
        canvas.configure(yscrollcommand=rail.set)
        body = tk.Frame(canvas, bg="white")
        item = canvas.create_window(0, 0, anchor="nw", window=body)
        canvas.bind("<Configure>", lambda e: canvas.itemconfigure(item, width=e.width))
        body.bind("<Configure>", lambda _: canvas.configure(scrollregion=canvas.bbox("all")))
        win.bind("<MouseWheel>", self._wheel)
        win.bind("<Button-4>", self._wheel)
        win.bind("<Button-5>", self._wheel)

        def label(parent, text, *, font=app.small, color=_MUTED, bg="white"):
            widget = tk.Label(parent, text=text, anchor="w", justify="left", font=font,
                              bg=bg, fg=color, width=1, wraplength="290p")
            widget.bind("<Configure>", lambda e: widget.configure(wraplength=max(1, e.width - 6)))
            widget.pack(fill="x", pady=(0, 4))
            return widget

        def radio(parent, text, variable, value):
            widget = tk.Radiobutton(parent, text=text, variable=variable, value=value,
                                    font=app.normal, anchor="w", justify="left", takefocus=True,
                                    bg="white", fg=_INK, selectcolor=_TINT, activebackground=_TINT,
                                    highlightcolor=_BLUE, highlightthickness=2)
            widget.pack(fill="x")
            widget.bind("<FocusIn>", self._reveal)
            widget.bind("<Configure>", lambda e: widget.configure(wraplength=max(1, e.width - 36)))
            return widget

        heading = tk.Frame(body, bg=_TINT, padx=16, pady=8)
        heading.pack(fill="x")
        label(heading, "Voice options", font=(app.normal[0], 15, "bold"), color=_INK, bg=_TINT)
        label(heading, "Just for this session. Apply won’t turn on your mic.", bg=_TINT)
        inputs = tk.Frame(body, bg="white", padx=16, pady=9)
        inputs.pack(fill="x")
        label(inputs, "Speech input", font=app.bold, color=_BLUE)
        self.local = radio(inputs, "Parakeet v3 · Recommended", self.live, False)
        setup = PARAKEET_SETUP if getattr(sys, "frozen", False) else "Set up → Listening for the packages and model"
        label(inputs, f"Recognize speech locally. Open {setup}.")
        self.hosted = radio(inputs, "GPT Live · OpenAI API", self.live, True)
        label(inputs, "This paid option streams microphone audio to OpenAI while listening, "
                      "even in Guide only and with any planner, including Native.")

        ttk.Separator(body, orient="horizontal").pack(fill="x", padx=16)
        replies = tk.Frame(body, bg="white", padx=16, pady=9)
        replies.pack(fill="x")
        label(replies, "Spoken replies", font=app.bold, color=_BLUE)
        radio(replies, "Off", self.reply, "off")
        radio(replies, "System · installed voice", self.reply, "system")
        for model in MODELS:
            radio(replies, model, self.reply, model)
        label(replies, "For paid GPT replies, Cloudy sends only brief status text to OpenAI.")
        row = tk.Frame(replies, bg="white")
        row.pack(fill="x", pady=(3, 0))
        tk.Label(row, text="GPT voice", bg="white", fg=_INK, font=app.bold).pack(side="left", padx=(0, 10))
        self.voice_box = ttk.Combobox(row, values=VOICES, textvariable=self.voice, width=10,
                                      state="disabled", font=app.normal)
        self.voice_box.pack(side="left", fill="x", expand=True)
        self.voice_box.bind("<FocusIn>", self._reveal)
        # Scrolling through the panel should never change the selected voice.
        for event in ("<MouseWheel>", "<Button-4>", "<Button-5>"):
            self.voice_box.bind(event, self._wheel)

        footer = tk.Frame(win, bg=_TINT, padx=14, pady=9)
        footer.grid(row=1, column=0, columnspan=2, sticky="ew")
        self.disclosure = label(footer, "", color=_INK, bg=_TINT)
        self.notice = label(footer, "", color=_AMBER, bg=_TINT)
        actions = tk.Frame(footer, bg=_TINT)
        actions.pack(fill="x")

        def button(text, command, bg, fg):
            return tk.Button(actions, text=text, command=command, font=app.bold, bg=bg, fg=fg,
                             activebackground="#d9e5ff", activeforeground=_INK, relief="flat",
                             highlightcolor=_INK, highlightthickness=2, takefocus=True, bd=0,
                             cursor="hand2", padx=10, pady=5)

        button("Cancel", self.close, "white", _BLUE).pack(side="left")
        self.apply_button = button("Apply", self._apply, _BLUE, "white")
        self.apply_button.pack(side="right")
        for variable in (self.live, self.reply, self.voice):
            variable.trace_add("write", self._refresh)

    def show(self):
        self._visible = False
        choice = self.app.speech_choice
        self.live.set(choice.live)
        self.reply.set(choice.reply)
        self.voice.set(choice.voice)
        self._visible = True
        self._refresh()
        root = self.app.root
        width = min(root.winfo_pixels("350p"), max(1, root.winfo_screenwidth() - 36))
        screen = root.winfo_screenheight()
        height = min(root.winfo_pixels("410p"), screen - min(88, screen // 5))
        self.window.geometry(f"{width}x{height}")
        self.canvas.yview_moveto(0)
        self.window.deiconify()
        self.window.lift()
        (self.hosted if choice.live else self.local).focus_set()

    def _escape(self, event):
        self.app._stop()
        return self.close()

    def close(self, event=None):
        self._visible = False
        self.window.withdraw()
        return "break"

    def _wheel(self, event):
        up = event.num == 4 or (event.num != 5 and event.delta > 0)
        self.canvas.yview_scroll(-3 if up else 3, "units")
        return "break"

    def _reveal(self, event):
        # Keep keyboard navigation usable even on a short screen.
        canvas = self.canvas
        top = event.widget.winfo_rooty() - canvas.winfo_rooty()
        overflow = top + event.widget.winfo_height() - canvas.winfo_height()
        if top < 0:
            canvas.yview_scroll(top // 12, "units")
        elif overflow > 0:
            canvas.yview_scroll((overflow + 11) // 12, "units")

    def _refresh(self, *_):
        if not self._visible:
            return
        reply, voice = self.reply.get(), self.voice.get()
        gpt = reply in MODELS
        live = self.live.get()
        paid = live or gpt
        self.voice_box.configure(state="readonly" if gpt else "disabled")
        if paid:
            data = []
            if live:
                data.append("microphone audio")
            if gpt:
                data.append("brief status text")
            summary = f"OpenAI receives {' and '.join(data)}. API usage is billed separately from ChatGPT."
        else:
            summary = "Speech stays local. Your planner may still receive transcribed words."
        self.disclosure.configure(text=summary, fg=_AMBER if paid else _INK)
        if self.app.setup is not None and self.app.setup.installing:
            issue = VOICE_SETUP_PENDING
        elif reply not in ("off", "system", *MODELS) or voice not in VOICES:
            issue = "Choose a listed reply and voice."
        else:
            issue = _setup_needed(live=live) if paid else ""
        self.notice.configure(text=issue)
        self.apply_button.configure(text="Apply paid API" if paid else "Apply",
                                    state="disabled" if issue else "normal")
        if not issue:
            return SpeechChoice(live, reply, voice)

    def _apply(self):
        choice = self._refresh()
        if choice is None:
            return
        if self.app._apply_speech_choice(choice):
            self.close()
        else:
            self.notice.configure(text="Mute the mic and wait for active tasks to finish, then apply again.")
