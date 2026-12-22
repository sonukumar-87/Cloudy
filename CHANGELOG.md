# Cloudy releases

## Unreleased

- On Windows and Linux X11, **Press Tab twice, then Enter** and counted arrows or zoom steps run locally. Stop or a window switch interrupts the sequence. The entire request is limited to eight local actions.
- With images enabled, **Guide** can point to a visible control without clicking it. **Circle my cursor** draws a local ring for three seconds without sharing an image. On Wayland, Guide keeps its text directions.
- Drawing and clearing no longer minimize the portable app. When a request includes a drawing and another action, Cloudy waits for the drawing before continuing.
- On Windows and Linux X11, a window switch during a drawing stops the next keystroke. If a drawing fails before the new app opens, queued text waits for review. Guide hides its ring if another window takes over the target pixel.
- On X11, clicks and scrolling skip gaps between offset monitors when the display server reports the layout.
- The Windows and Linux OpenAI and OpenRouter planners can reuse a connection within one task. This avoids repeated setup when the server keeps the connection open. It does not change the number of model calls.
- Windows test builds now carry Cloudy’s product and preview version in Explorer. Linux package checks verify that the X11 marker can load.

- Mac, Windows and Linux can pick up the next voice command when a quiet room becomes noisy again. On Windows and Linux, releasing F8 during the first part of a short command preserves speech that reached the minimum duration.
- On Windows and Linux X11, a new request uses the current browser even when the previous request just opened a different one.
- On Windows, **New window** in Notepad and VS Code requests a separate window. A tool palette or popup no longer counts as the new document.
- On Linux X11, **Open the browser** waits for the selected browser before sending follow-up shortcuts. Opening a terminal can complete without making it a target for typing. Background editing checks for a native X11 session.
- On both desktops, visual clicks and scrolling recheck where the window was when the image was captured. If it moved or resized, Cloudy stops before sending the next input.
- On Mac, Cloudy handles a brief gap in focus as the composer closes. Follow-up commands that depend on a browser opening require a verified handoff, and a tab opened in the background cannot authorize a relative shortcut in your foreground browser.
- If one site fails to open on Mac, a later successful browser request keeps its own queued shortcuts. For example, a failed Safari visit no longer drops a zoom command meant for a new Chrome page.
- Mac Background checks that the requested checkbox and its intended state match before acting or reporting success.

- On Mac, Windows and Linux, “Open the browser and search for NASA satellite photos” now goes straight to the default browser. Cloudy skips the planner and screen capture for this request. The browser still sends the query to the search service.
- On Mac, speech recognition keeps the beginning of a word across a brief dip in volume. A pause between commands still starts a fresh turn.
- In Mac Background mode, the planner can request a specific checkbox state. Cloudy checks the setting before acting, skips a redundant click and verifies the result on the same control.
- Windows and Linux X11 recheck the window, focused control and Stop signal just before sending input. Clicks and scrolling also check for a moved or obscured target. Windows releases the mouse if the system accepts only the first half of a click.
- On Windows and Linux, Cloudy no longer continues a plan after unconfirmed typing or scrolling. A click followed by an identical view cannot be marked complete on the planner’s word alone.
- OpenRouter’s image picker on Windows and Linux now lists only models that accept both the prompt and its image and can reply in text.

- The portable client explicitly decodes the Cloudy logo as a PNG so the system image loader cannot substitute another icon.
- First launch now explains which local planner to install, how to set up Parakeet speech recognition and how to choose spoken replies separately. The walkthrough shows what each work mode can do on your desktop, with a first request to try.
- Windows and Linux stop showing Listening if the local microphone driver stalls. Late transcripts are discarded. A driver that never returns can require restarting Cloudy.
- Windows rechecks the target before clicks, scrolling and background edits. If another control takes over, Cloudy stops the action.
- Linux rechecks the editor title, text, selection and focus before appending in X11. Cancelling Wayland Guide during capture discards the frame.
- On Mac, Cloudy flags known text-only OpenRouter models when you enable image input. Manual model IDs outside the catalog remain available.

- Mac background tasks can recover from a blank planner response after an action. Cloudy rechecks the window once and stops if recovery would repeat an input on the same control.
- Linux packages include the accessibility bindings for background editing. Package checks run against an isolated X11 session.
- Windows and Linux X11 can stage and run up to four local background text edits, one per supported process. See each result in submission order and cancel outstanding edits with Stop.
- Windows rechecks the editor before typing and distinguishes a changed target from a delivery it could not verify. On both desktops, Stop keeps completed results even if the interface has yet to refresh.
- Cloudy verifies a new window against the windows already open. If a switch fails or typing may be partial, affected queued requests wait for review.
- A visual retry now catches coordinates that map to the same screen pixel, even when the planner changed the numbers slightly.

## [0.1.0 Preview 5](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.5) · 20 December 2026

Cloudy now has downloadable previews for **Mac, Windows and Linux**. Try typing **Open calculator** first. For a walkthrough on Windows or Linux, pick **Guide only** to preview a step, then **Act** to run it.

### What runs locally?

* **Mac** · With Qwen installed, choose **Settings → Agents → Models → Smart routing**. Cloudy can finish simple work locally and use Codex or your selected vision API for harder steps. Choose **Local only** to keep planning on device.
* **Windows and Linux** · Built-in commands run locally. Choose Native, local Ollama, Codex, OpenAI or OpenRouter. Image sharing starts off. The automatic Qwen and hosted planner pairing is Mac only.
* Local planning uses no hosted tokens. Hosted planning or speech can send data to the provider and use a subscription allowance or incur API charges. Savings depend on the task.

### Fixes in this build

* **All three desktops** · If the planner returns a blank step after an action, Cloudy can recheck the screen once. It keeps track of the previous input so a retry doesn't type it twice.
* **Mac** · Recovery keeps the selected effort and the results of earlier actions. The voice indicator distinguishes startup, input changes and signal loss, hiding old captions when audio stalls.
* **Windows** · A missing optional install folder no longer blocks a valid browser launch. Stop can interrupt typing while another operation is busy. Cloudy checks that a window responds before sending keystrokes or clicks.
* **Linux** · Launching another app or asking for a spoken reply uses the system libraries again. The packaged Wayland Guide can request a single window on compatible systems. Use X11 for typing, clicks and supported background edits.
* **Setup** · Windows and Linux include the desktop and speech libraries. For local voice, choose **Set up → Listening → Download / verify Parakeet**. The model is a separate download of about 670 MB. Hold F8 with Cloudy in front, or choose Listen.
* **Desktop setup fixes** · Check that the Ollama model is installed before requesting a screenshot. The Wayland picker now closes on cancellation and times out independently. Standalone speech setup points to the in-app installer. Windows explains how to open the Ollama link manually if the default browser is unsupported.
* **Distribution** · New Windows and Ubuntu build checks launch the packaged setup and voice options, require working desktop controls, run a Guide preview, verify the files and generate per-download SHA-256 checksums. The website and setup guide now show the differences between platforms.

## [0.1.0 Preview 4](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.4) · 20 December 2026

**Save hosted calls with Smart routing.** In **Settings → Agents → Models**, pair built-in Qwen with your ChatGPT plan through Codex or a compatible hosted vision model. Simple actions can finish on your Mac. That can reduce subscription usage or API tokens. Harder steps and verification can still send screen context to the selected planner. For offline planning, choose **Local only**.

### Fixes from the final review

* Refresh the selected planner before starting work. Check Local only again at dispatch if another window changed it. Filter out OpenRouter models that cannot read a text instruction or return a text action.
* Keep the browser named at the start of a request. Stop tab verification on a window switch or contradictory tab change. Only verified actions can become repeat shortcuts.
* After a background window moves, recover only the original operation on the original control. Reject a replacement button, added presses or a premature success message.
* Count model startup and completed sections as progress when finishing a held Parakeet request. Ask for a repeat if Apple Speech lost the opening of a held command.
* Keep the permissions guide on a shared pane when another required check is still pending. Recheck the saved voice before enabling paid replies. Block a General reset when the session or destination changes.
* Include the project licenses, third-party notices and Parakeet attribution in the portable ZIP. Verify required modules, reject empty notices and run packaging checks when the notices change.
* Reject incomplete or duplicated benchmark runs, partial CSV files and missing comparison groups. Retain failed trials in the totals. Test that MCP reports an uncertain action on an empty reply and can still observe the next state.
* Match the Mac app build number to the DMG filename. Update the download, checksum, tagged build instructions and model setup guide for Preview 4.

### On the Mac

* Choose Qwen alone (967 MB) or add Stockfish for chess (1.05 GB together) from the first-run model picker. Open the Ollama, LM Studio or Codex setup instructions from the same flow.
* Set up NVIDIA Parakeet v3 from Welcome or Voice settings. Cancel a download, retry a failed check or switch to Apple Speech. Keep an incomplete model unavailable while the installer verifies it, including when the terminal installer is running.
* Select a microphone, check local input and set spoken replies separately. Choose System voice or an optional GPT Realtime model and voice. Test now checks the selected speech models instead of the task planner.
* Keep a disconnected microphone from silently switching devices. Stop listening, enable spoken replies, then restart listening so Cloudy can prepare echo cancellation. Confirm paid speech when restoring a saved API voice.
* Clear the wake-name reminder immediately when you turn it off during a voice check. Keep the earlier skip in the totals and accept the next command without a name.
* Show when the microphone has no signal. Release a held key after “Can you hear me?” without losing the local spoken answer. Retry a blank Parakeet result once on sustained speech without delaying normal recognition.

* Mute without cancelling work already in progress. If an input disappears, keep the active task, paused state and accepted follow-ups.
* Keep Apple Speech callbacks from reviving discarded speech or joining the wrong side of a missing phrase. Try a different audio boundary once if local Parakeet returns a blank.
* Open a single site in the browser you name without sending a screenshot or calling a planner. Keep path case, query strings and fragments intact, including in spoken restarts. Leave quoted, conflicting and multi-step instructions to the scoped route.
* Bind background requests to the named application. A window mentioned inside a dictated sentence or web address cannot become the destination.
* Change the pace of one eligible window task in Quick Controls. Slower, Normal and Faster apply to upcoming actions without changing the provider or its billing tier.
* Move a whole window to a specific adjacent display. Recheck the display layout and destination and stop when the monitor choice is ambiguous.

* Hear a quieter fourth command after three short pauses, even if speech began as soon as the mic opened. Use stable quiet samples from the end of a pause without cutting off the preceding words.
* Release a provisional “Stop” when the sound is too short to become a real request. Ignore delayed captions from that sound while preserving earlier valid speech.
* Keep Apple Speech from joining a discarded word or a missing middle clause to the next command. Ask for a repeat only when the missing part belongs to an unfinished request.
* Identify OpenRouter in Quick Controls even if a profile has a custom name or uses the standard HTTPS port explicitly.

* Check the vertical scrollbar at the pointer after local scrolling. Report unchanged or unavailable feedback instead of treating a posted event as proof. No replay or screenshot is needed.
* Recheck the chosen window just before clicking. Stop on an offscreen target or a different window of the same app.
* If a background window moved before the first action, read its controls again once. Only recover when the app can prove the original action was never delivered.

* Pin up to six drafts in Quick Controls, reopen them to edit and send only when ready. Pinned drafts disappear when Cloudy quits.
* Keep an unfinished phrase if a second push-to-talk attempt ends before it captures audio. Allow the local decoder extra time on its first start while keeping shorter deadlines on subsequent turns.
* Use a working Codex installation when the first one cannot launch. Keep replies that arrive before the CLI acknowledges a turn and ignore messages for a different turn.
* Recheck the exact provider, model and key after edits. A late result from a cancelled test cannot authorize a different key.

* Re-arm quieter speech after a pause. An expired partial caption can no longer interrupt work, and a late final cannot clear a newer interruption.
* Release stale push-to-talk fragments after a failed continuation. Recover the next Apple Speech turn even when the previous final had no timing.

* Use the selected microphone for recorded clips too. Check the active device after starting, reject unexpected sample formats and keep the same unprocessed input channel when two channels have similar levels. Interfaces with more than eight channels can supply audio.

* Wait for incoming audio before showing Listening. When a hands-free start gets no frames, retry the same input once if available. Report a stalled stream and clear stale meter levels. Push-to-talk preserves the beginning of a short phrase.

* Open Quick Controls from the Cloudy menu bar icon. Type a request, start voice, preview the route locally or select Automatic, Background, Guide or Private. Right-click the icon for the classic commands.
* See recent action categories, elapsed time and status without saving your requests. Pause internal window jobs or stop an active window session, including MCP.
* Show the active speech service, hosted replies and the pinned destination. Keep typed drafts when switching modes.
* Add a direct OpenRouter option to setup. Browse the public catalog without sending a key, filter by image support and keep the provider key in Keychain.

* Ask “Can you hear me?” during a live voice session. Cloudy writes a short reply on screen and can speak it if you enabled spoken replies. This check needs no screenshot or planner.
* Select a line or an error in a foreground window and ask “Can you explain this?” With drawing on, Cloudy can underline or point at the target while the answer appears. The built-in Qwen model gets a short reading prompt. Cloudy places its underline using the selection bounds when the app provides them.
* Reveal answers in place, with stable line breaks, page controls and a movable text panel. Reduce Motion shows the whole answer immediately.
* Keep an ongoing Chess task available for pause, resume and cancellation by name when another app opens. Check an interrupted move against the board before making another move.
* Remove the last cross-turn comparison of pitch and volume. Improve detection of short words and quieter speech after louder commands. Show the active device and live level during the audible microphone check. Continuous speech in the room can still delay a command.

* Remove saved voice matching and the automatic first-speaker lock. Short commands and changes in tone no longer need a voice match. Anyone nearby can issue commands when the mic is on. Use push-to-talk or the optional wake name in a shared room.
* Remove the speaker model download and startup work. Old voice references are never loaded. You can delete a legacy reference in **Assistant → Voice check**.
* Add a separate speaker-to-mic check. Six audible prompts alternate between Calculator and Chess. Only a recognized expected command can open an app, and Cloudy verifies the foreground app each time.
* Keep each local speech result with its own microphone turn. A stale callback cannot submit the same audio twice. A fresh request can use exactly the same words.
* Let the mic recover after steady fan noise without shortening pauses in a longer instruction. Keep partial results out of the desktop executor. Time out a stalled speech worker even if it stops reading input halfway through a packet.
* Use **Assistant → Voice check → Test voice commands** to check the selected mic, level, speech detection and rejection counts for one minute. This local check never runs a task. No recording or transcript is written to the diagnostic log.
* Keep simple app launches and new tabs on the Mac, including polite spoken requests. Read the browser’s tab strip to confirm a single new tab. If the target is uncertain, ask for the browser without taking a screenshot or pressing twice.
* Keep an existing Chess game running through an unrelated tab request. Recognize common requests to play and win with an installed local engine.
* Keep the agent cursor anchored at the click point when pointer size or display scale changes. Follow Reduce Motion during a flight.
* Update the Parakeet installer to an available upstream revision. The four model file hashes are unchanged.

### Windows and Linux source preview

* Reuse the verified local Parakeet decoder for up to two idle minutes between F8 presses. Each press opens a fresh microphone stream. Mute, model changes and failed sessions release the decoder.
* Choose **Slow next task** for one multi-step Act request on Windows or X11. Keep the usual pace for work in progress. Honor the most recent tray mode choice even when several arrive together.
* Keep a warning on screen after a partial text edit until you dismiss it, even when the next request succeeds.
* Explain how to select Ollama on Wayland. Show when local speech setup is blocking a change. Check the API key format before enabling paid speech and clear an old playback error after a successful retry.
* Exercise the Codex model picker in the Windows and Linux first-run tests, including the CLI default and a saved choice.

* Select **Codex → Find models** to check your ChatGPT sign-in and choose from the CLI’s model list without sending a task or screenshot. Keep the model field empty for the CLI default. A late result cannot overwrite a different provider.
* Distinguish an offline Ollama server from an empty model library and preserve the last successful list if refresh fails.
* Reveal a spoken request’s feedback when Recent or Saved is open. Keep minimized windows in the background. Guide labels questions **Your turn** and explanations **Answer**.
* Make a stale tray click harmless after Mute, a local-to-paid voice change or Parakeet setup. Keep genuine Mute requests valid across signal recovery.
* Preserve the room noise level when GPT Live receives digital silence. Check the selected audio dependencies before enabling an API route and confirm the output format before requesting paid speech.
* Test microphone shutdown, speech timeouts and tray startup against the actual events. Report failing test names and source lines on GitHub without including private input in job annotations.

* Choose speech input independently of the planner. Parakeet v3 runs locally. GPT Live needs a separate OpenAI API key and explicit consent each session. Partial captions stay out of command submission and Recent.
* Turn on a system voice or select a GPT Realtime 2.1 or 2.1 mini voice. Speech uses short status phrases and stays quiet while the microphone is active. Stop, a new request or a mic start interrupts playback.
* Preserve a second request during a slow first transcription. A blank result no longer ends continuous listening. A fresh turn clears the previous preview.
* Reopen setup with the actual planner after Skip, cancel pending setup work with Escape and drop stale editor searches. A one-shot Linux edit now ends capture immediately.
* Check the setup and speech windows on hosted Windows and X11 desktops, including small window sizes and keyboard navigation. Audio devices and paid services are simulated in these checks.

* Meet Cloudy in a five-step welcome guide. Choose a planner, open the Ollama download page, review data sharing, choose a microphone and try a command without changing another app. Use Set up to revisit any step.
* Download or verify local Parakeet from the guide, track checked files and cancel or retry without starting the microphone. Python speech dependencies still require a separate installation.
* Show the three latest action categories and outcomes in the tray. Ignore delayed mode changes after an explicit keyboard choice.
* Turn off image sharing when changing OpenRouter model publishers. Preserve explicit text and image choices across normal mode changes.
* Keep bare filenames and application identifiers out of website launches. Preserve punctuation inside paths, queries and fragments.

* Retry a blank Parakeet segment with a short silence margin if the mic heard sustained speech. Keep the original recording boundaries and never submit a request missing an unrecovered piece.

* Keep a tray Mute click active through a lost microphone signal and recovery. An old click cannot turn the mic on or mute the next session.
* Keep a new tab in the browser you are already using. Naming a different browser still selects it explicitly.
* Refresh both OpenRouter model lists from one response. Clear saved image choices that lose image support, including when you refresh in text mode. Keep unlisted manual IDs and ignore late responses from a previous selection.

* Move a whole window to the monitor on the left, right, above or below on Windows and X11. Keep half-screen tiling separate. If there is no clear neighbor, leave the window where it is.
* Use “the other monitor” only with exactly two displays. Use “next” or “previous” to cycle on larger desktops.
* Check the X11 work area and display arrangement again before moving the window. A detected change stops the request.

* Stop typing between complete characters on Windows and X11. If a stop or timeout may have left a partial edit, Cloudy tells you to check the editor before trying again.
* Do not close a tab after an unverified tab change. Window focus alone cannot identify the selected tab.
* Check visual scrolling against actual vertical page movement. A resize or unrelated repaint cannot confirm it. Reuse frames already requested for the task and never resend a scroll to verify it.
* Keep separate OpenRouter model choices for text and images. Clear incompatible catalog selections, label manual IDs and leave automatic image sharing off.
* Exercise cancellation during editor input on hosted Windows and Ubuntu desktops.

* Keep a chain of commands on the original window. If focus moves to another window of the same app, stop before sending the next shortcut. Accept confirmed new windows and intentional app launches.
* Make Stop interrupt blocked planner reads, avoid retries after the task deadline and release the Wayland share helper on cancellation. A timeout now has its own status.
* Recover from a local speech decoder that misses its deadline. Discard late callbacks and learn a quieter room between requests. A stuck native inference call can still require an app restart.
* Keep Chrome and Chromium targets distinct on Linux. Use F6 or Shift+F6 to move through available controls and see whether a draft can run before submitting it.

* On Windows, give focus back to the last app before dispatch. Wait for the actual minimize event, handle Stop while the panel is moving and restore only Cloudy’s own window.
* Run window and speech checks, real desktop commands and tray handoff separately in CI. Each required phase must run and pass.

* Pin up to six typed drafts for this session with Alt+P. Open Saved with Alt+S, review a draft and choose the mode before submitting. Reusing a draft never replays recorded clicks.
* Exercise repeated voice commands, cancellation and recovery through the GUI and engine using a test microphone and desktop. Mark failed native tests with a source location in GitHub checks.

* Hold F8 or the microphone button in the Cloudy window for one spoken request. Release to submit once. Discard a cancelled hold or a late result from an earlier session. Keep listening available for hands-free commands.
* Show where a request goes before sending. The tray can return to Act directly. Old tray callbacks and key repeats can no longer switch a later request to another mode.
* On Windows, open Notepad when asked for Notepad. Use the separate Visual Studio Code target for “VS Code”. Keep Linux’s local text editor association.

* Open an explicit website or web search directly in a selected browser. Keep the address intact, avoid typing into the active field and skip both screen capture and planning. Refresh or restore a tab using the focused browser’s shortcut.
* Count format retries as model requests without replaying desktop actions. Clarify model errors, limits and incomplete responses. Guide labels replies as advice even if a planner says it completed a task.
* Request concise responses from OpenRouter and local Ollama. Handle an explicit format rejection with one retry. Keep a warm local model available for the next request and reconnect to an exited Codex process before a new turn.
* Check the running process and foreground editor on Windows. Stop targeting an X11 window if it becomes hidden or a dialog takes over. Close Wayland streams when the portal ends and reject incomplete frames.

* Recover once from a missing input stream at startup or during an idle pause when the same device can be confirmed. Clear the level meter while reconnecting. Keep separate phrases distinct as speech fades into steady background noise.
* Keep text requests on the selected window during Codex startup. If a new window fails to open, stop before editing the original document.
* Check left and right tiling, maximize, restore and typing through the local dispatcher on disposable Windows and X11 desktops. A missing desktop now fails the hosted checks.

* Tile, center, maximize, restore and move the foreground window across displays on Windows and Linux X11. Verify the result locally without a planner request or an image.
* Show the recipient before enabling images, distinguish captures from planner calls and keep longer status messages readable when resizing.
* Show when the mic is starting, listening or losing its signal. Ignore late callbacks from a stopped session.
* Check Codex setup before capture. Stop on an unexpected window switch, even in the same application. Give a slow scroll time to repaint and stop before replaying a cycle on an unchanged image.

* Change Act, Guide and Background from the request panel. Use the optional tray for listening, stopping and recent results. Recent summaries include elapsed time and stay in memory.
* Append a line to a chosen inactive editor on classic Windows Notepad or supported X11 editors. This mode cannot control other apps in the background.
* Keep Guide requests in Guide when the mode changes during speech recognition. Ignore a queued Listen after Stop.
* Add OpenRouter, public model discovery and image filtering. Only OpenRouter tasks use the provider’s own key.
* Recheck Windows app identity, X11 keyboard state and foreground focus during repeated inputs. Exercise cancellation, queue clearing and restart with disposable desktop tests.

* Add a [setup guide](Portable/README.md), a desktop window and a command line for Python 3.12. Check the desktop with `--doctor` and preview supported local actions with `--plan`.
* Add local launch and keyboard actions on Windows and X11. Wayland has reduced control. Guide mode explains the plan without executing it.
* Add optional local speech, local drawings and planner choices for Ollama, Codex or the OpenAI API. Visual input is opt-in.
* Package the Python sources with the mascot, tests and license files. The preview has no native installers or background Chess agent. The existing Mac DMG is unchanged.

### Follow-up fixes from the hour-long benchmark

### Typing and formatting

* Preserve repeated spaces, case, accents and the original Unicode spelling when the local model copies a literal. A partial answer after a second colon or the second “with” no longer counts as the whole replacement.
* Match a named source word to the actual selection. Check that the editor, selection and text still match immediately before editing.
* Verify the new text and caret before reporting success. A stale observation retries the read without granting permission to type again.
* Read the selected range’s font traits and underline state. Skip styles already present and check the same range after each change. Stop on missing proof.
* Rebind the menu between bold and italic so a menu reorder cannot redirect the second action.

### Windows, zoom and questions

* Match an echoed menu title to the current numbered command. Reject stale or mismatched titles.
* Distinguish a single zoom step from a repeat. Check that the requested direction matches the live menu and give the local verifier the earlier percentage when it is unambiguous.
* Recognize a question after an introductory sentence. A question alone cannot authorize a button press, scroll or field change.
* Skip a write already reflected in the same field. Reject a second delivery or a renamed field as evidence of the original operation.
* Require evidence before calling a requested edit complete. The four background cases that first failed now pass alongside the other 100 checks.

### Test results and remaining problems

![Matched tasks and follow-up checks](benchmarks/hour-2/results.png)

* The additional hour lasted 60 minutes and 2.757 seconds. Cloudy passed 864 of 892 control checks including scripted operations. The same six unavailable-planner requests and one unverified calculator press missed at each checkpoint.
* With the original test build, Terra completed 20 of 20 tasks and local Qwen completed 8. Four field edits per setup bypassed inference. The two later edit sets passed 16 of 16 each with better editor feedback. They were different tests.
* Qwen still missed a travel-cost split and an overnight shift. The text-only run included an incomplete response after 33 seconds. Check calculations before relying on them.
* The non-speech run had 1,209 passes and one skipped still-image check. All 58 speech tests passed with prerecorded clips in isolation after a sandboxed attempt reported 18 issues. All 22 MCP checks passed.

## [0.1.0 Preview 3](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3) · 18 December 2026

### Microphone and long requests

* Start built-in input without waiting for a slow echo processor when local speech recognition is on and spoken replies are off. Cloudy can reuse a prepared echo path when available. Direct input may pick up nearby conversations.
* Prepare the local decoder when the mic button is approached. Recording still starts only when requested.
* Avoid splitting a long request a second time when the end pause has already started.
* Retry a blank part of a long utterance once with silence at the edges. If it still fails, ask for the request again so separate fragments cannot accidentally become one instruction.

### Using two models

* Pair built-in Qwen with the Codex or API planner you selected. Turn on **Smart routing** in **Settings → Agents → Models**. It is off by default. **Local only** keeps the hosted route disabled.
* Use an exact button or quoted field edit directly in an eligible background window. Give warm Qwen only short requests or matching button labels. Route complex and visual steps to the selected planner.
* Ask the Codex planner to return the action in its final message. Show numbered menu operations and the last delivered command so the planner can check the result before repeating it.

### Displays and background tasks

* Move the current window to the main display or the only other extended display. Leave it alone if it is already on the requested screen. “Make this window smaller” requests 80% of each dimension.
* For explicit quoted text and a uniquely named empty field, skip inference and verify the field again before and after writing. Reject repeated edits to one target in a single background batch.
* Tell MCP clients that zero actions ran when a batch requested duplicate input on one control.
* Report unconfirmed local text edits when the planner returned an answer without entering any text.

### Evidence and limits

![Preview 3 settings and timings](docs/cloudy-setup.png)

The continuous run lasted 90 minutes and 11 seconds. On one M4 Pro, Cloudy completed 205 rounds without restarting and answered 351 of 410 repeated questions correctly. Eight questions were reused. Hosted tests ran separately.

* The regression run passed 1,244 checks. One check requiring a user-selected still was skipped. All 22 MCP adapter and group checks passed.
* First microphone packets arrived after 1.497, 0.572 and 0.361 s on one M4 Pro Mac. Repeated speech tests used public recordings. Real voice-to-action latency remains unmeasured.
* The two-display panel passed 12 moves and resizes. A background menu check missed at minute 75 and passed on repeat. Three speech tests failed during builds and passed in a separate rerun.
* With Smart routing, Codex with `gpt-6.1-terra` finished 10 of 11 tasks and `gpt-6-luna` finished 8. Fully local finished 3 of 11. Both hosted models missed the calculator. Check calculations and formatting before relying on the result.
* The preview is ad hoc signed. Apple has not verified it. macOS may block it. The developer build includes the optional login helper.


## [0.1.0 Preview 2](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.2) · 17 December 2026

### Voice

* Add an optional whisper reference alongside your normal voice. Cloudy keeps both in the local Keychain. You can remove the whisper separately.
* Prepare the built-in audio path while the engine is stopped. Load local speech components when the bar appears after permission. Starting a mic session still requires a user action.
* Recover quiet, short replies after a pause. Retry empty local recognition once. Keep steady room noise from holding a completed request open.

### Desktop

* Route explicit browser searches directly. Prefer menu shortcuts for new tabs and check the result before repeating a click.
* Use accessibility labels for unambiguous controls. Standalone drawings can skip a screenshot. For a drawing anchored to screen content, Cloudy still needs the target.
* Reuse Stockfish between Apple Chess moves. Clear interrupted work and keep separate window jobs independent.

### What we measured

On one M4 Pro, median Stockfish planning fell from **189 to 60 ms** in Faster and **267 to 140 ms** in Normal. This covers the move decision only. On 24 short speech clips, warm Parakeet took **79 ms** per clip at the median. Whisper large-v3-turbo took **488 ms** and made one fewer word error. Actual mic startup and time to first action vary. [Benchmark details](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.2/BENCHMARKS.md)

### Installing the preview

Use the Apple silicon DMG on macOS 26 or later. Quit Cloudy before replacing it. Apple hasn’t verified this preview. macOS may block it. The login helper requires a signed source build. Optional recognition and planning models install separately. [Installation and source build](README.md#install-cloudy)

## [0.1.0 Preview 1](https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.1)

First Apple silicon preview with voice and typed requests, desktop actions, local model setup and the window helper for MCP.
