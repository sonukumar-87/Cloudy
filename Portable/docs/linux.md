# Cloudy on Linux

Cloudy supports local X11 controls with an EWMH window manager. Wayland
supports GIO launches and an independent, optional read-only Guide snapshot.
Python 3.10+ uses the standard library only. It loads the existing system libraries
through `ctypes` when called. Import and construction do no desktop work.

| Capability | Runtime requirement |
| --- | --- |
| X11 session | Linux, `XDG_SESSION_TYPE=x11`, `DISPLAY=:N` or `:N.0`, access to that display through libxcb.so.1 |
| Foreground, identity, bounds and input | A known, visible X11 client with matching active window and keyboard focus |
| Keyboard | libxkbcommon-x11.so.0 and its libxkbcommon dependency, an XKB core keyboard |
| Launch on X11 or Wayland | libgio-2.0.so.0 and a matching desktop entry or default HTTPS handler |

## Planner contract

- `doctor()` returns fixed keys for `session`, `active`, `identity`, `bounds`, `launch`,
  `shortcut`, `type_text`, `click` and `scroll`. Values are `ok` or a fixed reason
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
  Input never activates a window, targets the global focus placeholder, edits
  the keymap, touches the clipboard to type or retries through global injection.
- `launch("browser")` uses the system HTTPS handler with no URL. Other launches
  use fixed desktop IDs in `_APPS`. Only `terminal` is launch-only and the adapter
  excludes terminals from recognition. The adapter accepts no command, path,
  URL or arguments. A successful launch means GIO accepted the request. Check
  foreground identity separately before sending input.
- Invalid arguments raise `ValueError`. Missing capabilities, unsupported targets,
  changed focus and failed requests raise `RuntimeError` with fixed reasons.
  `active()` returns the empty string on an unavailable target. No titles,
  window contents, keyboard text or raw library diagnostics appear in results.

## Known limitations

### Wayland

On Linux with `XDG_SESSION_TYPE=wayland`, `Desktop.launch_only()` returns
`True`. `doctor()["launch"]` reports the GIO probe separately. The remaining
statuses are `wayland`, even with an XWayland display. After `launch(app)`
returns, report **launch request sent** and stop. Never assume the app is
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
`videoconvert`, `pngenc` and `appsink`. The helper runs this same Python
source file under the current isolated interpreter. Frozen executables and
zip-only imports are unsupported. No Python bindings or external command-line
media utilities are required.

The helper requires one stream with `source_type=2` and rejects monitor position
metadata. Missing metadata, monitor-only backends and multiple streams fail
closed. It uses only the [portal's restricted PipeWire descriptor](https://libportal.org/method.Session.open_pipewire_remote.html).
It prefers `pipewire-serial` and accepts an older portal's numeric node ID
only on that one-shot connection. Node IDs can be reused. There is no
reconnect or fallback to the default PipeWire connection or a whole-screen
capture. A cancelled or denied request yields `portal-cancelled-or-denied`.
Revocation observed before return discards the frame. A native helper timeout
ends its bus connection. A revocation can race the final check.

Caps limit each edge to 4096 pixels and output to 32 MiB. The frame wait is
five seconds and the entire helper has a 90-second timeout. Some GPU buffers,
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
A focus or layout change can race the last check. Tabs, web fields, dialogs
inside one X window and embedded terminal panes can share the same IDs.
Use this only on a trusted, unlocked desktop. The adapter cannot authenticate
the foreground process or determine whether a field contains sensitive data.

**Text uses the active keyboard layout.** It preflights 1–4096 printable
characters against simple unshifted and shifted keys. Unsupported characters
fail the whole preflight. Enter and Tab require explicit shortcuts. Compose
sequences, IMEs, AltGr-only characters and multiline paste are outside this
path. Release modifiers and Caps Lock before typing. The conventional Mod2
Num Lock mask is allowed. Shortcuts assume common Linux bindings. XCB calls
are synchronous and can wait on a stalled X server.

## Read-only upstream evidence

These links pin the source revisions reviewed. Cloudy contains original code.
No agent, executable or third-party source from these repositories is bundled.

| Project and revision | Observation | License |
| --- | --- | --- |
| [Valen-Team Open Skydive, c498cd2](https://github.com/Valen-Team/open-skydive/blob/c498cd29172c8e5d1e66cf81362fcb955ca3b0e2/README.md) | Its Linux control path requires X11. Its [X11 check](https://github.com/Valen-Team/open-skydive/blob/c498cd29172c8e5d1e66cf81362fcb955ca3b0e2/tools/check-x11.mjs) exercises focus, clicks and typing against a practice window using xdotool. | [Apache-2.0](https://github.com/Valen-Team/open-skydive/blob/c498cd29172c8e5d1e66cf81362fcb955ca3b0e2/LICENSE) |
| [agent-sh computer-use-linux, 3359c4d](https://github.com/agent-sh/computer-use-linux/blob/3359c4d05e2282074320ea994c2bee7cc5a7af3f/src/x11_display.rs) | Its native X11 session check considers DISPLAY and session markers. The [input notes](https://github.com/agent-sh/computer-use-linux/blob/3359c4d05e2282074320ea994c2bee7cc5a7af3f/README.md) describe layout drift, keyboard grabs and PointerRoot ambiguity. | [MIT](https://github.com/agent-sh/computer-use-linux/blob/3359c4d05e2282074320ea994c2bee7cc5a7af3f/LICENSE) |
| [xdotool, d37c161](https://github.com/jordansissel/xdotool/blob/d37c16111dbe38ea29194f20ac9de03cff8dfc1c/xdo.c) | Its [manual](https://github.com/jordansissel/xdotool/blob/d37c16111dbe38ea29194f20ac9de03cff8dfc1c/xdotool.pod) distinguishes directed SendEvent from global XTEST and explains synthetic-event rejection. Cloudy chooses checked, creator-only SendEvent requests through XCB. | [BSD-3-Clause](https://github.com/jordansissel/xdotool/blob/d37c16111dbe38ea29194f20ac9de03cff8dfc1c/COPYRIGHT) |

The [EWMH active-window specification](https://specifications.freedesktop.org/wm/latest/ar01s03.html)
and [ICCCM WM_CLASS definition](https://www.x.org/releases/current/doc/xorg-docs/icccm/icccm.html)
describe the properties read. The [X11 protocol](https://www.x.org/releases/X11R7.7/doc/xproto/x11protocol.html)
defines TranslateCoordinates, GetInputFocus and SendEvent with a zero event mask.
The [XCB headers](https://xcb.freedesktop.org/manual/xproto_8h_source.html)
and [XKB X11 API](https://xkbcommon.org/doc/current/group__x11.html) document
the bindings. GIO documents [default handlers](https://docs.gtk.org/gio/type_func.AppInfo.get_default_for_uri_scheme.html),
[desktop IDs](https://docs.gtk.org/gio-unix/ctor.DesktopAppInfo.new.html) and
[launch without files](https://docs.gtk.org/gio/method.AppInfo.launch.html).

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
The normal tests use mock libraries and synthetic X replies. They require no
desktop session. The same file participates in full discovery.

Only on a disposable native Linux X11 desktop with Tk, a working window manager
and a layout with a plain lowercase “a”, run the optional check with
`CLOUDY_PORT_SMOKE=1 python3 -IB -m unittest discover -s tests -p test_linux.py -k LinuxSmoke`.
It creates one temporary Tk entry, limits recognition to its random class,
checks destination IDs against its own windows and verifies click, typing and
Backspace before closing. It fails if the fixture does not gain focus naturally.
It launches no other app. The mock suite does not establish real app compatibility.
