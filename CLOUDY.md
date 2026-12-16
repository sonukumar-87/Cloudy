# Cloudy on your Mac

Open Cloudy after following the [build steps](README.md#build-on-your-mac). Press Return to submit a typed task, or tap the mic once to start hands-free voice. Cloudy keeps an existing draft aside until the voice session ends.

## Using voice for several tasks

1. Tap the mic once and look for the moving level bars. If you pause after “Cloudy, click”, finish the request with a target like “the blue button”. Cloudy now tracks each phrase by where it starts and ends in the microphone stream. A delayed caption for an earlier phrase should leave the next phrase active. Speak normally. Cloudy uses the Mac’s on-device captioner. A partial caption can hold an action while you finish speaking. Only a final caption starts a task. A later server transcript cannot cancel or restart that task.
2. “Open Notes and…” keeps the sentence open. “And win the match” can update a running goal. Say “After this, open Notes” to save the next task quietly. One task controls the desktop at a time. Independent window agents can keep working in other apps.
3. “Go faster” or “Slow down” adjusts the current task’s input pacing and the guidance on the next model step. It keeps the same paid service tier. “Close it and open Chrome” interrupts the current goal, resolves “it” from the earlier app and the fresh screen, and runs ahead of explicit later tasks. A fresh direct voice request also takes priority when a task is paused or has made progress, even before the current batch finishes. To wait, say “After this, open Notes”. Rapid requests received before work starts keep their order.
4. “Stop” cancels the current task. “Stop everything” clears pending work too. “Stop listening” ends the voice session. Say “Hold on” to pause and “Continue” to resume from the saved goal and recent actions.
5. Click the cloud for microphone and current task controls. You can change the device there or in **Settings → Voice → Microphone**. Automatic prefers the built-in input. Cloudy requests echo cancellation and uses direct input if the engine cannot enable it. After listening stops, Cloudy removes its audio tap and can reuse a stopped engine for up to 90 seconds on the same input and output.
6. Open the cloud during a session to see which microphone and voice mode are in use. The **Require “Cloudy”** switch also lives here.

## In a shared office

For the best separation, stop listening, open **Settings → Voice → Learn my voice** and read the three lines in a quiet spot using your normal microphone. Tap **Start reading** before each line and wait for **Speak now**. Each reading ends in five seconds. A short or inconsistent reading can be repeated. Choose **Save my voice** to keep a single numerical voice reference in this Mac’s Keychain for this profile. The setup never submits a task, saves audio or sends a sample to an online service. **Cancel** discards unfinished setup. **Forget my voice** deletes the saved reference.

If someone else is using this Mac, choose **Settings → Voice → Guest for one session** after saving your voice. Or open the cloud between tasks and enable **Guest for this session**. The first clear guest instruction sets the temporary reference. Stopping listening restores the saved reference. A speaker change clears the short conversation context.

Without setup, Cloudy uses the first clear, complete instruction long enough to compare as its reference for that microphone session. Someone else can be first. End and restart listening if the wrong voice was picked. Changing devices clears a temporary reference. A saved reference remains available.

Voice matching and intent are separate. A local language check can ignore questions or remarks addressed to a colleague. It works best in English. If two people could say the same command, turn on **Require “Cloudy” before requests** and say “Cloudy, open the new tab.” This also helps when you’re giving another person instructions. You can still say “Stop listening” to turn the mic off. The filter can miss short phrases and cannot reliably separate voices speaking over one another. It is unsuitable for authentication.

**No mic signal** means Cloudy is receiving little or no audio. Check mute, then click the cloud and choose **Retry mic**. This reopens the same device without changing the Mac’s default. Pick a different input there if needed. **Assistant → Voice check → Check input level** checks the chosen input locally for five seconds. **Assistant → Show microphone log in Finder** reveals the local event log. The log contains timings, numeric levels, device class and ID, echo status, caption length, task transitions, pause reasons, command kinds, speaker check time and reasons a turn was ignored. It omits audio, the words you say, typed text, pointer coordinates, window titles, voice references and screenshots.

**Dictate into draft** is separate from live listening. It uses the configured transcription service for an explicitly recorded clip. Choose **Ask** to run a clip or **Edit** to review it first.

## Keyboard shortcuts

Cloudy prefers the active app’s current keyboard equivalents automatically. A menu command can work even if you remapped its shortcut or the app has no special Cloudy integration. If two commands share a name, say the menu too. You can type a full path like **Arrange › Group**. The separators **>** and **->** work too.

| Ask Cloudy | What to expect |
|---|---|
| “Open the new tab” | In Chrome, Cloudy looks for the current New Tab binding. On a standard setup it sends ⌘T and checks the tab strip when available. |
| “Next tab” or “Previous tab” | Use the browser’s shortcut, normally ⇧⌘] or ⇧⌘[. |
| “Choose Group from the Arrange menu” | Find that enabled command in the current app, check its key assignment again and use it once. |
| “What is the keyboard shortcut for Orbit?” | If the focused app exposes a unique command and shortcut, read them back without pressing anything. |
| “Choose the Rectangle tool” | In an app exposing a matching tool, Cloudy chooses the menu entry. Bare letter keys are hints and never typed by the menu runner. |
| “Zoom in” | Use the active app’s live command where possible. A page’s own zoom controls may do something different. |
| “Put Chrome on the left half” | Use native window positioning and check the resulting frame. |
| “Underline the selected words” | Verify that the intended editor and selection are active before formatting. |

The screen agent can request a new menu search if a command is missing. Search only changes the next list for that window. Discovery can read up to eight levels. The screen agent also sees a short list of relevant menu commands and bindings while it works through a longer goal. It can use the menu directly when a key combination cannot be resolved on the current keyboard. Some apps draw their own controls, hide inactive menus or expose only part of a menu. If there is no usable keyboard or menu action, Cloudy can use a numbered control or its own pointer. Page content, selections and dialogs need visual context. Do not expect a universal shortcut for every action.

## Models and local inference

Open **Settings → Agents → Add model**. Choose a provider, enter its own key if needed, choose **Fetch models**, and select the exact model from the list. A nickname is optional. Confirm whether the model accepts images and select **Use for the main bar** if appropriate. The ordinary OpenAI key remains in General. Keys for additional hosted services have separate Keychain entries. An unavailable endpoint reports an error. Cloudy never silently sends its request to another provider.

* **On this Mac** works with a running OpenAI-compatible server. Presets include Ollama on port 11434, LM Studio on 1234 and llama.cpp on 8080. Choose a downloaded vision model such as a Qwen VL variant for the main bar. No Cloudy API key is needed for unauthenticated loopback servers. Cloudy does not install a server, download weights or start a model service. A local proxy can still forward requests. A model tagged as cloud may send content off this Mac.
* **Hosted** presets include OpenRouter, Gemini, Groq and DeepSeek. The custom option accepts a compatible HTTPS API base. The service needs a compatible model list and streaming Chat Completions. A model appearing in the list does not establish that it can handle images or follow the command format. Text-only models can work with accessible controls in an assigned window.
* Select a different main model between tasks with listening stopped. Changing model destinations separates conversation and journal context. Exact supported local actions stay local. The rest go to your selected model. There is no automatic handoff between two language models.

## Work while Cloudy works

1. Leave the target window open and unminimized. Open **Settings → Agents → Work in the background** and choose the window. Use refresh if it was opened recently.
2. Pick **Run with**, describe the task and choose **Run task**. Or choose **Use with main bar** to direct subsequent voice and typed instructions to that window. While pinned, a command never falls back to controlling your foreground app. Select **Use desktop** after the task to return the bar to normal.
3. Continue using a different app. Start another agent for a different app if desired. Up to four window sessions can run concurrently, with one per process. The menu bar shows the active count. Use **Pause**, **Resume**, **Update** or **Stop** in the task list. **Stop all** ends all window sessions.
4. In a pinned session say “pause”, “continue”, “go faster” or “actually, …” to steer the task. “After this, …” waits for it to end. An update interrupts unfinished actions. A command that already reached another app cannot be undone automatically.

Window agents use that window’s accessible controls and eligible menu commands. Vision models receive the selected window image and text. Text models get window text only. If the app exposes few accessible controls, Cloudy can also read words in that window on this Mac. Those words are for reading only. The target may be covered but must still be on screen. Switching into that same app, moving or closing its window, or requesting an unsupported operation can end the task. Background tasks cannot use global keyboard input, move your pointer, paste from your clipboard or take over a canvas that requires dragging. Use the foreground for those operations.

### Connect an MCP client

Open **Settings → Agents → Work in the background**. Choose one window, then **Connect MCP… → Create session**. In Window tasks, choose the copy icon beside that window (**Copy MCP configuration**). Paste the configuration into your MCP client’s local server settings. Keep the configuration private and Cloudy open. Each session grants access to its window’s picture, text and supported actions. Cloudy keeps its API credentials separate. Your client can send the window contents to its own service.

**To use several apps from one client**, create a session for each. Select **Connect 2 windows to one client…** (the number reflects your active shares), review the windows and choose **Copy combined configuration**. You can still use separate configurations instead. Only the sessions in the copied configuration are connected. Stop one at any time without stopping the others. Quitting a shared app frees its slot. Opening it again requires a new share and a fresh configuration.

The [single-window adapter](tools/cloudy-mcp) uses Python 3.9 or later. With Node 20 or newer in a supported location, the combined configuration runs the [bundled official SDK](tools/WindowMCP/server.mjs) and uses one tool list. Without Node, Cloudy includes independent Python entries in the same configuration. The apps do not need a separate HTTP service or an npm installation. Both adapters communicate over standard input and output.

The client calls **observe** to read a snapshot and **act** with the returned identifier and up to eight actions. In the combined SDK configuration, choose the same **app** on both calls. Each snapshot is specific to one window and expires after 45 seconds, another observation or use. Stop, app exit or the ten-minute session limit ends access. Requests to different apps can run in parallel. A second request for the same app waits for the first to finish in that client. Cancelling a waiting request removes it. A command already sent to an app can still take effect. See [actions and examples](tools/WindowMCP/README.md) and [third-party notices](tools/WindowMCP/CloudyWindowNotices.txt).

## Following movement

**Settings → Agents → Include recent motion** is off by default. Turn it on between foreground tasks to let Cloudy observe brief changes while working. A temporary screen-only stream samples at up to eight frames per second. The model can receive up to two earlier, smaller views with the fresh full-size view. This can increase image cost. There is no microphone or system audio in the motion stream, and no movie is saved. It begins after the first observation, cannot recover earlier events and can miss brief changes. It does not run for background window agents.

## What the agent sees

Simple installed-app commands can run locally. Each desktop agent step captures the active display and focused window again. It sends the request, a fresh picture, focused-window text, recent task outcomes and action feedback to your selected desktop model. Every step includes a picture even when the pixels match. On a continuous OpenAI connection the app can send just the changed accessibility rows. Cloudy excludes its own panels. Other apps on the same display may be visible. Secure input stops the task.

A small display symbol in the activity pill shows when desktop control is active. Click the cloud to see the current controls. The white stop control ends the session. Taking over with the mouse or keyboard pauses control and releases held input. Stopping cannot undo earlier actions.

The black, white-rimmed agent cursor flies from the Cloudy icon and rests at its last point. It returns after a minute without pointer activity. At **Instant** speed, Cloudy can deliver the action while the mark is still moving. App launches and keyboard shortcuts can happen without a flight. Cloudy sends pointer events to the target window, leaving the system pointer at your position. Some websites ignore hover before a real click or consult the physical button state during drags. A fresh observation checks whether the intended effect happened.

Drag an explanation by its text or grip to move it on the display or to a second monitor. Hover for copy, page and dismiss controls. Drawing marks remain click-through.

Supported apps can expose more accessibility information after an initial delay. Cloudy requests it per process, continues with the first image, and releases the request when the task ends or the foreground changes. It does not adjust system privacy preferences.

**Settings → General → Advanced model settings** has two limits. A desktop task can run for up to 100 steps or ten minutes. A background session also counts individual window operations against the configured limit. Retries do not consume additional steps. The optional per-launch call limit includes retries and resets on relaunch. API calls can be billed separately. **More local actions** is off by default. It adds exact menu actions without a binding, basic drawing and extra screen tools. Live shortcuts are already preferred.

## Try it

| Request | Expected behavior |
|---|---|
| “Open webcam” | Launch Photo Booth. Camera permission belongs to the camera app. |
| “Open Notes and write a shopping list” | Open Notes, create a new note, enter the list and check it on screen. |
| “Play chess and win” | In a practice game, continue from the current position and check each turn. A win is not guaranteed. |
| “Draw a star” | A model-generated path appears on the display. Dismiss clears the overlay. |
| “In Chrome, open a new tab” | Use the focused browser and its keyboard shortcut. |
| “Underline the selected words” | In an editor that supports formatting, use its underline command. |
| “Underline that heading on screen without editing” | Draw a line over the display. |
| “Open Chrome and switch to my River profile” | Inspect visible profile choices, select the exact existing match and check the updated window. An ambiguous or unavailable profile should leave you in control. |
| “Explain this diagram” | Use the current display, then draw labels and lines or answer over the screen. |

Use **Screen access** in the composer to check permissions. If a picture cannot be obtained, the agent stops. A captured frame is evidence for that step only. Cloudy parses complete command lines as they arrive. A partial line cannot trigger an action. An invalid batch, interruption or delivery failure skips unexecuted commands.

## Storage and limits

Cloudy stores encrypted task checkpoints, notes and action receipts under the local profile in Application Support. Its independent encryption key and the API credential are separate Keychain entries. The journal does not retain screenshot files or audio. A paused task cannot replay inputs on relaunch. A full task-management interface, migrations and all history filters remain open.
