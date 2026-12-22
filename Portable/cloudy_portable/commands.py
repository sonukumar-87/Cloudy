"""Exact, whole-request local commands and the shared planner protocol."""
from __future__ import annotations

import json
import sys
from dataclasses import dataclass

from .web_requests import web_request


class StoppedAfterDispatch(InterruptedError):
    """All input pairs were sent before Stop. The app's result is still unknown."""


BROWSERS = frozenset(("chrome", "edge", "firefox", "browser"))
NAMES = {
    "browser": "browser", "web browser": "browser", "chrome": "chrome",
    "google chrome": "chrome", "microsoft edge": "edge", "edge": "edge",
    "firefox": "firefox", "mozilla firefox": "firefox", "notes": "notes",
    "calculator": "calculator", "files": "files", "file explorer": "files",
    "settings": "settings", "terminal": "terminal", "blender": "blender",
    "chess": "chess", "camera": "camera", "webcam": "camera",
    "text editor": "editor", "editor": "editor",
}


def _editor_names(platform: str) -> dict[str, str]:
    # The Windows adapter intentionally reserves "editor" for Visual
    # Studio Code. Its dedicated Notepad target is called "notes".
    if platform == "win32":
        return {"notepad": "notes", "note pad": "notes", "windows notepad": "notes",
                "vs code": "editor", "visual studio code": "editor"}
    return {"notepad": "editor", "note pad": "editor"}


NAMES.update(_editor_names(sys.platform))
APPS = frozenset(NAMES.values())
KEYS = {
    "new_tab": ("new tab", "open a new tab", "open new tab", "open another tab",
                "open a tab", "create a new tab", "make a new tab", "open the new tab"),
    "next_tab": ("next tab", "switch to the next tab", "go to the next tab"),
    "previous_tab": ("previous tab", "switch to the previous tab", "go to the previous tab"),
    "close_tab": ("close this tab", "close the tab", "close tab"),
    "reopen_tab": ("reopen tab", "reopen the last tab", "reopen the closed tab", "undo close tab",
                   "reopen last closed tab", "reopen the last closed tab"),
    "reload": ("reload", "refresh", "reload page", "refresh page", "reload the page", "refresh the page",
               "reload this page", "refresh this page", "refresh this tab", "reload this tab"),
    "location": ("focus the address bar", "address bar"),
    "zoom_in": ("zoom in",), "zoom_out": ("zoom out",), "zoom_reset": ("reset zoom",),
    "find": ("open find",), "back": ("go back",), "forward": ("go forward",),
    "new_window": ("new window", "open a new window"),
    "undo": ("undo",), "redo": ("redo",), "select_all": ("select all",),
    "copy": ("copy",), "paste": ("paste",), "save": ("save",),
    **{k: ("press " + k,) for k in ("enter", "escape", "tab", "left", "right", "up",
                                     "down", "space", "delete", "backspace")},
}
BY_WORDS = {s: k for k, forms in KEYS.items() for s in forms}
_WEB_NAMES = {name: app for name, app in NAMES.items() if app in BROWSERS}
# "The browser" can mean the active browser for a relative shortcut. A URL
# or web search instead goes through the OS default handler. Never silently
# treat "default" as "whichever browser happens to be frontmost".
_WEB_NAMES.update({word + " " + name: "browser" for word in ("the", "my")
                   for name in ("browser", "web browser")})
_WEB_DESTINATIONS = {**_WEB_NAMES, "default browser": "browser", "the default browser": "browser",
                     "my default browser": "browser"}
TAB_KEYS = {"reload", "reopen_tab", "new_tab", "next_tab", "previous_tab", "close_tab", "location", "back", "forward"}
SHAPES = ("star", "circle", "arrow", "check", "clear")
LAYOUTS = {
    "left": "Tile the window on the left half",
    "right": "Tile the window on the right half",
    "maximize": "Maximize the window",
    "restore": "Restore the window",
    "center": "Center the window",
    "main_display": "Move the window to the main display",
    "other_display": "Move the window to the other display (requires exactly two displays)",
    "next_display": "Move the window to the next display",
    "previous_display": "Move the window to the previous display",
    "left_display": "Move the window to the display on the left",
    "right_display": "Move the window to the display on the right",
    "above_display": "Move the window to the display above",
    "below_display": "Move the window to the display below",
}
_PLACEMENT_VERBS = {"snap", "move", "put", "place", "tile", "send", "resize"}
_DIRECT_LAYOUT = {"center": "center", "centre": "center", "maximize": "maximize",
                  "maximise": "maximize", "restore": "restore"}
_DISPLAY_NOUNS = {"display", "monitor", "screen"}
_DISPLAY = {"main": "main_display", "primary": "main_display", "next": "next_display",
            "other": "other_display", "previous": "previous_display"}
_DISPLAY_PREFIX = {
    "left": "left_display", "right": "right_display",
    "above": "above_display", "upper": "above_display",
    "below": "below_display", "lower": "below_display",
}
_DISPLAY_SUFFIX = {
    "on the left": "left_display", "to the left": "left_display",
    "on the right": "right_display", "to the right": "right_display",
    "above": "above_display", "below": "below_display",
}
_WINDOW = {"it", "this", "window", "this window", "the window", "current window",
           "active window", "the current window", "the active window"}


@dataclass(frozen=True)
class Action:
    kind: str
    value: str = ""
    target: str = ""
    x: int = 0
    y: int = 0


def phrase(text: str) -> str:
    # Remove a spoken address only at the start. Preserve all user content,
    # including quotes, quantity, negation, conjunctions and qualifications.
    words = text.lower().strip().rstrip(".?!").split()
    for _ in range(8):
        if words and words[0].rstrip(",") in {"hey", "hi", "okay", "cloudy", "please", "just", "um", "uh"}:
            words.pop(0)
        elif len(words) >= 2 and words[0] in {"can", "could", "would", "will"} and words[1] == "you":
            del words[:2]
        else:
            break
    if words and words[-1] in {"please", "thanks"}:
        words.pop()
        if words:
            words[-1] = words[-1].rstrip(",")
    if words[-2:] == ["for", "me"]:
        del words[-2:]
    return " ".join(words)


def _window_action(s: str) -> Action | None:
    """Parse verb, exact foreground recipient and placement as separate fields."""
    verb, _, rest = s.partition(" ")
    if verb not in _DIRECT_LAYOUT and verb not in _PLACEMENT_VERBS:
        return None
    # Longest recipient wins. "Move left" alone could mean the caret or a game.
    words = rest.split()
    for n in range(len(words), 0, -1):
        subject = " ".join(words[:n])
        named = subject.removeprefix("the ").removesuffix(" window")
        if subject in _WINDOW:
            target = ""
        elif named in NAMES and NAMES[named] != "terminal":
            target = NAMES[named]
        else:
            continue
        tail = " ".join(words[n:])
        if verb in _DIRECT_LAYOUT:
            return Action("window", _DIRECT_LAYOUT[verb], target) if not tail else None
        first, _, destination = tail.partition(" ")
        has_preposition = first in {"to", "onto", "on", "in"}
        if has_preposition:
            tail = destination
        tail = tail.removeprefix("the ")
        direction, _, suffix = tail.partition(" ")
        if direction in {"left", "right"} and suffix in {
            "", "half", "side", "half of the screen", "side of the screen",
            "half of the display", "side of the display", "half of the monitor", "side of the monitor",
        }:
            return Action("window", direction, target)
        if direction in _DISPLAY and suffix in _DISPLAY_NOUNS:
            return Action("window", _DISPLAY[direction], target)
        if tail in ("center", "centre", "middle", "center of the screen", "centre of the screen"):
            return Action("window", "center", target)
        # "Move this monitor to the left" names the monitor itself. Require
        # "move this to ..." or an explicit window/app before a relative display.
        if subject == "this" and not has_preposition:
            return None
        if direction in _DISPLAY_PREFIX and suffix in _DISPLAY_NOUNS:
            return Action("window", _DISPLAY_PREFIX[direction], target)
        if direction in _DISPLAY_NOUNS and suffix in _DISPLAY_SUFFIX:
            return Action("window", _DISPLAY_SUFFIX[suffix], target)
        return None
    return None


def _one(s: str) -> Action | None:
    if s in BY_WORDS:
        return Action("key", BY_WORDS[s])
    if placement := _window_action(s):
        return placement
    if s in ("scroll up", "scroll down"):
        return Action("scroll", "4" if s == "scroll up" else "-4")
    if s in ("clear annotations", "clear drawings", "clear the drawing"):
        return Action("draw", "clear")
    if s in ("circle my cursor", "circle my pointer", "circle my mouse pointer",
             "highlight my cursor", "highlight my pointer", "highlight my mouse pointer"):
        # Local only. The model's drawing vocabulary never queries the user's pointer.
        return Action("draw", "pointer")
    if s.startswith("draw "):
        obj = s[5:].removeprefix("a ").removeprefix("an ").removesuffix(" on screen")
        if obj in SHAPES[:-1]:
            return Action("draw", obj)
    for verb in ("open ", "launch ", "start "):
        if s.startswith(verb):
            obj = s[len(verb):].removeprefix("the ").removesuffix(" app")
            if obj in NAMES:
                return Action("launch", NAMES[obj])
    for name, app in _WEB_NAMES.items():
        for rest in (s.removeprefix(f"in {name}, "), s.removeprefix(f"in {name} "),
                     s.removesuffix(f" in {name}")):
            key = BY_WORDS.get(rest)
            if rest != s and key in TAB_KEYS:
                return Action("key", key, app)
    return None


_MAX_LOCAL_STEPS = 8
_DIRECTIONS = {"left", "right", "up", "down"}
_NUMBER_WORDS = {word: index for index, word in enumerate(
    ("one", "two", "three", "four", "five", "six", "seven", "eight"), 1)}


def _navigation(clause: str, after_press: bool) -> tuple[str, int] | None:
    """An explicit count is permission for navigation, never for an arbitrary key."""
    words = clause.split()
    count = 1
    if len(words) > 1 and words[-1] in ("once", "twice", "thrice"):
        count = {"once": 1, "twice": 2, "thrice": 3}[words.pop()]
    elif len(words) > 2 and words[-1] in ("time", "times"):
        unit, number = words.pop(), words.pop()
        count = int(number) if len(number) == 1 and number in "12345678" else _NUMBER_WORDS.get(number, 0)
        if not count or (count == 1) != (unit == "time"):
            return None
    if words in (["zoom", "in"], ["zoom", "out"]):
        return "zoom_" + words[-1], count
    if words[:1] == ["press"]:
        words.pop(0)
    elif not after_press:
        return None
    if words[:1] == ["the"]:
        words.pop(0)
    if words[-1:] == ["key"]:
        words.pop()
    if len(words) == 2 and words[0] in _DIRECTIONS and words[1] == "arrow":
        words.pop()
    if len(words) != 1:
        return None
    key = words[0]
    if key in _DIRECTIONS or key == "tab" or (count == 1 and key in ("enter", "escape")):
        return key, count
    return None


def local_plan(text: str) -> tuple[Action, ...] | None:
    """Allow a chain only when the full utterance is understood locally."""
    if not text.strip() or len(text) > 512 or len(text.strip().splitlines()) > 1:
        return None
    normalized = phrase(text)
    if normalized in {"stop", "cancel", "stop everything", "cancel task"}:
        return (Action("stop"),)
    if normalized.startswith("type ") and text.lower().startswith("type ") and "\n" not in text:
        return (Action("type", text[5:]),) if text[5:].strip() else None
    if normalized.startswith(("in ", "open ", "launch ", "go to ", "visit ", "search ")):
        link = web_request(text, _WEB_DESTINATIONS)
        if link:
            return (Action("web", *link),)
    clauses = normalized.replace(", and then ", " then ").replace(" and then ", " then ")
    clauses = clauses.replace(", then ", " then ").replace(" and ", " then ").split(" then ")
    if len(clauses) > _MAX_LOCAL_STEPS:
        return None
    result = []
    after_press = False
    for clause in clauses:
        # Expand into normal actions so every key uses the same cancellation,
        # focus, pacing and accounting path as an explicitly spelled-out chain.
        if navigation := _navigation(clause, after_press):
            key, count = navigation
            if len(result) + count > _MAX_LOCAL_STEPS:
                return None
            result.extend([Action("key", key)] * count)
            after_press = key in _DIRECTIONS or key == "tab"
            continue
        after_press = False
        step = _one(clause.strip())
        if step is None or len(result) == _MAX_LOCAL_STEPS:
            return None
        result.append(step)
    if any(x == Action("launch", "terminal") for x in result) and len(result) > 1:
        return None
    return tuple(result)


def request_shape(text: str) -> str:
    if not text.strip() or len(text) > 4096 or "\0" in text:
        raise ValueError("Use a request of 1 to 4096 characters.")
    if local_plan(text):
        return "native"
    return "planner"


def _unique(pairs):
    result = {}
    for k, v in pairs:
        if k in result:
            raise ValueError("Duplicate planner field")
        result[k] = v
    return result


def decode_action(reply: str, visual: bool) -> Action:
    """One typed action. A model can never supply a program path or key chord."""
    if not isinstance(reply, str) or len(reply) > 8192:
        raise ValueError("Invalid planner reply")
    try:
        obj = json.loads(reply, object_pairs_hook=_unique)
    except (ValueError, RecursionError):
        raise ValueError("Expected one JSON action") from None
    if not isinstance(obj, dict):
        raise ValueError("Expected one action")
    if set(obj) == {"action", "x", "y"} and obj["action"] == "click" and visual:
        if all(type(obj[k]) is int and 0 <= obj[k] <= 1000 for k in ("x", "y")):
            return Action("click", x=obj["x"], y=obj["y"])
    if set(obj) == {"action", "value"} and all(isinstance(v, str) for v in obj.values()):
        kind, value = obj["action"], obj["value"]
        if kind == "launch" and value in APPS - {"terminal"}:
            return Action(kind, value)
        if kind == "key" and value in KEYS and value not in {"paste", "copy", "delete", "backspace", "close_tab", "reload", "reopen_tab"}:
            return Action(kind, value)
        if kind == "scroll" and value in {"1", "-1", "4", "-4"}:
            return Action(kind, value)
        if kind == "window" and value in LAYOUTS:
            return Action(kind, value)
        if kind == "draw" and value in SHAPES:
            return Action(kind, value)
        if kind in ("done", "ask", "type") and value.isprintable() and 0 < len(value.strip()) <= 512 and len(value) <= 512:
            return Action(kind, value)
    raise ValueError("Unsupported or incomplete action")
