"""A single dispatcher for spoken and typed requests. No ambient desktop reads."""
from __future__ import annotations

import io
from collections import deque
import threading
import time
from dataclasses import dataclass
from typing import Callable

from .scroll_feedback import verify_scroll
from .planners import EmptyPlan, PlannerReplyError, PlannerSetupError
from .commands import (APPS, BROWSERS, LAYOUTS, TAB_KEYS, Action, StoppedAfterDispatch,
                       decode_action, local_plan, request_shape)


@dataclass(frozen=True)
class RequestBudget:
    """A single stop signal and deadline across setup, capture, retries and execution."""
    event: threading.Event
    deadline: float

    def is_set(self) -> bool:
        return self.event.is_set() or time.monotonic() >= self.deadline

    def set(self):
        self.event.set()

    def wait(self, timeout=None) -> bool:
        left = max(0, self.deadline - time.monotonic())
        interval = left if timeout is None else min(left, max(0, timeout))
        return self.event.wait(interval) or time.monotonic() >= self.deadline


class Stopped(RuntimeError):
    pass


class Changed(RuntimeError):
    pass


class Unverified(RuntimeError):
    """An input was sent, but dependent work cannot rely on its effect."""


EDIT_WARNING = "Some text may have been entered. Check the editor before retrying."


def _matches_recipient(current: str, requested: str) -> bool:
    """Only the generic browser request can match a different app slug."""
    return current == requested or (requested == "browser" and current in BROWSERS)


@dataclass(frozen=True)
class Result:
    outcome: str
    actions: int
    calls: int
    captures: int
    text: str
    typing_started: bool = False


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


_PORTAL_HINTS = {
    "portal-cancelled-or-denied": "Window sharing was cancelled or denied. Nothing was shared.",
    "single-window-required": "Choose one window in the picker to use Guide.",
    "portal-timeout": "The window picker timed out. Try Guide again.",
    "portal-session-closed": "Window sharing ended before Guide received a frame.",
    "portal-stream-unavailable": "The window stream stopped. Check PipeWire and try again.",
    "portal-frame-unavailable": "The selected window did not provide a complete frame.",
    "portal-dependencies-unavailable": "Install the Wayland portal and PipeWire packages in the Linux guide.",
    "portal-helper-unavailable": "Run Cloudy from its Python source folder to use the window picker.",
    "portal-unavailable": "This desktop does not offer a compatible window picker.",
}


def portal_frame(cancel):
    from .wayland import capture_window
    from PIL import Image
    with Image.open(io.BytesIO(capture_window(cancel))) as frame:
        frame.thumbnail((1024, 1024))
        output = io.BytesIO()
        frame.convert("RGB").save(output, "JPEG", quality=82)
        return output.getvalue()


class Engine:
    def __init__(self, desktop, *, planner=None, visual=False, guide=False, grab=capture,
                 draw: Callable | None = None, status=lambda status: None,
                 max_steps=24, seconds=180, settle=0.16,
                 guide_point: Callable[[Surface, tuple[int, int]], None] | None = None):
        if not 1 <= max_steps <= 100 or not 1 <= seconds <= 600:
            raise ValueError("Task limit out of range")
        self.desktop, self.planner = desktop, planner
        self.visual, self.guide = visual, guide
        self.grab, self.draw, self.status = grab, draw, status
        self.guide_point = guide_point
        self.max_steps, self.seconds, self.settle = max_steps, seconds, settle

    def run(self, goal: str, stop: threading.Event | None = None) -> Result:
        cancel = RequestBudget(stop or threading.Event(), time.monotonic() + self.seconds)
        steps = calls = captures = 0
        looked_again = False
        tab_change = False
        typing_started = False
        history = []
        expected = None  # An observed "" means no supported app was active.
        pinned_window = None

        def result(outcome, text):
            if outcome == "stopped" and not cancel.event.is_set() and cancel.is_set():
                outcome = "timeout"
                text = ("Time limit reached. Check the last change before continuing." if steps else
                        "Time limit reached before an action finished. Check the app before retrying.")
            if typing_started and outcome in ("stopped", "timeout", "failed", "changed"):
                text = EDIT_WARNING
            return Result(outcome, steps, calls, captures, text, typing_started)

        def check(delay=0.0):
            if cancel.wait(delay):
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
                point = ("If asked where to click, suggest one visible target using a click action. "
                         if image and app and self.guide_point else "")
                instruction = ("Guide only. Suggest the next step or explain what is visible. "
                               "No actions have been taken. Do not claim completion. " + point + "Request: " + goal)
            try:
                reply = self.planner.next(instruction, app, tuple(history), image, cancel)
            finally:
                after = getattr(self.planner, "retry_count", 0)
                if type(after) is int and type(prior) is int:
                    calls += max(0, after - prior)
            check()
            return reply

        def guide_result(hint, surface=None):
            if hint.kind == "ask":
                return result("ask", hint.value)
            if hint.kind == "done":
                # A planner's description isn't evidence of a completed task.
                return result("answer", "Guide only. No actions were sent.\n" + hint.value)
            # A portal frame has no trustworthy global origin. Never project it
            # onto a desktop or send an input event in Guide.
            if hint.kind == "click" and surface is not None and self.guide_point:
                check()
                self.guide_point(surface, surface.point(hint))
            return result("guide", describe(hint))

        def read_identity():
            try:
                token = self.desktop.identity()
            except (AttributeError, RuntimeError, OSError, ValueError):
                check()
                raise Changed("Couldn’t verify the active window.") from None
            check()
            if not isinstance(token, tuple) or len(token) < 2:
                raise Changed("Couldn’t verify the active window.")
            return token

        def read_window(app):
            # Child focus may legitimately move between completed actions.
            return app, read_identity()[:2]

        def launch(app):
            nonlocal pinned_window
            check()
            self.desktop.launch(app)
            # A successful process start is only a request. Wait for real
            # foreground evidence before sending a subsequent shortcut.
            until = time.monotonic() + 4
            while time.monotonic() < until:
                check()
                current = self.desktop.active()
                if _matches_recipient(current, app):
                    if track_window:
                        # Bind the confirmed launch before the settling wait.
                        pinned_window = read_window(current)
                    return current
                check(.06)
            raise Changed("Launch requested. The app didn’t take focus.")

        def window_inventory(pinned, *, existing=None):
            # Inventory handles only. Eligibility still comes from the normal
            # foreground checks, including app ownership and keyboard focus.
            app, (first, second) = pinned
            handle = second if first == app else first  # X11 app/XID or Windows HWND/PID
            check()
            try:
                handles = self.desktop.window_inventory()
            except (AttributeError, RuntimeError, OSError, ValueError):
                check()
                raise Changed("Couldn’t verify the open windows. Check the active document.") from None
            check()
            if (type(handle) is not int or handle <= 0 or not isinstance(handles, frozenset) or handle not in handles
                    or self.desktop.active() != app or read_window(app) != pinned):
                raise Changed("Couldn’t confirm the active window. Check the active document.")
            if existing is not None and handle in existing:
                raise Changed("An existing window became active. Check the active document.")
            return handles

        def new_window_token(app, old, existing):
            # Sending the shortcut doesn't prove a new document opened. A
            # focused child changing inside the old window does not count.
            until = time.monotonic() + 1.2
            while time.monotonic() < until:
                check()
                current = self.desktop.active()
                if current and current != app:
                    break
                if current == app:
                    window = read_window(app)
                    if window != old:
                        window_inventory(window, existing=existing)
                        return window
                check(.04)
            raise Changed("Couldn’t confirm a new window. Check the active document.")

        def post(action, surface, observed):
            nonlocal expected, pinned_window, tab_change, typing_started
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
            if expected is not None and current != expected:
                raise Changed("The previous app lost focus.")
            if action.kind == "key" and action.value == "new_tab":
                browser = "browser" if action.target == "" else action.target
                if not isinstance(browser, str) or browser not in BROWSERS:
                    raise Changed("Select the requested browser first.")
                if not _matches_recipient(current, browser):
                    current = launch(browser)
                    observed = None
            if (current not in APPS - {"terminal"}
                    or (action.target and not _matches_recipient(current, action.target))):
                raise Changed("Select the target app first.")
            # Even a standalone new window needs a baseline for verification.
            # Other first steps still support adapters without identity.
            opening = action.kind == "key" and action.value == "new_window"
            pinned_input = getattr(self.desktop, "supports_pinned_input", False) is True
            options = {}
            if pinned_input or opening or (track_window and (expected or hasattr(self.desktop, "identity"))):
                live = read_identity()
                if observed is not None and live != observed:
                    raise Changed("The focused control changed. Check the active window.")
                window = current, live[:2]
                if pinned_window is not None and window != pinned_window:
                    raise Changed("The active window changed. Switch back and ask again.")
                pinned_window = window
                if pinned_input:
                    # Validate the same child again inside the native dispatch lock.
                    options.update(identity=live, cancel=cancel)
                    if (surface and action.kind in ("click", "scroll")
                            and getattr(self.desktop, "supports_pinned_bounds", False) is True):
                        # The absolute point may still be inside a shifted window.
                        # Pin the captured rectangle as well as its identity.
                        options["expected_bounds"] = surface.rect
            expected = current
            check()
            if action.kind == "key":
                if action.value in TAB_KEYS and current not in BROWSERS:
                    raise Changed("Select the requested browser first.")
                if action.value == "close_tab" and tab_change:
                    # Child focus and top-level identity cannot distinguish
                    # the tab we requested from the original one.
                    raise Unverified("I couldn’t verify the tab change, so I left the tab open.")
                existing = window_inventory(pinned_window) if opening else None
                check()
                self.desktop.shortcut(action.value, expected=current, **options)
                if action.value in {"next_tab", "previous_tab", "new_tab", "reopen_tab", "close_tab"}:
                    tab_change = True
                return existing
            elif action.kind == "window":
                try:
                    self.desktop.arrange(action.value, expected=current, **options)
                except StoppedAfterDispatch:
                    raise
                except (OSError, RuntimeError, ValueError) as err:
                    check()
                    raise Changed("Couldn’t verify the placement. Check the active window and displays.") from err
            elif action.kind == "scroll":
                self.desktop.scroll(int(action.value), expected=current, **options)
            elif action.kind == "type":
                if current not in {"editor", "notes"}:
                    raise Changed("Select a supported text editor first.")
                typing_started = True
                if getattr(self.desktop, "supports_typing_cancel", False) is True:
                    options["cancel"] = cancel
                self.desktop.type_text(action.value, expected=current, **options)
            elif action.kind == "click" and surface and self.visual:
                self.desktop.click(*surface.point(action), expected=current, **options)
            else:
                raise ValueError("Unsupported command")

        def perform(action, surface=None, observed=None):
            nonlocal steps, pinned_window
            try:
                existing = post(action, surface, observed)
            except StoppedAfterDispatch:
                steps += 1
                raise Stopped("Stopped after dispatch.") from None
            steps += 1
            check()
            # Verify before the settling delay, for both native and planned
            # shortcuts. Count the post even if the handoff cannot be proven.
            if existing is not None:
                pinned_window = new_window_token(expected, pinned_window, existing)

        try:
            route = request_shape(goal)
            track_window = route == "planner"
            check()
            if route == "native":
                actions = local_plan(goal)
                track_window = len(actions) > 1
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
                    check()
                    return result("sent", "Request sent to the browser.")
                first_desktop = next((a for a in actions if a.kind != "draw"), None)
                if (first_desktop is not None
                        and getattr(self.desktop, "launch_only", lambda: False)() is True):
                    if len(actions) != 1 or actions[0].kind != "launch":
                        return result("changed", "Wayland accepts a single app launch. Choose Guide for other requests.")
                    check()
                    self.desktop.launch(actions[0].value)
                    steps += 1
                    check()
                    return result("sent", "Launch request sent. Wayland does not report focus.")
                # Painting can block. Keep the original focused control until
                # the first input, unless a launch will choose its own window.
                before_draw = None
                if actions[0].kind == "draw" and first_desktop and first_desktop.kind != "launch":
                    expected = self.desktop.active()
                    opens_browser = (first_desktop.kind == "key" and first_desktop.value == "new_tab"
                                     and not _matches_recipient(expected, first_desktop.target or "browser"))
                    if not opens_browser:
                        if expected not in APPS - {"terminal"}:
                            raise Changed("Select the target app first.")
                        before_draw = read_identity()
                self.status("On this computer")
                for action in actions:
                    if steps >= self.max_steps:
                        return result("limit", "Step limit reached.")
                    follow = steps + 1 < len(actions)
                    perform(action, observed=before_draw)
                    if action.kind != "draw":
                        before_draw = None  # Tab may legitimately move focus.
                    if follow:
                        check(self.settle)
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
                    check()
                    try:
                        image = portal_frame(cancel)
                    except (RuntimeError, ValueError, OSError) as problem:
                        check()
                        hint = _PORTAL_HINTS.get(str(problem), "Guide could not read the selected window.")
                        return result("failed", hint)
                    captures += 1
                check()
                return guide_result(decode_action(propose("", image), bool(image)))
            previous = previous_point = None
            prior_scroll = None
            # Remember only a short, in-memory observation history for this run.
            recent = deque(maxlen=4)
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
                pinned_window = window
                image = None
                if surface:
                    check()
                    image = self.grab(surface)
                    captures += 1
                    surface.validate(self.desktop)
                    if not isinstance(image, bytes) or not image:
                        raise ValueError("The screenshot was unavailable.")
                    if prior_scroll is not None:
                        frame, rect, amount = prior_scroll
                        prior_scroll = None
                        if rect != surface.rect:
                            raise Changed("Window moved or resized after scrolling. Check the page.")
                        # Reuse the next planned observation. One late local
                        # read is allowed. Never repeat the wheel event or
                        # send failed observations to the planner.
                        if not verify_scroll(frame, image, amount):
                            check(0.14)
                            surface.validate(self.desktop)
                            image = self.grab(surface)
                            captures += 1
                            surface.validate(self.desktop)
                            check()
                            if not verify_scroll(frame, image, amount):
                                raise Changed("Couldn’t verify the scroll. Check the page or scroll area.")
                try:
                    reply = propose(app, image)
                except EmptyPlan:
                    # A page may still be settling after an action. Reobserve
                    # once per task. Never replay a command or treat silence as done.
                    if not surface or previous is None or looked_again or self.guide:
                        raise
                    check()
                    surface.validate(self.desktop)
                    looked_again = True
                    self.status("Checking the window again")
                    check(self.settle)
                    continue
                if surface:
                    surface.validate(self.desktop)
                action = decode_action(reply, bool(image))
                if self.guide:
                    return guide_result(action, surface)
                if action.kind == "ask":
                    return result("ask", action.value)
                # Different normalized coordinates can land on the same pixel.
                # Keep the raw action check too, including across window moves.
                point = surface.point(action) if surface and action.kind == "click" else None
                same_pixel = point is not None and point == previous_point
                if same_pixel or (action == previous and not (surface and action.kind == "scroll")):
                    return result("ask", "The planner repeated its last step. Check the app before continuing.")
                # An intervening key must not erase a missing acknowledgement.
                # In particular Undo might revert the user's previous edit.
                if previous is not None:
                    unchanged = bool(recent) and recent[-1][2] == image
                    if previous.kind == "type" and (not surface or unchanged):
                        raise Unverified("Typing sent. Check the editor before continuing.")
                    if previous.kind == "scroll" and not surface:
                        raise Unverified("Scroll sent. I couldn’t verify movement without a view of the page.")
                    if previous.kind == "click" and unchanged and action.kind == "done":
                        raise Unverified("Click sent. The window still looks the same. Check the result.")
                if action.kind == "done":
                    return result("answer", action.value)
                if surface and any(
                    old_window == window and (old == action or (point is not None and point == old_point))
                    and old_image == image for old, old_window, old_image, old_point in recent
                ):
                    return result("ask", "The same step came back on an unchanged screen. Check the app.")
                if not surface and action.kind not in ("launch", "draw"):
                    if not token or app != self.desktop.active() or token != self.desktop.identity():
                        raise Changed("Switch back to the original window.")
                    expected = app
                # A screenshot alone does not identify which field will
                # accept Return. Direct keyboard requests are handled locally.
                if (action.kind == "key" and action.value == "enter" and
                        (not surface or app not in {"editor", "notes"})):
                    raise Changed("Confirm the change yourself in the app.")
                self.status("Working")
                perform(action, surface, token)
                if surface:
                    recent.append((action, window, image, point))
                    if action.kind == "scroll":
                        prior_scroll = image, surface.rect, int(action.value)
                previous, previous_point = action, point
                history.append(describe(action))
                check(self.settle)
            return result("limit", "Step limit reached.")
        except Stopped:
            return result("stopped", "Task stopped.")
        except Unverified as exc:
            return result("unverified", str(exc))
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
        finally:
            # Launch hints are scoped to this request, even on cancellation
            # or when the worker handles another command immediately.
            if not self.guide and (end_request := getattr(self.desktop, "end_request", None)) is not None:
                end_request()


def describe(a: Action) -> str:
    if a.kind == "draw" and a.value == "pointer":
        return "Highlight the current pointer"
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
