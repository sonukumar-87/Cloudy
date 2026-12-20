"""Explicit picker and one-shot AT-SPI append for inactive Linux text editors."""

from contextlib import contextmanager
import hashlib
import os
import re
import sys
import threading
import time
import unicodedata
import weakref


_EDITORS = {"gedit": "gedit", "org.gnome.gedit": "gedit", "xed": "Xed",
            "mousepad": "Mousepad", "org.xfce.mousepad": "Mousepad"}
_MAX_DOCUMENT = 65536
_MAX_APPEND = 4096
_MAX_JOBS = 4
# Never wait for a native operation while holding the pin registry lock.
_lock = threading.Lock()
_busy = set()
# pyatspi shares a registry, proxy cache and bus across all editor PIDs.
# Serialize access to those objects, not entire jobs or any retry delay.
_native = threading.Lock()


class _Token:
    __slots__ = ("__weakref__",)


# Retain the actual accessible proxies while the picker holds its token. Neither
# indices nor titles identify a window, and a closed/reopened tab is a new target.
_pins = weakref.WeakKeyDictionary()


def _api():
    if (sys.platform != "linux" or os.environ.get("XDG_SESSION_TYPE", "").lower() != "x11"
            or os.environ.get("WAYLAND_DISPLAY") or os.environ.get("WAYLAND_SOCKET")
            or not re.fullmatch(r":[0-9]{1,5}(?:\.0)?", os.environ.get("DISPLAY", ""))):
        raise RuntimeError
    import pyatspi
    return pyatspi


def _children(node, limit):
    count = node.childCount
    if not 0 <= count <= limit:
        raise RuntimeError
    for index in range(count):
        child = node.getChildAtIndex(index)
        if child is None:
            raise RuntimeError
        yield child


def _clear_cache(node):
    clear = getattr(node, "clear_cache", None)
    if clear is not None:
        clear()


def _state(node):
    _clear_cache(node)
    return node.getState().contains


def _visible(api, has):
    return (has(api.STATE_VISIBLE) and has(api.STATE_SHOWING)
            and not any(has(getattr(api, name)) for name in (
                "STATE_DEFUNCT", "STATE_ICONIFIED", "STATE_MODAL", "STATE_BUSY",
                "STATE_STALE", "STATE_PROTECTED") if hasattr(api, name)))


def _editable(api, has):
    return (has(api.STATE_EDITABLE) and has(api.STATE_MULTI_LINE)
            and not any(has(getattr(api, name)) for name in (
                "STATE_SINGLE_LINE", "STATE_READ_ONLY") if hasattr(api, name)))


def _document(api, frame):
    containers = {getattr(api, name) for name in (
        "ROLE_PANEL", "ROLE_FILLER", "ROLE_SPLIT_PANE", "ROLE_PAGE_TAB_LIST",
        "ROLE_PAGE_TAB", "ROLE_VIEWPORT", "ROLE_SCROLL_PANE", "ROLE_ROOT_PANE",
        "ROLE_LAYERED_PANE", "ROLE_GROUPING") if hasattr(api, name)}
    excluded = {getattr(api, name) for name in (
        "ROLE_PASSWORD_TEXT", "ROLE_TERMINAL", "ROLE_DIALOG", "ROLE_ALERT",
        "ROLE_FILE_CHOOSER") if hasattr(api, name)}
    pending = [(frame, False)]
    found = None
    budget = 256
    while pending:
        parent, scrolled = pending.pop()
        for node in _children(parent, budget):
            budget -= 1
            role = node.getRole()
            if role in excluded:
                return None
            has = _state(node)
            if has(api.STATE_FOCUSED) or has(api.STATE_MODAL):
                return None
            if has(api.STATE_EDITABLE):
                if (found is not None or role != api.ROLE_TEXT or not scrolled
                        or not _visible(api, has) or has(api.STATE_ACTIVE)
                        or not has(api.STATE_ENABLED) or not has(api.STATE_SENSITIVE) or not _editable(api, has)):
                    return None
                found = node
            elif role in containers and _visible(api, has):
                pending.append((node, scrolled or role == api.ROLE_SCROLL_PANE))
    return found


def _owner(node):
    # Older pyatspi wrappers can lack process metadata. Never mix a known
    # process with an unbound proxy, or trust a recycled proxy after restart.
    get_pid = getattr(node, "get_process_id", None)
    if get_pid is None:
        return None
    pid = get_pid()
    if type(pid) is not int or pid <= 0:
        raise RuntimeError
    return pid


def _inventory(api):
    active = []
    registered = waiting_for_frame = False
    candidates = []
    desktop = api.Registry.getDesktop(0)
    for app in _children(desktop, 256):
        if app.getRole() != api.ROLE_APPLICATION:
            raise RuntimeError
        editor = _EDITORS.get((app.name or "").lower())
        frames = []
        for window in _children(app, 128):
            has = _state(window)
            if has(api.STATE_ACTIVE):
                active.append((app, window))
            if editor:
                frames.append((window, has))
        # AT-SPI can publish an application before its first frame. A
        # different ready editor doesn't settle the pending title or PID.
        if editor and not frames:
            waiting_for_frame = True
        # One top-level frame only. Never guess through a dialog or popup.
        registered |= bool(frames)
        if len(frames) == 1:
            window, has = frames[0]
            if (window.getRole() == api.ROLE_FRAME and _visible(api, has)
                    and has(api.STATE_ENABLED) and has(api.STATE_SENSITIVE)
                    and not has(api.STATE_ACTIVE) and not has(api.STATE_FOCUSED)):
                candidates.append((app, window, editor))
    return active, candidates, registered and not waiting_for_frame


def _controller_active():
    # Some Tk desktops expose no active AT-SPI frame when the picker is
    # foreground. Never infer that the editor is inactive from silence alone.
    from .linux import _connect
    with _connect() as x:
        return x.controller_active()


def _windows(api, inventory, *, target=None):
    active, candidates, _ = inventory
    if len(active) == 1:
        foreground, front = active[0]
        front_state = _state(front)
        if (front.getRole() not in (api.ROLE_FRAME, api.ROLE_DIALOG)
                or not all(front_state(flag) for flag in (api.STATE_ACTIVE, api.STATE_VISIBLE, api.STATE_SHOWING))
                or front_state(api.STATE_DEFUNCT) or front_state(api.STATE_ICONIFIED)):
            raise RuntimeError
        front_pid = _owner(foreground)
        if front_pid is None or _owner(front) != front_pid:
            raise RuntimeError
    elif not active and candidates and _controller_active():
        foreground, front_pid = None, os.getpid()
    else:
        raise RuntimeError

    labels = {}
    for app, frame, editor in candidates:
        pid = _owner(app)
        if app is foreground or pid is None or pid == front_pid or _owner(frame) != pid:
            continue
        title = frame.name
        if not title or not title.strip() or len(title) > 240 or not title.isprintable():
            continue
        label = f"{editor} — {title}"
        key = unicodedata.normalize("NFC", label).casefold()
        labels[key] = None if key in labels else (label, app, frame, pid)

    rows = {}
    unavailable = False
    for candidate in labels.values():
        if candidate is None:
            continue  # Exclude every ambiguous instance, not unrelated PIDs.
        label, app, frame, pid = candidate
        # Recheck desktop-wide focus and title ambiguity, but do not walk a
        # different editor's document hierarchy during a pinned operation.
        if target is None:
            with _lock:
                if pid in _busy:
                    continue
        elif app is not target:
            continue
        # Only isolate failures below an already identified frame. Foreground
        # and duplicate-label checks above must cover the entire desktop.
        try:
            doc = _document(api, frame)
            if doc is None or _owner(doc) != pid:
                continue
        except Exception:
            if target is not None:
                raise
            unavailable = True
            continue
        rows[label] = (app, frame, doc, pid)
    if not rows and (unavailable or None in labels.values()):
        raise RuntimeError
    return rows


def _read(doc):
    view = doc.queryText()
    count = view.characterCount
    if not 0 <= count <= _MAX_DOCUMENT or view.getNSelections() != 0:
        raise RuntimeError
    value = view.getText(0, count)
    if len(value) != count or view.characterCount != count or view.getNSelections() != 0:
        raise RuntimeError
    return value


def _digest(value):
    return hashlib.sha256(value.encode("utf-8")).digest()


def _same(refs, current):
    return refs[3] == current[3] and all(a is b for a, b in zip(refs[:3], current[:3], strict=True))


def _remember(refs, label, content):
    fingerprint = (_digest(label), _digest(content))
    with _lock:
        if refs[3] in _busy:
            return None
        for token, (known, title_hash, text_hash) in _pins.items():
            if _same(refs, known) and fingerprint == (title_hash, text_hash):
                return token
        token = _Token()
        _pins[token] = (refs, *fingerprint)
        return token


def process_key(token) -> int:
    """Read the pinned PID without desktop I/O. The append revalidates identity."""
    if type(token) is _Token:
        with _lock:
            pin = _pins.get(token)
            if pin is not None:
                pid = pin[0][3]
                if type(pid) is int and pid > 0:
                    return pid
    raise ValueError("background-invalid")


def cancel_pending(token) -> None:
    """Revoke a selection, even during preflight. A sent insert cannot be recalled."""
    if type(token) is _Token:
        with _lock:
            _pins.pop(token, None)


def _require_pending(token):
    with _lock:
        if token not in _pins:
            raise RuntimeError


@contextmanager
def _native_for(token):
    # Stop can revoke a job queued behind an unrelated slow bus call. The
    # in-flight native call itself cannot safely be interrupted or replayed.
    while not _native.acquire(timeout=0.05):
        _require_pending(token)
    try:
        _require_pending(token)
        yield
    finally:
        _native.release()


def targets() -> list[tuple[object, str]]:
    """Return local picker rows only. Never send or log their labels."""
    try:
        rows = []
        unavailable = False
        # Only the picker waits for late registration. Leave the bus free
        # for ongoing edits while waiting for the editor to appear.
        for attempt in range(4):
            with _native:
                api = _api()
                inventory = _inventory(api)
                active, _, ready = inventory
                if attempt == 3 or len(active) > 1 or (active and ready):
                    windows = _windows(api, inventory)
                    break
            time.sleep(0.1)
        for label, refs in windows.items():
            _, frame, doc, pid = refs
            try:
                with _native:
                    with _lock:
                        if pid in _busy:
                            continue
                    if doc.queryEditableText() is None:
                        continue
                    _check_inactive(api, frame, doc)
                    content = _read(doc)
                    if len(content) < _MAX_DOCUMENT:
                        _confirm_read(api, refs, _digest(label), len(content))
                        token = _remember(refs, label, content)
                        if token is not None:
                            rows.append((token, label))
            except Exception:
                # One unavailable Text interface must not hide other editors.
                unavailable = True
        if rows or not unavailable:
            return rows
    except Exception:
        pass
    raise RuntimeError("background-unavailable")


def _matches_label(label, label_hash, written):
    if _digest(label) == label_hash:
        return True
    # GTK editors may prepend a modified indicator on the first edit.
    editor, title = label.split(" — ", 1)
    return written and title.startswith("*") and _digest(editor + " — " + title[1:]) == label_hash


def _confirm_read(api, refs, label_hash, length, *, written=False):
    # A text reply can arrive after the tab was detached or a dialog
    # appeared. The old document proxy can still report editable and visible.
    app, frame, doc, pid = refs
    _clear_cache(app)
    _check_inactive(api, frame, doc)
    if (app.getRole() != api.ROLE_APPLICATION or app.childCount != 1
            or app.getChildAtIndex(0) is not frame or _document(api, frame) is not doc
            or any(_owner(obj) != pid for obj in (app, frame, doc))):
        raise RuntimeError
    # A hierarchy walk can itself take time. Do not use a stale EOF or a
    # cached title, and only issue picker labels for still-inactive targets.
    _clear_cache(frame)
    editor = _EDITORS.get((app.name or "").lower())
    title = frame.name
    if not editor or not title or not _matches_label(f"{editor} — {title}", label_hash, written):
        raise RuntimeError
    view = doc.queryText()
    if view.characterCount != length or view.getNSelections() != 0:
        raise RuntimeError
    _check_inactive(api, frame, doc)


def _read_pinned(api, pin, *, written=False):
    refs, label_hash, _ = pin
    app, _, doc, _ = refs
    for label, current in _windows(api, _inventory(api), target=app).items():
        if _same(refs, current) and _matches_label(label, label_hash, written):
            value = _read(doc)
            _confirm_read(api, refs, label_hash, len(value), written=written)
            return value
    raise RuntimeError


def _check_inactive(api, frame, doc):
    # A remote text read can take time. Recheck the actual pinned objects
    # following that read, before the sole write and again before success.
    for obj, role in ((doc, api.ROLE_TEXT), (frame, api.ROLE_FRAME)):
        has = _state(obj)
        if (obj.getRole() != role or (obj is doc and not _editable(api, has))
                or not _visible(api, has) or has(api.STATE_ACTIVE)
                or has(api.STATE_FOCUSED) or not has(api.STATE_ENABLED) or not has(api.STATE_SENSITIVE)):
            raise RuntimeError


def append(token, text: str) -> None:
    """Consume the selection once. An unverified insert must never be retried."""
    if (type(token) is not _Token or type(text) is not str or not 1 <= len(text) <= _MAX_APPEND
            or any(not ch.isprintable() and ch not in "\n\t" for ch in text)):
        raise RuntimeError("background-invalid")
    with _lock:
        pin = _pins.get(token)
        if pin is None:
            raise RuntimeError("background-changed")
        (_, frame, doc, pid), _, original_digest = pin
        if pid in _busy or len(_busy) >= _MAX_JOBS:
            raise RuntimeError("background-busy")
        _busy.add(pid)

    reason = "background-changed"
    try:
        with _native_for(token):
            api = _api()
            before = _read_pinned(api, pin)
        if _digest(before) != original_digest or len(before) + len(text) > _MAX_DOCUMENT:
            raise RuntimeError
        with _native_for(token):
            editable = doc.queryEditableText()
            _check_inactive(api, frame, doc)
            if editable is None or _read(doc) != before:
                raise RuntimeError
            _require_pending(token)
            # A tab switch, selection or concurrent edit can arrive during the
            # final desktop-wide check. Confirm the exact buffer and EOF again.
            if _read_pinned(api, pin) != before:
                raise RuntimeError
            # Offsets are characters. GTK's insertion length is UTF-8 bytes.
            _require_pending(token)
            reason = "background-unverified"
            if not editable.insertText(len(before), text, len(text.encode("utf-8"))):
                raise RuntimeError

        # Keep the PID reserved, but let another process make progress while
        # waiting for the original editor's accessibility tree to catch up.
        for attempt in range(5):
            with _native_for(token):
                observed = _read_pinned(api, pin, written=True)
            _require_pending(token)
            if observed == before + text:
                return
            if observed != before or attempt == 4:
                break
            time.sleep(0.05)
    except Exception:
        pass
    finally:
        with _lock:
            _pins.pop(token, None)
            _busy.remove(pid)
    raise RuntimeError(reason)
