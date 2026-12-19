# Cloudy in the Windows and Linux tray

For the tray only, activate the same Python environment you use for Cloudy and run the following commands.

```sh
python -m pip install "pystray>=0.19.5,<1" "Pillow>=11.2"
python -m cloudy_portable
```

Open the cloud icon on the Windows taskbar or the Linux indicator panel. Check the overflow area if the icon is hidden.

| Control | Action |
| --- | --- |
| Listen / Mute | Start or stop the selected recognizer. Parakeet runs locally. **Listen · GPT Live (paid)** streams detected speech to OpenAI after a separate opt-in in [Voice options](voice.md#voice-options). |
| Act (foreground) | Select Act directly, including from Guide or Background. This does not run a task. |
| Guide only | Show the next step without acting. Turn off to return to Act. |
| Background | Pick a supported editor for a local text append. Mute first when changing editor mode. |
| Recent tasks | Open the full history of up to ten tasks in Cloudy. The three newest results appear directly below this button. |
| Stop | Mute the microphone, clear the queue and request cancellation. A step in progress may finish. |
| Show Cloudy / Quit Cloudy | Restore the existing window or exit the app. Closing the main window also quits. |

## Check recent tasks

Open the tray menu to see up to three completed tasks, newest first, without opening the window. Each row shows a fixed task category, result and elapsed time, such as **Typing · Sent · 240 ms**. Time includes waiting in the queue. **Step shown** means Guide displayed a suggestion. The rows use the system menu’s light or dark appearance and cannot run a task.

Choose **Recent tasks** or press **Alt+R** in Cloudy to see the full session history. **Clear recent** clears both views. The tray keeps only fixed status codes and durations for its three rows, plus the history count. Requests, transcripts, replies, target names and model names stay out of these rows.

## Talk once

With Cloudy in front and continuous listening off, hold **F8** or press and hold **Hold to talk**. You can also tab to the button and hold **Space**. Release to send one request. The microphone may close while Cloudy finishes recognition. Losing window focus, dragging off the button before release, or pressing **Esc** cancels the hold. Esc also stops queued work. These shortcuts work only inside Cloudy.

## Pin a draft until quit

Type a request and press **Alt+P**, or open **Saved** and choose **Pin draft**. The text stays in the request box. Cloudy keeps up to six distinct drafts in memory. At six, remove one to make room.

Press **Alt+S** to open Saved. Use the arrow keys to choose a draft. **Load** or **Enter** fills an empty request box for review. If there’s already text, Cloudy leaves it alone. **Remove** or **Delete** removes the selected pin and leaves the request box unchanged.

Review or edit the draft, then submit it separately. Cloudy uses the mode, destination, planner and image setting selected at submission. Pinning and loading never run a command. The list shows short previews inside Saved. The tray and Recent tasks never show saved text. Clearing Recent leaves pins intact. Quitting forgets them.

## Check the destination

Act uses the foreground app for window commands. Put the target just behind Cloudy before typing or holding to talk. Guide shows a step without acting. Mode changes apply to new requests. A task already accepted keeps its destination. Mute before entering or leaving Background.

The request hint identifies missing setup and the route Cloudy recognizes. With images enabled, the checkbox and tray name the recipient. A running image task keeps its original recipient visible if you change modes. Captures can include local checks, so results count captured images separately from planner calls.

Direct web commands open the requested site or send the search to Google or YouTube through the browser. They work on Wayland without selecting a foreground window. They use no planner or screenshots. Recent tasks records **Open in browser** without the URL or query. The browser and website have their own history settings.

Windows needs an interactive desktop. Linux needs a menu-capable pystray backend and a compatible notification area, typically GTK or AppIndicator. The X11 backend without menus is skipped. If the icon is unavailable, use the window controls.

Tray callbacks send events to the window thread. No request text, transcript, document name or model reply goes into a tray label. Simulated backend checks live in `tests/test_tray.py`.
