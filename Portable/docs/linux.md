# Cloudy on Linux

Cloudy supports local X11 controls with an EWMH window manager. Wayland
supports GIO app and HTTPS launches and an optional read-only Guide snapshot.
The foreground adapter uses Python 3.10+ and loads system libraries through
`ctypes` when called. Optional background editing uses Python AT-SPI
bindings and the desktop accessibility bus. Import and construction do no
desktop work.

| Capability | Runtime requirement |
| --- | --- |
| X11 session | Linux, `XDG_SESSION_TYPE=x11`, `DISPLAY=:N` or `:N.0`, access to that display through libxcb.so.1 |
| Foreground, identity, bounds and input | A known, visible X11 client with matching active window and keyboard focus |
| Keyboard | libxkbcommon-x11.so.0 and its libxkbcommon dependency, an XKB core keyboard |
| Launch on X11 or Wayland | libgio-2.0.so.0 and a matching desktop entry or default HTTPS handler |

## Planner contract

- `doctor()` returns fixed keys for `session`, `active`, `identity`, `bounds`, `launch`,
  `shortcut`, `type_text`, `click`, `scroll` and `arrange`. Values are `ok` or a fixed reason
  such as `wayland`, `no-local-display`, `no-ewmh`, `missing-libxcb.so.1` or
  `keyboard-busy`. It probes backend availability, including the active-window
  atom. It makes no claim that a particular app is installed, focused or receptive.
- `active()` gives a known lowercase slug or the empty string. `identity()` returns
  an immutable tuple containing only a validated slug and two XIDs. Treat it as
  opaque. Compare it before and after slow work. Cancel on inequality or error.
  Recheck bounds if the inference used pixels. Moving or resizing a window can
  leave its identity unchanged.
- `bounds()` returns client-area `(x, y, width, height)` in X root pixels, excluding
  external window decorations. The origin can be negative. Add that origin to
  coordinates from an unscaled client capture exactly once.
- `click(x, y)` uses global root pixels in the visible client. It walks the
  windows under the point, rejects an obscured or foreign target and sends a
  left click with child-local coordinates. It leaves the physical pointer alone.
  `scroll(n)` uses the current pointer position inside the foreground client.
  Positive is up (button 4), negative is down (button 5), 1–100 notches.
- All four input methods validate `expected` when supplied. `browser` accepts
  any recognized browser. A specific browser slug requires that browser.
  Empty `expected` still requires a known foreground app. Each action pins both
  the top level and its focused child, then rechecks both before each event pair.
  Each check reads both IDs before and after walking the visible window tree.
  If either changes during the walk, the adapter rejects the snapshot. It
  never redirects the remaining input to a new target, even within the same app.
  Input never activates a window, targets the global focus placeholder, edits
  the keymap, touches the clipboard to type or retries through global injection.
- Transient windows, override-redirect clients, explicit non-normal window
  types and hidden, shaded or modal clients are excluded. The adapter rechecks
  these properties between keystrokes, even when the window ID stays the same.
  Tab, address and navigation shortcuts including `reload` (Ctrl+R) and
  `reopen_tab` (Ctrl+Shift+T) require a recognized foreground browser on X11.
- `launch("browser")` uses the system HTTPS handler with no URL. On X11 the
  adapter matches that handler to the foreground client before sending the
  first shortcut. A different browser already in front cannot satisfy the
  launch. Other apps use fixed desktop IDs in `_APPS`. A matching terminal
  can confirm its launch but cannot receive input. `launch()` accepts no
  command, path, URL or arguments.
- A visual click or scroll requires the same window rectangle as the last
  capture. The adapter checks it again before each wheel event.
- `open_web(url, browser=...)` is separate. For explicit user requests the
  engine supplies one HTTPS address and a required browser slug. `browser`
  uses the system HTTPS handler. `chrome`, `edge` and `firefox` require a
  corresponding URI-capable desktop entry. An explicit Chrome link cannot
  fall back to Chromium. The adapter checks for an ASCII URL of at most
  2,048 characters with a dotted DNS name. It rejects credentials, ports,
  IP literals, common local suffixes, raw spaces, backslashes, malformed
  percent escapes and ASCII controls. It makes no DNS or reachability check.
  GIO receives the original URI once, without a shell, typing or focus checks.
  The browser and destination may receive and retain the search terms.
  For both launch methods, success only means GIO accepted the request.
- Invalid arguments raise `ValueError`. Missing capabilities, unsupported targets,
  changed focus and failed requests raise `RuntimeError` with fixed reasons.
  `active()` returns the empty string on an unavailable target. No titles,
  window contents, keyboard text or raw library diagnostics appear in results.

## Window arrangement on X11

Call `Desktop.arrange(layout, expected="editor")` with the expected foreground
app slug. The keyword is required and must be nonempty. The existing browser
matching rules apply. The adapter pins the visible active client and its
keyboard focus. It sends only checked EWMH window-manager requests, without
activation, key presses, mouse input or shell commands. Wayland reports
`wayland` even if XWayland is present.

| Layout | Result requested |
| --- | --- |
| `left`, `right` | Fit the decorated window into half the usable width. The right half gets any odd pixel. |
| `center` | Center the restored window, shrinking it only if needed to fit. |
| `maximize`, `restore` | Add or remove both maximization flags. The window manager owns the restored size. |
| `next_display`, `previous_display` | Move to the next or previous monitor ordered by root x then y, wrapping at the ends. |
| `other_display` | Move to the only other display. Requires exactly two active monitors. |
| `left_display`, `right_display`, `above_display`, `below_display` | Move in that physical direction without wrapping. Ignore diagonal-only and corner-only neighbors. Prefer the closest edge, then the largest shared span, then the best center alignment. A tie leaves the window untouched. |
| `main_display` | Move to the explicitly designated RandR primary monitor. |

Monitor moves center the window in the destination work area and reapply full
maximization if present. The current monitor is the one with the largest
client overlap. A tie, missing destination or missing primary fails closed.
The optional `libxcb-randr.so.0` and RandR 1.5 supply active monitor bounds.
Without them half layouts and centering use the root work area, which can span
screens. Display transfers are unavailable in that case.

The adapter clips the current desktop's `_NET_WORKAREA` to the monitor and
accounts for `_NET_FRAME_EXTENTS`. Desktop-wide panel reservations can differ
from per-monitor usable space. The `arrange` doctor entry probes advertised
EWMH support. Individual operations still require valid properties and a
cooperating window manager. Hidden, shaded, fullscreen and override-redirect
windows are rejected.

Each request checks the pinned target again and polls for matching client
geometry or maximization flags for up to one second, subject to X server
response time. Size increments, minimum sizes and window-manager policies can
prevent an exact match. On `arrange-unverified` or a focus change, inspect the
window before continuing. A prior step may already have taken effect. Cloudy
does not replay requests or try to recover by operating a different window.

## Optional background append on X11

**Preview 5** supports [one append at a time](../README.md#try-background).
The [group controls in source after Preview 5](../README.md#run-several-edits-together)
let you prepare up to four typed edits, one per editor process. For example,
try one document in gedit and another in Mousepad. Instances of the same editor
can qualify if each has its own process, a single window and a distinct title.
Opening another tab or window in the same process does not add a slot. Keep
the editors visible behind Cloudy with no text selected. Background editing
is unavailable on Wayland.

Use `cloudy_portable.linux_background` only after the user explicitly opens
the background editor picker. The foreground adapter and Wayland launch and
Guide paths do not invoke it. It needs a running accessibility bus and an
editor exposing AT-SPI Text and EditableText. For source runs, use Python
with **pyatspi** (often packaged as `python3-pyatspi`), PyGObject and the
Atspi 2.0 typelib. The Linux desktop build after Preview 5 bundles the Python
bindings and typelibs. The module never enables accessibility, starts an
editor or requests a permission change.

In the current source, keep each opaque token from `targets()` paired with
its display label for local selection and review. Keep titles out of model
requests, logs and history. `process_key(token)` returns the pinned positive
process ID without querying the desktop and raises `ValueError` for an
invalid token. Pass the chosen token to `append(token, text)` once in the
same Cloudy process. Success returns `None`. Choose **Find editors** and
select the document again for the next edit.

Jobs can overlap, but Cloudy serializes access to the shared AT-SPI bus and
proxies. A second job for a busy process or a fifth concurrent job is refused.
Stop calls `cancel_pending(token)` to revoke the selection. An insert already
sent can still take effect. On `RuntimeError`, especially `background-unverified`,
inspect the document before trying again. There is no automatic retry,
rollback, save or foreground fallback.

The picker recognizes gedit, Xed and Mousepad by their accessibility application
names. It requires a single top-level frame in the editor, one showing,
editable multiline text area in a scroll pane and a different foreground
application. Dialogs, alerts, file choosers, hidden, focused, password and
terminal controls, ambiguous labels and selections can exclude a document.
The picker can wait three times for 100 ms each for late registration.
Native calls add their own latency. Multiple active windows always fail.

The current source requires matching positive process IDs for the pinned
editor, frame and document. They must stay unchanged. If AT-SPI reports an
active window, its process must also be known and different from the editor’s.
If AT-SPI reports no active window, Cloudy requires a focused X11 client
reporting Cloudy’s own process ID and a different editor process ID.
This covers some Tk pickers absent from AT-SPI.
Missing evidence can leave the picker unavailable. Application-supplied names,
states and process IDs only help on a trusted, unlocked desktop.

Opening the picker reads eligible documents locally to detect later changes.
Cloudy retains accessible object references and title and text digests while
the token lives. It checks the document again before inserting at the current
character count, then verifies the complete original text plus the exact
append. The limit is 1–4,096 printable Unicode characters including optional
LF and tab, with at most 65,536 characters in the resulting document. No
newline is added. Only AT-SPI `insertText` performs an edit, once. If the
original text is still visible, verification can wait four times for 50 ms
each. Any other unexpected content or lost target stops verification. There
is no selection replacement, clipboard access, simulated input or focus request.

AT-SPI checks and insertion are separate requests. Concurrent edits or focus
changes can race the last check. Avoid editing the document concurrently.

## Known limitations

### Wayland

On Linux with `XDG_SESSION_TYPE=wayland`, `Desktop.launch_only()` returns
`True`. `doctor()["launch"]` reports the GIO probe separately. The remaining
statuses are `wayland`, even with an XWayland display. After `launch(app)`
or `open_web(url, browser=...)` returns, report **launch request sent** and stop. Never assume the app is
active. `active()` returns the empty string. Identity, bounds, keystrokes,
clicks and scrolling are unavailable. Contradictory X11 and Wayland markers
or a missing session type fail closed. The X11 connection also rejects the
XWAYLAND extension.

#### Optional Guide snapshot

On an explicit user request only, call `cloudy_portable.wayland.capture_window()`
off the UI thread. It synchronously returns one PNG as bytes or raises
`RuntimeError` with a fixed reason. Each call asks the desktop's
[ScreenCast portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html)
for a single user-selected window, hidden pointer and no persistence. The
compositor owns the chooser. There is no restore token, background polling,
input grant, clipboard access or automatic retry. Never infer an active app,
global coordinates or permission to control anything from this image.
The selected window can contain sensitive content. The caller owns the
returned bytes and any separate consent to send them elsewhere.

Requires a session bus, a ScreenCast backend supporting window selection,
PipeWire, libportal.so.1 with
[`xdp_portal_initable_new`](https://libportal.org/ctor.Portal.initable_new.html)
(0.7+), libgstapp-1.0.so.0 and GStreamer elements `pipewiresrc`, `capsfilter`,
`videoconvert`, `pngenc` and `appsink`. The standalone Linux download starts a
one-shot helper in the same executable and reads the result from its pipe.
Source builds run the helper file with the current isolated Python interpreter.
Zip-only imports are unsupported. Neither path needs Python bindings or
external command-line media utilities.

The helper requires one stream with `source_type=2` and rejects monitor position
metadata. Missing metadata, monitor-only backends and multiple streams fail
closed. It uses only the [portal's restricted PipeWire descriptor](https://libportal.org/method.Session.open_pipewire_remote.html).
It prefers `pipewire-serial` and accepts an older portal's numeric node ID
only on that one-shot connection. Node IDs can be reused. The helper requests
`node.dont-fallback` and `node.dont-reconnect` through the source element's
`stream-properties`. An unsupported pipeline fails without a second attempt.
The helper relies on the portal and plugin for stream routing. It never opens
the default PipeWire connection or requests a whole-screen capture.
A cancelled or denied request yields `portal-cancelled-or-denied`.
Revocation observed before return discards the frame. A native helper timeout
ends its bus connection. A revocation can race the final check.

The portal can omit the window size. The helper waits up to five seconds
for one sample, checking session closure and stream errors between waits
of at most 100 ms. It checks RGB8 PNG dimensions, chunk lengths, checksums
and the presence of image data before handing the frame to the decoder.
Caps limit each edge to 4096 pixels and output to 32 MiB. The entire helper
has a 90-second timeout. Some GPU buffers,
compositors or application surfaces may produce no usable frame. The adapter
does not save screenshots or choose a replacement source.

### X11

**Synthetic input is best effort.** The X server may accept a directed event
that an app ignores. Toolkits using other input APIs, games, protected surfaces,
hover-dependent controls and apps requiring physical modifier transitions may
reject it. Verify the visible result before continuing. Do not automatically
repeat a failed action. A prefix of a multi-event request may have reached
the target.

**Foreground checks have limits.** The client supplies its own WM_CLASS.
Class names vary by distribution and can be spoofed. A window ID can be reused.
The checks and event delivery are separate X requests. Focus can change after
the last check or move away and back between reads. Tabs, web fields, dialogs
inside one X window and embedded terminal panes can share the same IDs.
Use this only on a trusted, unlocked desktop. The adapter cannot authenticate
the foreground process or determine whether a field contains sensitive data.

**Text uses the active keyboard layout.** It preflights 1–4096 printable
characters against simple unshifted and shifted keys. Unsupported characters
fail the whole preflight. Enter and Tab require explicit shortcuts. Compose
sequences, IMEs, AltGr-only characters and multiline paste are outside this
path. Release modifiers and Caps Lock before typing. The conventional Mod2
Num Lock mask is allowed. Shortcuts assume common Linux bindings.

Each typing or shortcut request builds one keymap. Before each key press and
release pair, Cloudy reads the XKB device state again. A different layout
group or Num Lock state stops the request with `keyboard-changed`. Other
active modifiers can cause `keyboard-busy`. Check the text already entered
before continuing. A new request reads the current keymap. Remapping keys
within the same group during a request can go undetected, as can a change
after the last state check. These checks add synchronous requests per key.
A stalled X server can delay the operation.

## Read-only upstream evidence

These links pin the source revisions reviewed. Cloudy contains original code.
No agent, executable or third-party source from these repositories is bundled.

| Project and revision | Observation | License |
| --- | --- | --- |
| [Valen-Team Open Skydive, c498cd2](https://github.com/Valen-Team/open-skydive/blob/c498cd29172c8e5d1e66cf81362fcb955ca3b0e2/README.md) | Its Linux control path requires X11. Its [X11 check](https://github.com/Valen-Team/open-skydive/blob/c498cd29172c8e5d1e66cf81362fcb955ca3b0e2/tools/check-x11.mjs) exercises focus, clicks and typing against a practice window using xdotool. | [Apache-2.0](https://github.com/Valen-Team/open-skydive/blob/c498cd29172c8e5d1e66cf81362fcb955ca3b0e2/LICENSE) |
| [agent-sh computer-use-linux, 3359c4d](https://github.com/agent-sh/computer-use-linux/blob/3359c4d05e2282074320ea994c2bee7cc5a7af3f/src/x11_display.rs) | Its native X11 session check considers DISPLAY and session markers. The [input notes](https://github.com/agent-sh/computer-use-linux/blob/3359c4d05e2282074320ea994c2bee7cc5a7af3f/README.md) describe layout drift, keyboard grabs and PointerRoot ambiguity. | [MIT](https://github.com/agent-sh/computer-use-linux/blob/3359c4d05e2282074320ea994c2bee7cc5a7af3f/LICENSE) |
| [xdotool, d37c161](https://github.com/jordansissel/xdotool/blob/d37c16111dbe38ea29194f20ac9de03cff8dfc1c/xdo.c) | Its [manual](https://github.com/jordansissel/xdotool/blob/d37c16111dbe38ea29194f20ac9de03cff8dfc1c/xdotool.pod) distinguishes directed SendEvent from global XTEST and explains synthetic-event rejection. Cloudy chooses checked, creator-only SendEvent requests through XCB. | [BSD-3-Clause](https://github.com/jordansissel/xdotool/blob/d37c16111dbe38ea29194f20ac9de03cff8dfc1c/COPYRIGHT) |

The local Freefall v0.3.0 client study (`clients/Cargo.toml`, MIT) informed
the choice of RandR and checks for hidden windows. See `clients/linux/src/x11.rs`
and `clients/linux/src/windows.rs`. Cloudy's arrangement code uses the
[EWMH moveresize request](https://specifications.freedesktop.org/wm/latest/ar01s04.html)
and [window state and frame properties](https://specifications.freedesktop.org/wm/latest/ar01s05.html).

The [EWMH active-window specification](https://specifications.freedesktop.org/wm/latest/ar01s03.html)
and [ICCCM WM_CLASS definition](https://www.x.org/releases/current/doc/xorg-docs/icccm/icccm.html)
describe the properties read. The [X11 protocol](https://www.x.org/releases/X11R7.7/doc/xproto/x11protocol.html)
defines TranslateCoordinates, GetInputFocus and SendEvent with a zero event mask.
The [XCB headers](https://xcb.freedesktop.org/manual/xproto_8h_source.html)
and [XKB X11 API](https://xkbcommon.org/doc/current/group__x11.html) document
the bindings. GIO documents [default handlers](https://docs.gtk.org/gio/type_func.AppInfo.get_default_for_uri_scheme.html),
[desktop IDs](https://docs.gtk.org/gio-unix/ctor.DesktopAppInfo.new.html),
[launch without files](https://docs.gtk.org/gio/method.AppInfo.launch.html)
and [launch with URIs](https://docs.gtk.org/gio/method.AppInfo.launch_uris.html).

System library license references include [libxcb, X11](https://packages.fedoraproject.org/pkgs/libxcb/libxcb/),
[libxkbcommon 1.7.0, MIT/X11 variants](https://github.com/xkbcommon/libxkbcommon/blob/xkbcommon-1.7.0/LICENSE)
and [GLib/GIO 2.80.0, LGPL-2.1-or-later](https://github.com/GNOME/glib/blob/2.80.0/COPYING).
These references describe upstream software and do not identify installed versions.

### Wayland source checks

- [libportal 0.11.0, fc4d62c](https://github.com/flatpak/libportal/blob/fc4d62cfe131e8494c82f597f92b2234d584c367/libportal/remote.c) implements ScreenCast creation, source options and opening the scoped descriptor. Its [header](https://github.com/flatpak/libportal/blob/fc4d62cfe131e8494c82f597f92b2234d584c367/libportal/remote.h) defines the callback signatures and flags. The implementation declares [LGPL-3.0-only](https://github.com/flatpak/libportal/blob/fc4d62cfe131e8494c82f597f92b2234d584c367/COPYING).
- [PipeWire 1.4.9 source element](https://github.com/PipeWire/pipewire/blob/1.4.9/src/gst/gstpipewiresrc.c) supports targeting a serial or node. The [connection implementation](https://github.com/PipeWire/pipewire/blob/1.4.9/src/gst/gstpipewirecore.c) duplicates the supplied descriptor. These files use the [MIT license](https://github.com/PipeWire/pipewire/blob/1.4.9/LICENSE).
- [GStreamer 1.26.0 PNG encoder](https://github.com/GStreamer/gstreamer/blob/1.26.0/subprojects/gst-plugins-good/ext/libpng/gstpngenc.c) ends the stream after a snapshot. [AppSink](https://gstreamer.freedesktop.org/documentation/applib/gstappsink.html) supports a timed sample read. See the [GStreamer core LGPL 2.1 text](https://github.com/GStreamer/gstreamer/blob/1.26.0/subprojects/gstreamer/COPYING).

## Verification

From `Portable`, run `python3 -IB -m unittest discover -s tests -p test_linux.py`.
Run `python3 -IB -m unittest discover -s tests -p test_wayland.py` for the
Guide helper. Its tests mock both the child process and native calls.
Run `python3 -IB -m unittest discover -s tests -p test_linux_background.py`
for the synthetic AT-SPI tests. They require no accessibility bus or pyatspi.
The normal tests use mock libraries and synthetic X replies. They require no
desktop session. They simulate a focus switch during the window tree walk,
keyboard changes during preflight and repeated typing, and successive GIO
launches on both X11 and Wayland. All three files participate in full discovery.

Only on a disposable native Linux X11 desktop with Tk, a working window manager
and a layout with a plain lowercase “a”, run the optional check with
`CLOUDY_PORT_SMOKE=1 python3 -IB -m unittest discover -s tests -p test_linux.py -k LinuxSmoke`.
It creates one temporary Tk entry, limits recognition to its random class,
checks destination IDs against its own windows and verifies click, repeated
typing and two separate Backspace requests. It also requests a left-half
resize, checks the resulting X11 and Tk dimensions and verifies the pinned
identity. On the hosted runner the dispatcher then moves the same window
to the right, maximizes, restores and centers it. Both Tk and X11 must
report the centered position with unchanged restored dimensions before
typing into the original editor. The test fails if the fixture does not gain
focus naturally or the window manager does not perform the resize.

The hosted check also starts with `xy` in that entry and runs “Press left
then press backspace”. After the first directed X11 key pair, the test waits
for Tk to report the caret between the two letters and signals Stop before
the engine can send Backspace. The text must remain `xy`. A fresh “Type A”
request must produce exactly `xAy` with the caret after the capital A and
the same window and focus IDs. This checks cancellation between actions.
It does not test interruption halfway through a single typing action.
The fixture blocks app launches, uses no clipboard and opens no other window.

Normal offline discovery skips native tests without opt-in. The hosted
`ci/native.py` checks include `LinuxSmoke` and `GuiLifecycleSmoke`. The
lifecycle test uses a memory-only editor with real Tk controls.

On hosted Ubuntu, `LinuxParallelBackground` runs the source adapter with
the distribution's Python on Xvfb and a private D-Bus session. It starts
four disposable GTK 3 editor processes and a fifth process that holds
foreground focus. Each picker entry must match its child PID. All four
jobs must reserve their processes together before the shared AT-SPI bus
is released. The fixture checks X11 keyboard focus and GTK activation,
and each editor verifies its original text plus exactly its own suffix.
Only the fixture's application name is allowed. This tests independent
jobs with serialized AT-SPI calls. It does not exercise installed gedit,
Xed or Mousepad versions or a Wayland compositor.

The separate package check opens the extracted Linux app on an isolated
X11 display and verifies bundled GTK and AT-SPI dependencies and access to
the accessibility registry root. It does not enumerate or edit documents.
