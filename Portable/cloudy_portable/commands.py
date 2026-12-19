"""Exact, whole-request local commands and the shared planner protocol."""
from __future__ import annotations

import json
from dataclasses import dataclass

BROWSERS = frozenset(("chrome", "edge", "firefox", "browser"))
NAMES = {
    "browser": "browser", "web browser": "browser", "chrome": "chrome",
    "google chrome": "chrome", "microsoft edge": "edge", "edge": "edge",
    "firefox": "firefox", "mozilla firefox": "firefox", "notes": "notes",
    "calculator": "calculator", "files": "files", "file explorer": "files",
    "settings": "settings", "terminal": "terminal", "blender": "blender",
    "chess": "chess", "camera": "camera", "webcam": "camera",
    "text editor": "editor", "editor": "editor", "notepad": "editor",
}
APPS = frozenset(NAMES.values())
KEYS = {
    "new_tab": ("new tab", "open a new tab", "open new tab", "open another tab",
                "open a tab", "create a new tab", "make a new tab", "open the new tab"),
    "next_tab": ("next tab", "switch to the next tab", "go to the next tab"),
    "previous_tab": ("previous tab", "switch to the previous tab", "go to the previous tab"),
    "close_tab": ("close this tab", "close the tab", "close tab"),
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
TAB_KEYS = {"new_tab", "next_tab", "previous_tab", "close_tab", "location", "back", "forward"}
SHAPES = ("star", "circle", "arrow", "check", "clear")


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


def _one(s: str) -> Action | None:
    if s in BY_WORDS:
        return Action("key", BY_WORDS[s])
    if s in ("scroll up", "scroll down"):
        return Action("scroll", "4" if s == "scroll up" else "-4")
    if s in ("clear annotations", "clear drawings", "clear the drawing"):
        return Action("draw", "clear")
    if s.startswith("draw "):
        obj = s[5:].removeprefix("a ").removeprefix("an ").removesuffix(" on screen")
        if obj in SHAPES[:-1]:
            return Action("draw", obj)
    for verb in ("open ", "launch ", "start "):
        if s.startswith(verb):
            obj = s[len(verb):].removeprefix("the ").removesuffix(" app")
            if obj in NAMES:
                return Action("launch", NAMES[obj])
    for name, app in NAMES.items():
        if app not in BROWSERS:
            continue
        for rest in (s.removeprefix(f"in {name}, "), s.removeprefix(f"in {name} "),
                     s.removesuffix(f" in {name}")):
            key = BY_WORDS.get(rest)
            if rest != s and key in TAB_KEYS:
                return Action("key", key, app)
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
    clauses = normalized.replace(", and then ", " then ").replace(" and then ", " then ")
    clauses = clauses.replace(", then ", " then ").replace(" and ", " then ").split(" then ")
    if len(clauses) > 8:
        return None
    result = []
    for clause in clauses:
        step = _one(clause.strip())
        if step is None:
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
        if kind == "key" and value in KEYS and value not in {"paste", "copy", "delete", "backspace", "close_tab"}:
            return Action(kind, value)
        if kind == "scroll" and value in {"1", "-1", "4", "-4"}:
            return Action(kind, value)
        if kind == "draw" and value in SHAPES:
            return Action(kind, value)
        if kind in ("done", "ask", "type") and value.isprintable() and 0 < len(value.strip()) <= 512 and len(value) <= 512:
            return Action(kind, value)
    raise ValueError("Unsupported or incomplete action")
