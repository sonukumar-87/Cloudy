"""Explicit picker and one-shot AT-SPI append for inactive Linux text editors."""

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
_lock = threading.Lock()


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


def _state(node):
    clear = getattr(node, "clear_cache", None)
    if clear is not None:
        clear()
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
    registered = False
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
        # One top-level frame only. Never guess through a dialog or popup.
        registered |= bool(frames)
        if len(frames) == 1:
            window, has = frames[0]
            if (window.getRole() == api.ROLE_FRAME and _visible(api, has)
                    and has(api.STATE_ENABLED) and has(api.STATE_SENSITIVE)
                    and not has(api.STATE_ACTIVE) and not has(api.STATE_FOCUSED)):
                candidates.append((app, window, editor))
    return active, candidates, registered


def _controller_active():
    # Some Tk desktops expose no active AT-SPI frame when the picker is
    # foreground. Never infer that the editor is inactive from silence alone.
    from .linux import _connect
    with _connect() as x:
        return x.controller_active()


def _windows(api, *, picker=False):
    active, candidates, registered = _inventory(api)
    # The bus can publish the desktop before an editor has registered a
    # frame. Only the explicit picker waits. Never retry an edit or ambiguity.
    if picker:
        for _ in range(3):
            if len(active) > 1 or (active and registered):
                break
            time.sleep(0.1)
            active, candidates, registered = _inventory(api)
    if len(active) == 1:
        foreground, front = active[0]
        front_state = _state(front)
        if (front.getRole() not in (api.ROLE_FRAME, api.ROLE_DIALOG)
                or not all(front_state(flag) for flag in (api.STATE_ACTIVE, api.STATE_VISIBLE, api.STATE_SHOWING))
                or front_state(api.STATE_DEFUNCT) or front_state(api.STATE_ICONIFIED)):
            raise RuntimeError
        front_pid = _owner(foreground)
        if _owner(front) != front_pid:
            raise RuntimeError
    elif not active and candidates and _controller_active():
        foreground, front_pid = None, os.getpid()
    else:
        raise RuntimeError

    rows = {}
    labels = set()
    for app, frame, editor in candidates:
        pid = _owner(app)
        if (app is foreground or (foreground is None and pid is None)
                or (pid is not None and pid == front_pid) or _owner(frame) != pid):
            continue
        doc = _document(api, frame)
        if doc is None or _owner(doc) != pid:
            continue
        title = frame.name
        if not title or not title.strip() or len(title) > 240 or not title.isprintable():
            continue
        label = f"{editor} — {title}"
        key = unicodedata.normalize("NFC", label).casefold()
        if key in labels:
            raise RuntimeError
        labels.add(key)
        rows[label] = (app, frame, doc, pid)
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
    for token, (known, title_hash, text_hash) in _pins.items():
        if _same(refs, known) and fingerprint == (title_hash, text_hash):
            return token
    token = _Token()
    _pins[token] = (refs, *fingerprint)
    return token


def targets() -> list[tuple[object, str]]:
    """Return local picker rows only. Never send or log their labels."""
    with _lock:
        try:
            rows = []
            unavailable = False
            api = _api()
            for label, refs in _windows(api, picker=True).items():
                _, frame, doc, _ = refs
                try:
                    if doc.queryEditableText() is None:
                        continue
                    _check_inactive(api, frame, doc)
                    content = _read(doc)
                except Exception:
                    # A selection or an unavailable Text interface in another
                    # editor must not remove a separate valid picker choice.
                    unavailable = True
                    continue
                if len(content) < _MAX_DOCUMENT:
                    rows.append((_remember(refs, label, content), label))
            if rows or not unavailable:
                return rows
        except Exception:
            pass
    raise RuntimeError("background-unavailable")


def _locate(api, pin, *, written=False):
    refs, label_hash, _ = pin
    for label, current in _windows(api).items():
        if _same(refs, current):
            # GTK editors may prepend a modified indicator on the first edit.
            original = label
            if written:
                editor, title = label.split(" — ", 1)
                original = editor + " — " + title.removeprefix("*")
            if _digest(label) == label_hash or _digest(original) == label_hash:
                return current[2]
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
    reason = "background-changed"
    with _lock:
        try:
            pin = _pins.pop(token)
            (_, frame, _, _), _, original_digest = pin
            api = _api()
            doc = _locate(api, pin)
            before = _read(doc)
            if _digest(before) != original_digest or len(before) + len(text) > _MAX_DOCUMENT:
                raise RuntimeError
            editable = doc.queryEditableText()
            _check_inactive(api, frame, doc)
            if editable is None or _read(doc) != before or _locate(api, pin) is not doc:
                raise RuntimeError
            _check_inactive(api, frame, doc)
            # Offsets are characters. GTK's insertion length is UTF-8 bytes.
            reason = "background-unverified"
            if not editable.insertText(len(before), text, len(text.encode("utf-8"))):
                raise RuntimeError
            # An editor can acknowledge an insertion before its accessibility
            # tree updates. Wait only on the original snapshot, never write twice.
            for attempt in range(5):
                observed = _read(_locate(api, pin, written=True))
                _check_inactive(api, frame, doc)
                if observed == before + text:
                    return
                if observed != before or attempt == 4:
                    break
                time.sleep(0.05)
        except Exception:
            pass
    raise RuntimeError(reason)
