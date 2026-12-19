"""A single dispatcher for spoken and typed requests. No ambient desktop reads."""
from __future__ import annotations

import io
from collections import deque
import threading
import time
from dataclasses import dataclass
from typing import Callable

from .planners import PlannerReplyError, PlannerSetupError
from .commands import APPS, BROWSERS, LAYOUTS, TAB_KEYS, Action, decode_action, local_plan, request_shape


class Stopped(RuntimeError):
    pass


class Changed(RuntimeError):
    pass


@dataclass(frozen=True)
class Result:
    outcome: str
    actions: int
    calls: int
    captures: int
    text: str


@dataclass(frozen=True)
class Surface:
    app: str
    identity: tuple
    rect: tuple[int, int, int, int]

    @classmethod
    def read(cls, desktop):
        app = desktop.active()
        if app not in APPS - {"terminal"}:
            raise Changed("Select a supported app first.")
        pinned = desktop.identity()
        rect = desktop.bounds()
        if (len(rect) != 4 or any(type(n) is not int for n in rect)
                or not 1 <= rect[2] <= 16384 or not 1 <= rect[3] <= 16384
                or rect[2] * rect[3] > 40_000_000):
            raise Changed("The window is unavailable.")
        result = cls(app, pinned, rect)
        result.validate(desktop)
        return result

    def validate(self, desktop):
        if (desktop.active() != self.app or desktop.bounds() != self.rect
                or desktop.identity() != self.identity):
            raise Changed("Focus or window changed. Ask again when ready.")

    def point(self, action):
        x, y, width, height = self.rect
        return x + round(action.x * (width - 1) / 1000), y + round(action.y * (height - 1) / 1000)


def capture(surface: Surface) -> bytes:
    """Capture visible pixels, including occluding windows. No screenshots on disk."""
    from PIL import ImageGrab
    import sys
    x, y, width, height = surface.rect
    args = {"all_screens": True} if sys.platform == "win32" else {"xdisplay": ""}
    frame = ImageGrab.grab(bbox=(x, y, x + width, y + height), **args)
    try:
        if frame.size != (width, height):
            raise Changed("Capture coordinates changed.")
        frame.thumbnail((1024, 1024))
        output = io.BytesIO()
        frame.convert("RGB").save(output, "JPEG", quality=82)
        return output.getvalue()
    finally:
        frame.close()


def portal_frame():
    from .wayland import capture_window
    from PIL import Image
    with Image.open(io.BytesIO(capture_window())) as frame:
        frame.thumbnail((1024, 1024))
        output = io.BytesIO()
        frame.convert("RGB").save(output, "JPEG", quality=82)
        return output.getvalue()


class Engine:
    def __init__(self, desktop, *, planner=None, visual=False, guide=False, grab=capture,
                 draw: Callable | None = None, status=lambda status: None,
                 max_steps=24, seconds=180, settle=0.16):
        if not 1 <= max_steps <= 100 or not 1 <= seconds <= 600:
            raise ValueError("Task limit out of range")
        self.desktop, self.planner = desktop, planner
        self.visual, self.guide = visual, guide
        self.grab, self.draw, self.status = grab, draw, status
        self.max_steps, self.seconds, self.settle = max_steps, seconds, settle

    def run(self, goal: str, stop: threading.Event | None = None) -> Result:
        cancel = stop or threading.Event()
        deadline = time.monotonic() + self.seconds
        steps = calls = captures = 0
        history = []
        expected = ""

        def result(outcome, text):
            return Result(outcome, steps, calls, captures, text)

        def check(delay=0.0):
            if cancel.wait(delay) or time.monotonic() >= deadline:
                raise Stopped("Stopped before the next action.")

        def propose(app, image):
            nonlocal calls
            check()
            # A planner may retry a rejected *format* before returning a
            # proposal. Count those attempts even on failure, but never replay
            # an action or spend another step for them.
            prior = getattr(self.planner, "retry_count", 0)
            calls += 1
            instruction = goal
            if self.guide:
                instruction = ("Guide only. Suggest the next step or explain what is visible. "
                               "No actions have been taken. Do not claim completion. Request: " + goal)
            try:
                reply = self.planner.next(instruction, app, tuple(history), image, cancel)
            finally:
                after = getattr(self.planner, "retry_count", 0)
                if type(after) is int and type(prior) is int:
                    calls += max(0, after - prior)
            check()
            return reply

        def guide_result(hint):
            if hint.kind == "done":
                # A planner's description isn't evidence of a completed task.
                return result("guide", "Guide only. No actions were sent.\n" + hint.value)
            return result("guide", hint.value if hint.kind == "ask" else describe(hint))

        def launch(app):
            check()
            self.desktop.launch(app)
            # A successful process start is only a request. Wait for real
            # foreground evidence before sending a subsequent shortcut.
            until = time.monotonic() + 4
            while time.monotonic() < until:
                check()
                current = self.desktop.active()
                if current == app or (app == "browser" and current in BROWSERS):
                    return current
                check(.06)
            raise Changed("Launch requested. The app didn’t take focus.")

        def new_window_token(app, old):
            # Sending the shortcut doesn't prove a new document opened. A
            # focused child changing inside the old window does not count.
            until = time.monotonic() + 1.2
            while time.monotonic() < until:
                check()
                current = self.desktop.active()
                if current and current != app:
                    break
                if current == app:
                    token = self.desktop.identity()
                    if token and old and token[:2] != old[:2]:
                        return app, token[:2]
                check(.04)
            raise Changed("Couldn’t confirm a new window. Check the active document.")

        def perform(action, surface=None):
            nonlocal expected
            check()
            if action.kind == "launch":
                expected = launch(action.value)
                return
            if action.kind == "draw":
                if self.draw is None:
                    raise RuntimeError("Open Cloudy’s window to draw.")
                self.draw(action.value)
                return
            if surface:
                surface.validate(self.desktop)
            current = self.desktop.active()
            if expected and current != expected:
                raise Changed("The previous app lost focus.")
            if action.kind == "key" and action.value == "new_tab":
                if current not in BROWSERS or (action.target and action.target != current):
                    current = launch(action.target or "browser")
            if (current not in APPS - {"terminal"} or (action.target and current != action.target
                    and not (action.target == "browser" and current in BROWSERS))):
                raise Changed("Select the target app first.")
            expected = current
            check()
            if action.kind == "key":
                if action.value in TAB_KEYS and current not in BROWSERS:
                    raise Changed("Select the requested browser first.")
                self.desktop.shortcut(action.value, expected=current)
            elif action.kind == "window":
                try:
                    self.desktop.arrange(action.value, expected=current)
                except (OSError, RuntimeError, ValueError) as err:
                    raise Changed("Couldn’t verify the placement. Check the active window and displays.") from err
            elif action.kind == "scroll":
                self.desktop.scroll(int(action.value), expected=current)
            elif action.kind == "type":
                if current not in {"editor", "notes"}:
                    raise Changed("Select a supported text editor first.")
                self.desktop.type_text(action.value, expected=current)
            elif action.kind == "click" and surface and self.visual:
                self.desktop.click(*surface.point(action), expected=current)
            else:
                raise ValueError("Unsupported command")

        try:
            route = request_shape(goal)
            check()
            if route == "native":
                actions = local_plan(goal)
                if actions[0].kind == "stop":
                    return result("stopped", "Stopped.")
                if self.guide:
                    return result("guide", " → ".join(describe(a) for a in actions))
                if len(actions) == 1 and actions[0].kind == "web":
                    # Only the final user request can create a web action.
                    # Hand one validated URL to the requested browser. Do not
                    # type into an arbitrary field or claim that a page loaded.
                    self.status("Opening in browser")
                    check()
                    try:
                        self.desktop.open_web(actions[0].value, browser=actions[0].target)
                    except (OSError, RuntimeError, ValueError):
                        return result("failed", "Couldn’t open the requested link. Check the selected browser.")
                    steps += 1
                    return result("sent", "Request sent to the browser.")
                if (any(a.kind != "draw" for a in actions)
                        and getattr(self.desktop, "launch_only", lambda: False)() is True):
                    if len(actions) != 1 or actions[0].kind != "launch":
                        return result("changed", "Wayland accepts a single app launch. Choose Guide for other requests.")
                    check()
                    self.desktop.launch(actions[0].value)
                    steps += 1
                    return result("sent", "Launch request sent. Wayland does not report focus.")
                self.status("On this computer")
                for action in actions:
                    if steps >= self.max_steps:
                        return result("limit", "Step limit reached.")
                    follow = steps + 1 < len(actions)
                    opening = follow and action.kind == "key" and action.value == "new_window"
                    original = self.desktop.identity() if opening else None
                    perform(action)
                    steps += 1
                    if follow:
                        check(self.settle)
                        if opening:
                            new_window_token(expected, original)
                return result("sent", "Local action sent." if steps == 1 else f"{steps} local actions sent.")
            if not self.planner:
                return result("ask", "Choose a planner for this request. Nothing was shared.")
            portal = getattr(self.desktop, "launch_only", lambda: False)() is True
            if portal and not self.guide:
                return result("changed", "On Wayland select Guide or ask to open one app.")
            prepare = getattr(self.planner, "prepare", None)
            initial_surface = initial_text = None
            if prepare:
                # A CLI handshake can take seconds. Pin the requested window
                # without reading pixels, then recheck before the first frame.
                if self.visual and not portal:
                    initial_surface = Surface.read(self.desktop)
                elif not portal:
                    front = self.desktop.active()
                    initial_text = (front, self.desktop.identity() if front else None)
                self.status("Checking planner setup")
                prepare(cancel)
                check()
            if portal:
                image = None
                if self.visual:
                    self.status("Choose one window to share with the planner")
                    image = portal_frame()
                    captures += 1
                return guide_result(decode_action(propose("", image), bool(image)))
            previous = None
            prior_scroll = None
            # Remember only a short, in-memory observation history for this run.
            recent = deque(maxlen=4)
            pinned_window = None
            while steps < self.max_steps:
                check()
                self.status("Checking the active window" if self.visual else "Planning with text")
                if initial_surface:
                    surface, initial_surface = initial_surface, None
                    surface.validate(self.desktop)
                else:
                    surface = Surface.read(self.desktop) if self.visual else None
                app = surface.app if surface else self.desktop.active()
                if expected and app != expected:
                    raise Changed("The foreground application changed.")
                token = surface.identity if surface else self.desktop.identity() if app else None
                if initial_text is not None:
                    if initial_text != (app, token):
                        raise Changed("The active window changed during setup. Ask again when ready.")
                    initial_text = None
                # The first pair is HWND/PID on Windows and app/XID on X11.
                # A new child control within the same window may take focus.
                window = (app, token[:2]) if token else None
                if pinned_window and pinned_window != window:
                    raise Changed("The active window changed. Switch back and ask again.")
                image = None
                if surface:
                    check()
                    image = self.grab(surface)
                    captures += 1
                    surface.validate(self.desktop)
                    if not isinstance(image, bytes) or not image:
                        raise ValueError("The screenshot was unavailable.")
                    if prior_scroll is not None:
                        frame, prior_scroll = prior_scroll, None
                        # Reuse the next planned observation, checking one more
                        # time locally only if the app has yet to repaint.
                        if image == frame:
                            check(0.14)
                            surface.validate(self.desktop)
                            image = self.grab(surface)
                            captures += 1
                            surface.validate(self.desktop)
                            check()
                            if not isinstance(image, bytes) or not image or image == frame:
                                raise Changed("No visible change after scrolling. Check the page or scroll area.")
                reply = propose(app, image)
                if surface:
                    surface.validate(self.desktop)
                action = decode_action(reply, bool(image))
                if self.guide:
                    return guide_result(action)
                if action.kind in ("done", "ask"):
                    return result("answer" if action.kind == "done" else "ask", action.value)
                # A second scroll is useful only after observing fresh pixels.
                if action == previous and not (surface and action.kind == "scroll"):
                    return result("ask", "The planner repeated its last step. Check the app before continuing.")
                if surface and (action, window, image) in recent:
                    return result("ask", "The same step came back on an unchanged screen. Check the app.")
                if not surface and action.kind not in ("launch", "draw"):
                    if not token or app != self.desktop.active() or token != self.desktop.identity():
                        raise Changed("Switch back to the original window.")
                    expected = app
                if not surface and action.kind == "key" and action.value == "enter":
                    raise Changed("Confirm the change yourself in the app.")
                self.status("Working")
                perform(action, surface)
                steps += 1
                retarget = action.kind == "launch" or (action.kind == "key" and expected != app)
                pinned_window = None if retarget else window
                if surface:
                    recent.append((action, window, image))
                    if action.kind == "scroll":
                        prior_scroll = image
                previous = action
                history.append(describe(action))
                check(self.settle)
                if action.kind == "key" and action.value == "new_window":
                    pinned_window = new_window_token(app, token)
            return result("limit", "Step limit reached.")
        except Stopped:
            return result("stopped", "Task stopped.")
        except Changed as exc:
            return result("changed", str(exc))
        except (PlannerSetupError, PlannerReplyError) as exc:
            if cancel.is_set():
                return result("stopped", "Task stopped.")
            return result("failed", str(exc))
        except (RuntimeError, ValueError, OSError, ImportError, TimeoutError) as exc:
            if cancel.is_set():
                return result("stopped", "Task stopped.")
            # Adapter or network exception text can contain user data.
            if isinstance(exc, ImportError):
                return result("failed", "Install the optional dependency for this feature.")
            return result("failed", "Couldn’t complete this step. Check setup and the foreground app.")


def describe(a: Action) -> str:
    if a.kind == "web":
        from urllib.parse import urlsplit
        browser = {"chrome": "Chrome", "edge": "Edge", "firefox": "Firefox"}.get(a.target, "your default browser")
        return f"Open {urlsplit(a.value).hostname} in {browser}"
    if a.kind == "window":
        label = LAYOUTS[a.value]
        return label.replace("the window", f"the {a.target} window") if a.target else label
    if a.kind == "click":
        return f"Click at {a.x/10:g}% from the left, {a.y/10:g}% from the top"
    if a.kind == "type":
        return "Type the requested text in the editor"
    if a.kind == "scroll":
        return "Scroll " + ("up" if int(a.value) > 0 else "down")
    return {"launch": "Open ", "key": "Use ", "draw": "Draw "}.get(a.kind, "") + a.value.replace("_", " ") + (
        f" in {a.target}" if a.target else "")
