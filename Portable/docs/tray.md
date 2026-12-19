# Cloudy in the Windows and Linux tray

For the tray only, activate the same Python environment you use for Cloudy and run the following commands.

```sh
python -m pip install "pystray>=0.19.5,<1" "Pillow>=11.2"
python -m cloudy_portable
```

Open the cloud icon on the Windows taskbar or the Linux indicator panel. Check the overflow area if the icon is hidden.

| Control | Action |
| --- | --- |
| Listen / Mute | Use the configured local microphone. [Set up voice first](../README.md). |
| Guide only | Show the next step without acting. Turn off to return to Act. |
| Background | Pick a supported editor for a local text append. Mute first when changing editor mode. |
| Recent tasks | Show timing and outcome for up to ten tasks. The tray itself displays only a count. |
| Stop | Mute the microphone, clear the queue and request cancellation. A step in progress may finish. |
| Show Cloudy / Quit Cloudy | Restore the existing window or exit the app. Closing the main window also quits. |

Windows needs an interactive desktop. Linux needs a menu-capable pystray backend and a compatible notification area, typically GTK or AppIndicator. The X11 backend without menus is skipped. If the icon is unavailable, use the window controls.

Tray callbacks send events to the window thread. No request text, transcript, document name or model reply goes into a tray label. Simulated backend checks live in `tests/test_tray.py`.
