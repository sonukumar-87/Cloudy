"""Optional Windows/Linux quick actions. No Tk or tray imports at startup."""

from __future__ import annotations

import os
import sys
import threading
from contextlib import suppress
from dataclasses import dataclass
from typing import Callable, NamedTuple


_START_TIMEOUT = 1.0
IMAGE_RECIPIENTS = {"ollama": "local Ollama", "codex": "OpenAI via Codex", "openai": "OpenAI",
                    "openrouter": "OpenRouter and the model provider"}
_INPUT_STATUS = {"starting": "Starting mic", "silent": "No mic signal", "muting": "Muting mic",
                 "finishing": "Finishing voice request"}
TASK_CATEGORIES = {"window": "Window layout", "web": "Open in browser", "launch": "App launch",
                   "key": "Shortcut", "type": "Typing", "draw": "Drawing", "scroll": "Scrolling",
                   "steps": "Local steps", "planner": "Planner request", "other": "Other request",
                   "local": "Local request", "append": "Append"}
TASK_OUTCOMES = {"guide": "Guide", "sent": "Sent", "answer": "Answer", "ask": "Your turn",
                 "changed": "Target changed", "failed": "Check setup", "limit": "Limit reached",
                 "stopped": "Stopped", "timeout": "Timed out", "unverified": "Check result",
                 "drawing_error": "Drawing unavailable", "finished": "Finished"}


@dataclass(frozen=True, slots=True)
class RecentTask:
    """Only fixed codes and elapsed time cross the menu thread boundary."""

    category: str
    outcome: str
    milliseconds: int

    def __post_init__(self):
        if (type(self.category) is not str or self.category not in TASK_CATEGORIES
                or type(self.outcome) is not str or self.outcome not in TASK_OUTCOMES
                or type(self.milliseconds) is not int or self.milliseconds < 0):
            raise ValueError("Invalid task status")

    @property
    def result(self):
        return "Step shown" if self.outcome == "guide" else TASK_OUTCOMES[self.outcome]

    @property
    def label(self):
        ms = self.milliseconds
        if ms < 1000:
            duration = f"{ms} ms"
        elif ms < 3_600_000:
            duration = f"{ms / 1000:.1f} s"
        else:
            duration = "1 h+"
        return f"{TASK_CATEGORIES[self.category]} · {self.result} · {duration}"


class _State(NamedTuple):
    listening: bool = False
    guide: bool = False
    busy: bool = False
    recent_count: int = 0
    background: bool = False
    mic_status: str = ""
    image_provider: str = ""
    recent: tuple[RecentTask, ...] = ()
    live: bool = False

    @property
    def mic_action(self):
        if self.mic_status == "muting":
            return None
        return "mute" if self.listening or self.mic_status else "mic"

    @property
    def mic_label(self):
        if self.mic_status == "muting":
            return "Muting…"
        if self.mic_status == "finishing":
            return "Cancel voice request"
        if self.mic_action == "mute":
            return "Mute"
        return "Listen · GPT Live (paid)" if self.live else "Listen"

    @property
    def status(self):
        parts = ["Working" if self.busy else "Ready"]
        if self.live:
            parts.append("GPT Live · OpenAI")
        if self.listening:
            parts.append("Listening")
        elif self.mic_status:
            parts.append(_INPUT_STATUS[self.mic_status])
        if self.guide:
            parts.append("Guide only")
        if self.background:
            parts.append("Background")
        if self.image_provider:
            parts.append("Images for " + IMAGE_RECIPIENTS[self.image_provider])
        if self.recent_count:
            parts.append(f"{self.recent_count} recent")
        return " · ".join(parts)


def _make_icon(session):
    # Importing pystray itself can open a display connection or fail.
    import pystray
    from PIL import Image, ImageDraw

    if not pystray.Icon.HAS_MENU:
        return None

    image = Image.new("RGBA", (64, 64), (0, 0, 0, 0))
    pen = ImageDraw.Draw(image)
    pen.ellipse((1, 1, 62, 62), fill="#2855cf")
    for box in ((10, 26, 31, 46), (20, 15, 46, 41), (31, 24, 54, 46)):
        pen.ellipse(box, fill="white")
    pen.rectangle((20, 32, 43, 46), fill="white")

    item = pystray.MenuItem
    modes = []
    if session.foreground:
        modes.append(item("Act (foreground)", session.action("foreground"),
                          checked=lambda _: not (session.state.guide or session.state.background)))
    controls = (
        item("Show Cloudy", session.action("show"), default=True),
        item(lambda _: session.state.status, None, enabled=False),
        pystray.Menu.SEPARATOR,
        item(lambda _: session.state.mic_label, session.action("mic"),
             enabled=lambda _: session.state.mic_action is not None),
        *modes,
        item("Guide only", session.action("guide"), checked=lambda _: session.state.guide),
        item("Background", session.action("background"), checked=lambda _: session.state.background),
        item("Stop", session.action("stop")),
        pystray.Menu.SEPARATOR,
        item("Recent tasks", session.action("recent")),
    )
    quit_item = item("Quit Cloudy", session.action("quit"))

    def entries():
        # Build each menu from one immutable snapshot. Native disabled items
        # follow the host theme and have no callback or task to replay.
        rows = session.state.recent
        yield from controls
        for task in rows:
            yield item(task.label, None, enabled=False)
        yield pystray.Menu.SEPARATOR
        yield quit_item

    return pystray.Icon("cloudy", image, "Cloudy", pystray.Menu(entries))


class _Session:
    """One backend lifetime. Old callbacks stay retired across restarts."""

    def __init__(self, emit, state, foreground=False):
        self.emit = emit
        self.state = state
        self.foreground = foreground
        self.ready = threading.Event()
        self.closed = threading.Event()
        self.changed = threading.Event()

    def action(self, name):
        def clicked(icon, item):
            if self.closed.is_set() or not self.ready.is_set():
                return
            # Queue the intent now so a delayed Mute can never start capture.
            action = self.state.mic_action if name == "mic" else name
            if action is not None:
                self.emit(action)

        return clicked

    def close(self):
        self.closed.set()
        self.changed.set()
        self.ready.set()

    def _setup(self, icon):
        # pystray gives setup its own thread. Coalesce refreshes here so Tk
        # never waits for a menu redraw or for native teardown.
        try:
            if self.closed.is_set():
                return
            icon.title = "Cloudy · " + self.state.status
            icon.visible = True
            self.ready.set()
            while self.changed.wait():
                self.changed.clear()
                if self.closed.is_set():
                    break
                icon.title = "Cloudy · " + self.state.status
                icon.update_menu()
        except Exception:
            # A desktop host can disappear while the window stays usable.
            pass
        finally:
            self.close()
            with suppress(Exception):
                icon.stop()

    def run(self):
        try:
            icon = _make_icon(self)
            if icon is not None and not self.closed.is_set():
                icon.run(setup=self._setup)
        except (Exception, SystemExit):
            # Optional imports and platform backends can both fail at runtime.
            pass
        finally:
            self.close()


class QuickTray:
    """Call lifecycle methods on the owner thread. emit must only queue events."""

    def __init__(self, emit: Callable[[str], None], *, foreground: bool = False):
        self._emit = emit
        self._foreground = foreground
        self._state = _State()
        self._session: _Session | None = None

    def start(self) -> bool:
        if self._session is not None and not self._session.closed.is_set():
            return True
        if sys.platform not in ("win32", "linux"):
            return False
        if sys.platform == "linux" and not (os.getenv("DISPLAY") or os.getenv("WAYLAND_DISPLAY")):
            return False

        session = _Session(self._emit, self._state, self._foreground)
        self._session = session
        try:
            threading.Thread(target=session.run, name="CloudyTray", daemon=True).start()
            if session.ready.wait(_START_TIMEOUT) and not session.closed.is_set():
                return True
        except RuntimeError:
            pass
        self.stop()
        return False

    def update(self, listening: bool, guide: bool, busy: bool, recent: tuple[RecentTask | str, ...],
               *, background: bool = False, mic_status: str = "", image_provider: str = "",
               live: bool = False) -> None:
        # Legacy strings contribute only to the count. Never parse or keep them.
        rows = tuple(task for task in recent[:3] if type(task) is RecentTask)
        state = _State(bool(listening), bool(guide), bool(busy), len(recent), bool(background),
                       mic_status if not listening and type(mic_status) is str and mic_status in _INPUT_STATUS else "",
                       image_provider if type(image_provider) is str and image_provider in IMAGE_RECIPIENTS else "",
                       rows, live is True)
        if state == self._state:
            return
        self._state = state
        session = self._session
        if session is not None and not session.closed.is_set():
            session.state = state
            session.changed.set()

    def stop(self) -> None:
        session, self._session = self._session, None
        if session is not None:
            session.close()
