# Cloudy on your Mac

Open Cloudy after following the [install guide](README.md#install-cloudy). The bar says **Talk or type**, or names the window you pinned. Press Return to submit a typed task. With a live recognizer selected, tap the mic once to start hands-free voice. Cloudy keeps an existing draft aside until the voice session ends.

## First launch

**Using the DMG?** The [Apple silicon preview](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3) runs on macOS 26 or later. Drag Cloudy into Applications, eject the image and open that copy. Apple hasn’t verified this preview. macOS blocked it in our install check. If macOS blocks it, see [Apple’s guidance](https://support.apple.com/en-us/102445) or use the developer build below. Keep Cloudy open for global shortcuts. Only the developer build includes the optional login helper.

Open **Cloudy → Welcome and practice…**. To preview the interface without a model or microphone, choose **Practice → Try an example**. For real requests, choose **Model** and check the **Main bar** line to see which planner is active. To change it later, finish active jobs, stop listening and open **Settings → Agents → Models**.

| Choice | What happens |
| --- | --- |
| ChatGPT plan | When **ChatGPT signed in** appears, click **ChatGPT plan** and look for **Codex in use**. Requests and applicable screen context go to OpenAI under your plan limits. There is no API fallback for planning. |
| Fully local | Open **Fully local** and click **Download Qwen and Stockfish · 1.05 GB** on a fresh setup. For offline use, check that the main bar names the built-in Qwen model. A custom server on this Mac can forward requests. |
| OpenAI API key | From a local setup, choose **OpenAI API key → Use for main bar**. This turns off **Local only**. Enter your key, click **Test**, then **Save** after the test passes. The test contacts OpenAI to check model access. Cloudy saves the key in Keychain. |
| Other providers | Connect a [compatible server](#other-providers). Fetch the model list or enter an exact model ID. The main bar requires a model that accepts images. |

**Check speech separately.** Leaving **Local only** resets recognition and replies to this Mac. If hosted access is already enabled, switching to Codex preserves any active **GPT Live · API** and **GPT Realtime · API** choices. Both use an OpenAI API key and incur charges outside your ChatGPT plan. Check **Settings → Voice → Listen with** and, if spoken replies are on, **Reply voice** before using the mic.

With **ChatGPT plan** selected, open **Settings → General → Codex model**. You can also change it under **Welcome → Model** and **Agents → Models**. Keep **Account default** or choose one of the text-and-image models reported by the CLI. Use the refresh button after a CLI or plan change.

If Codex shows signed out, sign in with ChatGPT through Codex or run `codex login` with the CLI installed. Return to **Welcome → Model** and click **Check again**. An API-key login does not qualify for **ChatGPT plan**. [OpenAI authentication](https://developers.openai.com/codex/auth/) · [Codex app-server](https://developers.openai.com/codex/app-server/)

**Desktop permissions.** For foreground control, even when typing, review **Welcome → Permissions**. Allow **Screen recording**, **Accessibility**, **Control the pointer and keyboard** and **Input monitoring**. macOS groups pointer and keyboard control under Accessibility. Live voice also requires **Microphone** under **Welcome → Voice**. Revisit these checks in **Settings → Permissions**.

## Smart routing

1. Install built-in Qwen in **Settings → Agents → Models → Fully local**. If it is already installed, keep that copy.
2. Choose a hosted main model for harder tasks. Use your signed-in ChatGPT plan through Codex, the OpenAI API, or another hosted model with image support.
3. Turn on **Smart routing** in **Models** between tasks. Each profile has its own switch. Your main planner and voice settings stay selected.

Cloudy checks for an exact shortcut, window command or control first. A request like `Type "Check tickets" into Body` can run and verify locally in a background window with a single matching empty field. A warm Qwen can handle a short launch request, a shortcut question or a choice among named controls. A choice must match what Cloudy can verify on the Mac.

If Qwen is still starting, times out or gives an uncertain answer, the selected main planner can take over. Visual questions, multi-step changes and confirmation of some actions may send your request, screenshots and window text to that provider. Smart routing does not start downloads, select a different hosted model or switch a Codex subscription to a paid API. API usage depends on the provider you selected. An explicitly configured request-only helper yields to built-in Qwen while Smart routing is active.

For offline work, enable **Local only**. Use on-device speech input and replies too. Smart routing stays inactive while this setting is on.

## Choose a work mode

Stop listening and finish active tasks, then open **Welcome → Work mode** or **Settings → General → How Cloudy helps**.

- **Automatic** is the default for new setups. It handles ordinary desktop requests and sends supported jobs to a separate window. Try “Play chess while I work”. You can also name a unique inactive app, for example “Open a new tab in Chrome”. It needs one eligible window. A desktop request can share the active display and focused window text with the planner. Moving your mouse or typing interrupts desktop control. An independent window job can continue.
- **Background** keeps window tasks separate. Name the open app or pick its window in **Agents → Background**. Keep it on the current desktop. When several windows match, choose one. Up to four processes can work at once. Tabs in one process cannot act as independent jobs. Native launches and some shortcuts can change focus. Choose Private for a hard window boundary.
- **Guide** reads a current display screenshot and accessibility text, then gives advice and can point. You do the clicking and typing. The model can use the last six questions and answers, kept in memory for this destination. Stop or change destination to clear them.
- **Private** requires an explicit window. Cloudy captures only that window and its accessibility rows, excluding the rest of the desktop and application-wide menus. A hosted planner still receives the selected content. Losing the target stops the job. Choose it again after a restart. Additional windows and MCP sharing require leaving Private.

Tap your open shortcut to show the composer. Hold for at least 200 ms, wait for the microphone indicator, speak and release to submit. Control Space is the preferred shortcut. Check **Welcome → Shortcuts** for the binding registered on this Mac. If another app owns it, try Control Shift Space. For a longer conversation, click the mic. Press Escape twice within one second to stop Cloudy’s tasks, including background jobs and MCP sessions. Global detection requires macOS keyboard monitoring permission.

[Planner and desktop benchmark](BENCHMARKS.md) · [Setup details](docs/local-setup.md)

## Using voice for several tasks

If the level bars move but no task starts, stop listening and wait for the main bar to be idle. Then open **Cloudy → Recent Activity…**. Cloudy hides this menu item during live listening and active desktop work. Voice entries can show **No clear words**, **Voice didn’t match**, **Voice match uncertain** or **Not sure it was for me**. They contain status and counts for this session and omit your words and screenshots.

1. Tap the mic once and look for the moving level bars. If you pause after “Cloudy, click”, finish the request with a target like “the blue button”. Cloudy now tracks each phrase by where it starts and ends in the microphone stream. A delayed caption for an earlier phrase should leave the next phrase active. Speak normally. Cloudy uses one recognition source per turn. A partial caption can hold an action while you finish speaking. Only a final caption starts a task. A later server transcript cannot cancel or restart that task.
2. “Open Notes and…” keeps the sentence open. “And win the match” can update a running goal. Say “After this, open Notes” to save the next task quietly. One task controls the desktop at a time. Independent window agents can keep working in other apps.
3. “Go faster” or “Slow down” adjusts the current task’s input pacing and the guidance on the next model step. It keeps the selected service tier. “Close it and open Chrome” interrupts the current goal, resolves “it” from the earlier app and the fresh screen, and runs ahead of explicit later tasks. A fresh direct voice request also takes priority when a task is paused or has made progress, even before the current batch finishes. To wait, say “After this, open Notes”. Rapid requests received before work starts keep their order.
4. “Stop” cancels the current task. “Stop everything” clears pending work too. “Stop listening” ends the voice session. Say “Hold on” to pause and “Continue” to resume from the saved goal and recent actions.
5. Click the cloud for microphone and current task controls. You can change the device there or in **Settings → Voice → Microphone**. Automatic prefers the built-in input. The mic panel shows **Echo cancellation on** or **Direct input**. Stopping removes the recording tap. Cloudy closes direct input when you stop. A stopped echo-cancelled built-in engine can be reused until the Mac sleeps, the audio route changes, or Cloudy quits.
6. Open the cloud during a session to see which microphone and voice mode are in use. The **Require “Cloudy”** switch also lives here.

### Choose how Cloudy listens

Open **Settings → Voice → Listen with** while the mic is off. Voice recognition and task planning are separate choices.

* **Automatic** uses installed Parakeet when **Preferred language** is English. Otherwise it uses Apple Speech. **Mac language** follows your Mac’s current locale.
* **Parakeet v3** runs locally and recognizes English and 24 other European languages without a fixed language setting. It does not support Hindi. A 400 ms audio buffer preserves soft words before speech detection.
* **Faster starts.** After you grant microphone access, showing the bar or hovering over the mic can prepare local speech models. Recording starts only when you ask. With local recognition and spoken replies off, the built-in mic uses direct input unless an echo-cancelled input is already ready. Direct input can pick up more background sound. Spoken replies, GPT Live and external mics still request echo cancellation and may take longer to start. Parakeet can keep one decoder ready for up to a minute. The mic stops at release. Every hold starts a fresh caption stream. The emergency stop (press **Esc** twice with Input Monitoring on), hiding or quitting Cloudy, and changing the recognizer clear the idle worker. Cancelled or failed recordings are never returned to standby.
* **Apple Speech** uses speech or dictation models installed in macOS. Check the language shown under **Preferred language**. If the requested language is unavailable, Cloudy can fall back to installed English. Choose another installed language or install the one you want in macOS before going offline.
* **GPT Live · API** streams detected speech, potentially including other people, to OpenAI before speaker filtering. It requires confirmation and a separately billed OpenAI API key. Private mode limits screen sharing only. **Local only** disables hosted speech.
* **Recorded clip · API** switches the mic to individual recordings. It is available when hosted access is enabled and the main bar uses a planner other than Codex. Tapping the mic again or releasing the held shortcut sends the recording to OpenAI for billed transcription and can submit the task. Press Escape to discard the recording.

**Optional local transcription.** You can skip this if you use Apple Speech. To add [Parakeet](tools/local-speech/NOTICE.md) to the DMG copy, install Python 3.12 and `uv` first. Run these commands after moving Cloudy to Applications. The first downloads the runtime and model to `~/Library/Application Support/Cloudy/LocalSpeech`. The second checks the installation. Reopen Cloudy after it passes.

```sh
python3 -IB /Applications/Cloudy.app/Contents/Resources/setup-local-speech --download
python3 -IB /Applications/Cloudy.app/Contents/Resources/setup-local-speech --check
```

For a developer build, have Python 3.12 and `uv` installed first. Run these commands from the project root. The first needs internet access to fetch missing model files and packages. The verified runtime and model used about 750 MiB, plus temporary download space.

```sh
tools/setup-local-speech --download
tools/setup-local-speech --check
```

Keep `Build/LocalSpeech` next to `Build/Cloudy.app` and reopen the app. The offline check verifies the files and starts the recognizer without recording audio. If **Parakeet v3 · Missing** appears, check that you opened the copy beside `LocalSpeech`.

A complete short command can end after 295 ms of quiet. Dictation, an unfinished request, or a long stretch without a new caption can wait 1.25 seconds so you can take a breath. For a quick check, say “Open Notes and”, pause for one second, then say “write a shopping list”. Look for one task with both parts.

**If the mic seems quiet**, watch the level bars as you speak. If they stay flat, check the input device and the input level in macOS Sound settings. If the bars move and no words appear, stop listening and check **Settings → Voice → Listen with**. For **Automatic** or **Apple Speech**, also check **Preferred language**. The input level alone cannot tell who spoke.

If you see **Voice match uncertain**, Cloudy couldn’t confidently match the whole request to one speaker. This can happen when your tone changes, even if you’re alone. Move closer to the microphone and try again as soon as the bar says **Listening**. You only need to say “Cloudy” if **Require “Cloudy” before requests** is on.

**Voice didn’t match** means the speaker check failed. **Didn’t catch that** means Cloudy got no clear words. If input stalls, Cloudy tries to reconnect to the same microphone.

If Cloudy shows **Missed part. Repeat the request.**, say the whole request again. You can start with “Cloudy” right away. When Cloudy asks a question, a missed answer leaves the question open for another try. You can switch between typing, holding the shortcut and hands-free voice. Say “Cancel” to clear the pending action.

For a long instruction in a noisy room, hold the shortcut until you finish. A hold tells Cloudy you are speaking to it. If you saved a voice, the speaker check still applies. Select **Guest for one session** to let another person try it without replacing your saved voice.

### Finish a long request

If Parakeet returns an empty result for part of a long request, Cloudy retries the same piece locally once with a short quiet margin. The retry needs speech in that piece. If a piece is still missing, repeat the request. Cloudy will not join fragments across the missing words.

With hands-free Parakeet, **Finish** can appear after an accepted caption has been active for about two seconds. Click it once when you finish speaking, especially in a room with steady background sound. Cloudy drains the last audio and checks the final words. Listening stays on for the next request. If the final is empty, repeat the request. Cloudy does not run a partial caption as if it were complete.

If a typed task fails, its draft comes back. An independent spoken request can still run. A short follow-up like “again” needs the same focused target. If you switch windows or fields, say what to do in the new one.

### Hearing Cloudy’s replies

Spoken replies are off by default. In **Settings → Voice**, turn on **Speak brief replies** and choose **System voice** under **Reply voice**. Cloudy prepares the Mac voice in the background when live listening begins. The first reply can still take a moment. With hosted access enabled, **GPT Realtime · API** sends brief reply text to OpenAI and is billed separately. If it is unavailable, Cloudy can use **System voice**.

For either **GPT Live · API** or **GPT Realtime · API**, confirm **Use paid API**. If there is no saved OpenAI key, choose **Add key** in Voice, enter the key, click **Test**, then **Save**. You can do this with **ChatGPT plan** selected.

## In a shared office

For the best separation, stop listening, open **Settings → Voice → Learn my voice** and read the three lines in a quiet spot using your normal microphone. Tap **Start reading** before each line and wait for **Speak now**. Each reading ends in five seconds. A short or inconsistent reading can be repeated. Choose **Save my voice** to keep a single numerical voice reference in this Mac’s Keychain for this profile. The setup never submits a task, saves audio or sends a sample to an online service. **Cancel** discards unfinished setup. **Forget my voice** deletes the saved reference.

If you often whisper, keep your normal profile and choose **Settings → Voice → Learn my whisper**. Tap **Start reading** for each phrase. Wait for **Whisper now**, then whisper at your usual distance from the mic. Select **Save my whisper** after all three. Cloudy compares a request with your usual voice first. If that fails, it can try your whisper reference on this Mac. **Forget whisper** removes just that reference. **Forget my voice** removes both.

A moving level bar means the mic is receiving sound. **Voice didn’t match** means Cloudy couldn’t match the speaker. **No clear words** means it had no usable transcript. Changing the transcription model alone cannot fix a speaker mismatch.

If someone else is using this Mac, choose **Settings → Voice → Guest for one session** after saving your voice. Or open the cloud between tasks and enable **Guest for this session**. The first clear guest instruction sets the temporary reference. Stopping listening restores the saved reference. A speaker change clears the short conversation context.

Without setup, Cloudy uses the first clear, complete instruction long enough to compare as its reference for that microphone session. Someone else can be first. In Preview 3, end and restart listening if the wrong voice was picked.

**Development build.** If the mic level moves but you see **Voice didn’t match**, wait for the current task to finish. Open the cloud or **Settings → Voice** and click **Relearn voice**. Say a clear request in your normal voice. This clears the temporary speaker match and recent conversation while keeping the microphone open. The button is only available for an automatic session voice. Saved voices and guest sessions use their own controls.

After another clear request from the same speaker, Cloudy can use both voice samples to check a change in tone. It keeps only the comparison values in memory for that microphone session. Both ends of the next request and the whole request must match both samples for this to work. Changing devices clears the temporary values. A saved voice remains available.

Voice matching and intent are separate. A local language check can ignore questions or remarks addressed to a colleague. It works best in English. If two people could say the same command, turn on **Require “Cloudy” before requests** and say “Cloudy, open the new tab.” This also helps when you’re giving another person instructions. You can still say “Stop listening” to turn the mic off. The filter can miss short phrases and cannot reliably separate voices speaking over one another. It is unsuitable for authentication.

**No mic signal** means Cloudy is receiving little or no audio. Check mute, then click the cloud and choose **Retry mic**. This reopens the same device without changing the Mac’s default. Pick a different input there if needed. **Assistant → Voice check → Check input level** checks the chosen input locally for five seconds. **Assistant → Show microphone log in Finder** reveals the local event log. The log contains timings, numeric levels, device class and ID, echo status, caption length, task transitions, pause reasons, command kinds, speaker check time and reasons a turn was ignored. It omits audio, the words you say, typed text, pointer coordinates, window titles, voice references and screenshots.

**Assistant → Dictate into draft** records one clip even if you normally use local recognition. The command is hidden with **Local only** or **ChatGPT plan** selected. Both **Edit** and **Ask** send the recording to OpenAI for billed transcription using your OpenAI API key. **Edit** puts the transcript in the bar for review. **Ask**, when available, submits it as a task. Choose **Discard** to cancel without uploading.

## Keyboard shortcuts

Cloudy prefers the active app’s current keyboard equivalents automatically. A menu command can work even if you remapped its shortcut or the app has no special Cloudy integration. If two commands share a name, say the menu too. You can type a full path like **Arrange › Group**. The separators **>** and **->** work too.

| Ask Cloudy | What to expect |
|---|---|
| “Open the new tab” | Make Chrome the active browser. Cloudy invokes New Tab through the menu or shortcut and checks the tab strip when available. |
| “Next tab” or “Previous tab” | Use the browser’s shortcut, normally ⇧⌘] or ⇧⌘[. |
| “Choose Group from the Arrange menu” | Find that enabled command in the current app, check its key assignment again and use it once. |
| “What is the keyboard shortcut for Orbit?” | If the focused app exposes a unique command and shortcut, read them back without pressing anything. |
| “Choose the Rectangle tool” | In an app exposing a matching tool, Cloudy chooses the menu entry. Bare letter keys are hints and never typed by the menu runner. |
| “Zoom in” | Use the active app’s live command where possible. A page’s own zoom controls may do something different. |
| “Put Chrome on the left half” | Use native window positioning and check the resulting frame. |
| “Underline the selected words” | Verify that the intended editor and selection are active before formatting. |

The screen agent can request a new menu search if a command is missing. Search only changes the next list for that window. Discovery can read up to eight levels. The screen agent also sees a short list of relevant menu commands and bindings while it works through a longer goal. It can use the menu directly when a key combination cannot be resolved on the current keyboard. Some apps draw their own controls, hide inactive menus or expose only part of a menu. If there is no usable keyboard or menu action, Cloudy can use a numbered control or its own pointer. Page content, selections and dialogs need visual context. Do not expect a universal shortcut for every action.

## Models and local inference

Open **Settings → Agents → Models → Fully local**. Expand **Advanced model settings** on the Models tab to see the **Local only** switch and **Main bar** picker. Cloudy starts the selected built-in model automatically. A missing or stalled local model produces a setup message or error. There is no paid fallback.

1. Click **Download Qwen and Stockfish · 1.05 GB** on a fresh setup. If one component is already installed, the button offers only the missing one. The download requires internet access. The DMG copy keeps the files in `~/Library/Application Support/Cloudy/LocalModels`. For the Terminal build, keep `Build/LocalModels` beside the app. The [local setup guide](docs/local-setup.md) also covers verification and the optional second model.
2. Stop listening and finish running tasks before switching **Main bar**. **Qwen3.5 0.8B · On this Mac** is the default. The optional **Qwen3.5 0.8B · Uncensored** community model has a separate installer for developer builds. Both take text and images and use 8-bit weights. The switch changes planning. Parakeet or Apple Speech handles local voice recognition. Stockfish handles supported Apple Chess games.
3. To try the built-in model offline, confirm **Qwen3.5 0.8B · On this Mac** and **Local only**. In **Guide**, open a sample document and type “Where do I change the font?” Check the answer against the app. A menu shortcut alone can succeed without calling the model. Websites and connected apps may still need internet access. See [measured results and limits](BENCHMARKS.md).
4. Turning off **Local only** allows hosted providers and keeps the current local planner selected. Choose the planner you want and confirm the **Main bar** line before sending a request.

### If the local model will not start

In **Settings → Agents → Models** choose the built-in Qwen model. Let active work finish and stop listening. If Cloudy offers a repair, use it to verify the installation and restore missing files. It downloads only the model components that need replacing. If the files are intact, check whether another local server is already using the same port. If the message mentions task storage, unlock the login Keychain or turn off **Save task history** for the next request. Voice matching and provider credentials still use the Keychain independently.

### Other providers

Open **Settings → Agents → Models**. Finish active work and stop listening before adding or switching models.

* **Local server.** Start the server and load a model first. Under **Fully local**, choose **Add a local model…**. Presets include Ollama on port 11434, LM Studio on 1234 and llama.cpp on 8080. For **Other compatible service**, enter an HTTP base such as `http://127.0.0.1:11434/v1`. Cloudy accepts only `127.0.0.1` or `[::1]` with an explicit port for local HTTP. It rejects `localhost` and sends no API key to loopback servers. The server must accept unauthenticated requests. Check that the server and model run locally, since either can forward requests.
* **Hosted service.** Choose **Other providers**, click **Allow hosted providers** if prompted, then **Add model…**. Select OpenRouter, Gemini, Groq, DeepSeek or **Other compatible service** for a custom HTTPS base. Check the destination before entering that provider’s key. Cloudy stores each hosted profile’s key separately in Keychain.
* **OpenAI API planner.** Choose **OpenAI API key → Use for main bar**. While this planner is selected, **Settings → General** shows **API key** and **Model**. Use **Add key** or **Manage** to test and save a key.

For a compatible server, use **Fetch models** or enter the exact model ID directly. The base URL should omit `/chat/completions`. Cloudy appends that path for streaming requests and uses `/models` for discovery. A model list is optional. Check **Model accepts images** only for a vision model. To make it the desktop planner, enable **Use for the main bar** before clicking **Save**. For text-only models, use **Agents → Background → Run with** and choose a window with accessible controls.

With a hosted main model and an eligible local profile, open **Models → Advanced model settings → Small actions on this Mac → Local helper**. The helper receives only the short request. It can identify a shortcut lookup, an app to open or a window layout. If it is uncertain, needs the screen or takes longer than 450 ms, the main model can receive the task and screen context and may incur a charge. Select **Built-in only** to turn the helper off.

## Work while Cloudy works

For the local chess demo, install Stockfish using **Fully local**, then start a standard game against the computer in Apple Chess with English labels. Leave the board open, switch to another app and ask “Play chess and win” in **Automatic**. For another open app, name it and say “in the background”. Cloudy needs one identifiable document window and controls it can reach through macOS Accessibility. Two hidden tabs in the same browser process cannot run as independent agents.

In Automatic, say “Go faster” during local Apple Chess to shorten the search budget and check sooner for an opponent move. Say “After this, open Notes” to wait for that game, or “Also open Notes” to start another request now. If Chess is in a different Space, bring its board to the current desktop. Other apps can cover it while it plays.

To check progress, open **Settings → Agents → Background → Window tasks**. For Apple Chess, look for the number of verified moves and the latest two squares. An agent step can be a wait or an attempted move. The move count rises only when the source is empty and the expected piece appears at the destination. “Waiting for the computer’s move” means Cloudy is checking the board locally. Automatic turn detection uses the English title of a computer game. A completed task alone does not establish a win. Confirm the result in Chess.

1. Use **Automatic** or **Background** under **Settings → General → How Cloudy helps**. Leave the target window open and unminimized. Open **Settings → Agents → Background** and choose the window. Use refresh if it was opened recently.
2. Pick a model under **Run with**. For voice control, select a vision model and choose **Use with main bar** while the window is still selected. Then describe the task and click **Run task**. This lets you say “Pause”, “Resume” or “After this, describe the button”. The follow-up runs in that window when the first task succeeds. Tasks started solely from Settings have their own controls under **Window tasks**. While pinned, a command never falls back to controlling your foreground app. Select **Use desktop** after the task to return the bar to normal.
3. Continue using a different app. Start another agent for a different app if desired. Up to four window sessions can run concurrently, with one per process. The menu bar shows the active count. Use **Pause**, **Resume**, **Update** or **Stop** in the task list. **Stop all** ends all window sessions.
4. In a pinned session say “pause”, “continue”, “go faster” or “actually, …” to steer the task. “After this, …” waits for it to end. An update interrupts unfinished actions. A command that already reached another app cannot be undone automatically.

Window agents use that window’s accessible controls and eligible menu commands. Vision models receive the selected window image and text. Text models get window text only. If the app exposes few accessible controls, Cloudy can also read words in that window on this Mac. Those words are for reading only. The target may be covered but must still be on screen. Switching into that same app, moving or closing its window, or requesting an unsupported operation can end the task. Background tasks cannot use global keyboard input, move your pointer, paste from your clipboard or take over a canvas that requires dragging. Use the foreground for those operations.

### Connect an MCP client

The preview checks the Python supplied by Apple’s Command Line Tools or Xcode. If it’s unavailable, Cloudy explains what’s missing. Choose **Check again** once the tools are installed and selected. Node alone cannot run the adapters.

Use **Automatic** or **Background** under **Settings → General → How Cloudy helps**. Open **Settings → Agents → MCP**. Choose one window, then **Connect MCP… → Create session**. In Window tasks, choose the copy icon beside that window (**Copy MCP configuration**). Paste the configuration into your MCP client’s local server settings. Keep the configuration private and Cloudy open. Each session grants access to its window’s picture, text and supported actions. Cloudy keeps its API credentials separate. Your client can send the window contents to its own service even with **Local only** enabled.

**To use several apps from one client**, create a session for each. Select **Connect 2 windows to one client…** (the number reflects your active shares), review the windows and choose **Copy combined configuration**. You can still use separate configurations instead. Only the sessions in the copied configuration are connected. Stop one at any time without stopping the others. Quitting a shared app frees its slot. Opening it again requires a new share and a fresh configuration.

The [single-window adapter](tools/cloudy-mcp) uses Python 3.9 or later. With Node 20 or newer in a supported location, the combined configuration runs the [bundled official SDK](tools/WindowMCP/server.mjs) and uses one tool list. Without Node, Cloudy includes independent Python entries in the same configuration. The apps do not need a separate HTTP service or an npm installation. Both adapters communicate over standard input and output.

The client calls **observe** to read a snapshot and **act** with the returned identifier and up to eight actions. In the combined SDK configuration, choose the same **app** on both calls. Each snapshot is specific to one window and expires after 45 seconds, another observation or use. Stop, app exit or the ten-minute session limit ends access. Requests to different apps can run in parallel. A second request for the same app waits for the first to finish in that client. Cancelling a waiting request removes it. A command already sent to an app can still take effect. See [actions and examples](tools/WindowMCP/README.md) and [third-party notices](tools/WindowMCP/CloudyWindowNotices.txt).

**If an action fails**, read the response before trying again. A refusal means no change was acknowledged. A partial result means at least one action was acknowledged before the batch failed. An uncertain result means the app may already have acted. Call **observe** again and check what actually changed. Replay only the remaining work. Clients can read the state and available counts in `_meta.cloudyAction`. Wait steps do not count as changes.

## Following movement

**Settings → Agents → Models → Include recent motion** is off by default. Turn it on between foreground tasks with the main bar unpinned. A temporary screen-only stream samples at up to eight frames per second. The model can receive up to two earlier, smaller views with the fresh full-size view. This can increase image cost. There is no microphone or system audio in the motion stream, and no movie is saved. It begins after the first observation, cannot recover earlier events and can miss brief changes. It does not run for background window agents.

## What the agent sees

Simple installed-app commands and supported shortcuts can run without a model call. When the desktop planner needs to decide what to do next, it receives the request, a fresh picture of the active display, focused-window text and available task feedback. The picture can include other apps on the same display, even when the pixels match the previous step. Cloudy excludes its own panels. On a continuous OpenAI connection the app can send just the changed accessibility rows alongside the picture. Secure input stops the task.

A small display symbol in the activity pill shows when desktop control is active. Click the cloud to see the current controls. The white stop control ends the session. Taking over with the mouse or keyboard pauses control and releases held input. Stopping cannot undo earlier actions.

The black, white-rimmed agent cursor flies from the Cloudy icon and rests at its last point. It returns after a minute without pointer activity. At **Instant** speed, Cloudy can deliver the action while the mark is still moving. App launches and keyboard shortcuts can happen without a flight. Cloudy sends pointer events to the target window, leaving the system pointer at your position. Some websites ignore hover before a real click or consult the physical button state during drags. A fresh observation checks whether the intended effect happened.

Drag an explanation by its text or grip to move it on the display or to a second monitor. Hover for copy, page and dismiss controls. Drawing marks remain click-through.

Supported apps can expose more accessibility information after an initial delay. Cloudy requests it per process, continues with the first image, and releases the request when the task ends or the foreground changes. It does not adjust system privacy preferences.

Open **Settings → General → Advanced model settings** to adjust task limits and local actions.

* **Maximum steps per task** allows up to 100 steps. Desktop tasks have a ten-minute limit. A background session also counts individual window operations against the configured limit.
* **Agent calls this launch** appears when hosted access is enabled and the main bar is using a planner other than Codex. It counts hosted API planner requests, including retries, and resets to **Unlimited** on relaunch. It does not cap Codex plan usage, local inference or speech API charges.
* **More local actions** is off by default. It adds exact menu actions without a binding, basic drawing and extra screen tools. Live shortcuts are already preferred.

## Try it

| Request | Expected behavior |
|---|---|
| “Move this window to the other display” | Move and center the active window when there is exactly one other extended display. If you restrict Cloudy to one display, turn that setting off before asking. |
| “Move this window back to the main display” | Use the primary display. If the window is already there, leave it alone. |
| “Make this window smaller” | Reduce width and height to 80% and keep the center where possible. Apps can impose minimum sizes. Say “window” to distinguish this from making text smaller. |
| “Open webcam” | Launch Photo Booth. Camera permission belongs to the camera app. |
| “Open Notes and write a shopping list” | Open Notes, create a new note, enter the list and check it on screen. |
| “Play chess and win” | With [Stockfish and a supported Apple Chess game](#work-while-cloudy-works), continue from the current position and check each turn. A win is not guaranteed. |
| “Draw a star” | A model-generated path appears on the display. Dismiss clears the overlay. |
| “Open a new tab in Chrome” | In Automatic, Cloudy uses the menu or shortcut when Chrome is in front. With one eligible inactive Chrome window, Cloudy can use its menu in the background. |
| “Underline the selected words” | In an editor that supports formatting, use its underline command. |
| “Underline that heading on screen without editing” | Draw a line over the display. |
| “Open Chrome and switch to my River profile” | Inspect visible profile choices, select the exact existing match and check the updated window. An ambiguous or unavailable profile should leave you in control. |
| “Explain this diagram” | Use the current display, then draw labels and lines or answer over the screen. |

Use **Screen access** in the composer to check permissions. If a picture cannot be obtained, the agent stops. A captured frame is evidence for that step only. Cloudy parses complete command lines as they arrive. A partial line cannot trigger an action. An invalid batch, interruption or delivery failure skips unexecuted commands.

## Storage and limits

**Save task history** under **Settings → General → Advanced model settings** is on by default. Turn it off before a new foreground request to keep that task’s journal in memory. Notes then last only for the run, and Cloudy leaves any earlier saved history untouched. The switch does not change your planner, speech provider or saved speaker settings.

When history is on, Cloudy stores encrypted task checkpoints, notes and action receipts under the local profile in Application Support. Its independent encryption key and the API credential are separate Keychain entries. The journal does not retain screenshot files or audio. A paused task cannot replay inputs on relaunch. A full task-management interface, migrations and all history filters remain open.

## Build from a source copy

Use an Apple silicon Mac with macOS 26 or later, Apple Command Line Tools, Swift 6.2 or later and Python 3.9 or later. Extract the source ZIP and open Terminal in the folder containing `Package.swift` and `tools`.

Fetch the speaker-matching model and its notices, then verify the project. The first command downloads missing or mismatched files from Hugging Face. The signed build checks these files even if you plan to type.

```sh
python3 -IB tools/fetch_speaker_model.py --fetch
python3 -IB tools/verify_project.py
```

Create `Configuration/Team.local.xcconfig` containing `DEVELOPMENT_TEAM = YOUR_TEAM_ID`. Replace `YOUR_TEAM_ID` with your ten-character Apple team ID. The Terminal build requires exactly one valid Apple Development signing identity on the Mac. Its team must match the file. Quit any running copy of Cloudy, then build the app and its embedded helper.

```sh
tools/build-app --release
```

Once verification succeeds, open `Build/Cloudy.app`. Keep this copy in the project so it can find the model installer and the adjacent `LocalModels` and `LocalSpeech` folders. The [local model setup](#models-and-local-inference) and [optional Parakeet setup](#choose-how-cloudy-listens) are separate downloads.

**Optional developer checks.** Run these from the same folder. The last command also needs Node 20 or later on your path.

```sh
DEVELOPER_DIR=/Library/Developer/CommandLineTools tools/swift-local test --jobs 4 --scratch-path .build/Checks -c debug
python3 -IB tools/test_cloudy_mcp.py
python3 -IB tools/test_window_group.py
```
