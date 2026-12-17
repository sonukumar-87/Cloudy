# Cloudy on one Mac for 90 minutes

**18 December 2026 · Apple M4 Pro · 48 GiB · macOS 26.6 (25G72)**

We left one Cloudy test process running for **90:11** (minutes and seconds). It completed **205 rounds** without relaunching. Separate tests exercised real Mac windows, two displays, Blender and recorded human speech. The time below excludes any wait for a person to speak.

**What to expect.** Direct actions like a window move can bypass the model. The small local model made mistakes with schedules, multi-step edits and calculations. Check important changes. The most revealing result is [the 11 harder requests](#can-cloudy-do-the-whole-task), where Cloudy had to get the final state right.

![Microphone starts, settings and selected task timings](../../docs/cloudy-setup.png)

[Check the published numbers](verify.py) with `python3 -IB verify.py` from this folder. It uses the included CSV files and needs no models or microphone.

## Settings to try first

| Setting | What we used | When to change it |
|---|---|---|
| Model | Fully local · Qwen3.5 0.8B Q8_0 | The continuous run stayed local. We tested Codex separately on the same questions and app tasks as Qwen. |
| Speech input | Built-in microphone · NVIDIA Parakeet v3 on device | Check the input meter if Cloudy hears nothing. |
| Speak brief replies | Off | Spoken replies can need echo cancellation. Direct input works best in quiet surroundings. |
| Local reading | Reasoning on, 256-token budget | Simple labels and buttons can avoid reasoning entirely. |
| Chess | Stockfish 19 · Faster | A dedicated chess engine made these moves. |

[Setup instructions](../../docs/local-setup.md) · [User guide](../../CLOUDY.md) · [Other timings](../../BENCHMARKS.md)

## When does the mic actually receive sound?

Three starts by the person at the Mac, all with the built-in mic. The earlier run took 9.167 s configuring echo cancellation. Under these settings Cloudy can start a direct input queue while the voice processor is unavailable. This trades echo suppression for faster startup.

| Run | Listening | Recognizer ready | First packet |
| --- | ---: | ---: | ---: |
| earlier | 11331 ms | 1933 ms | — |
| first | 1315 ms | 1315 ms | 1497 ms |
| restart 1 | 209 ms | 209 ms | 572 ms |
| restart 2 | 260 ms | 653 ms | 361 ms |

[Mic start timings](mic-starts.csv). A dash means no comparable event was recorded. The indicator, recognizer and input run independently. A Mac can deliver audio while the model is still warming up. These three hardware starts do not establish a worst case or a full voice-to-action time.

## What kept running?

The release test suites recorded 1,244 passes and one skipped check that requires a user-selected still. During concurrent builds under memory pressure, three speech tests failed with four reported issues. Two timed out or were cancelled and one recording stalled before delivery. A separate rerun passed all 58 speech tests. The failures remain relevant for users under heavy load. Independent MCP tests added 19 adapter checks and three group checks. These counts measure software regressions separately from task success.

This run used the debug components from [cefde76](https://github.com/sonukumar-87/Cloudy/commit/cefde76). It stayed on that build while we tested fixes separately. A repeated round sent three replays of one public human clip through a single speech session, a small blue tile to Qwen, two questions about a sample app row, Next → Finish to an in-memory AppKit panel and two positions to the chess planner. It alternated bursts with 12-second pauses and a 75-second break every 12 rounds. We completed one last round after the 90-minute mark.

| Part of round | Passed | Median | p95 |
| --- | ---: | ---: | ---: |
| Caption delivery, accelerated | 615/615 | 191 ms | 1.10 s |
| Identify the blue tile | 205/205 | 85 ms | 481 ms |
| Two staged buttons, in memory | 205/205 | 46 ms | 102 ms |
| Chess, initial boards | 60/60 | 62 ms | 673 ms |
| Chess, corrected replay | 347/350 | 62 ms | 1.14 s |

The tile used Standard speed. Median time to the first nonempty streamed fragment was 65 ms. The wizard changed button indices between pages. Its planner made 0 model calls. The same clip played three times checks repeated turn handling, not the diversity of speech. The separate speech tests below used 320 clips.

[Round data](continuous.csv) · [Replayed boards](corrected-boards.csv). Each row records wall time since process start and duration of one check. The generic calls column for speech and chess counts component invocations. A first_ms value of −1 means the stage did not measure that event. Medians include misses. The 95th percentile is the nearest rank. Other tests and builds ran at the same time, so treat these as loaded-system timings.

**Test equipment error.** The first board generator let control IDs increase past 4,000 from round 31. Cloudy rejected 350 invalid boards and the runner returned failure. We preserved those rows as *invalid-index* and excluded their times. A separate process replayed every affected position with IDs kept in range. Its result checks the two selected squares against the current board. This prevents an immediate rejection from looking like a fast chess move.

## How did the workload change?

| Elapsed | Introduced | Correct | Median | p95 |
| --- | ---: | ---: | ---: | ---: |
| 0–10 min | Counts | 40/40 | 6.09 s | 14.09 s |
| 10–30 min | + Receipts | 80/80 | 4.10 s | 16.72 s |
| 30–60 min | + Calendar | 133/160 | 2.78 s | 6.35 s |
| 60–90 min | + Open issues | 98/130 | 5.14 s | 10.47 s |

The mixes above use completion time. The question pair rotates among the cases available at the start of that part of a round. The eight distinct questions produced **351/410** correct answers across repeats. These repeats measure consistency and speed. They are not independent examples of model accuracy.

| Question | Correct | Median | p95 |
| --- | ---: | ---: | ---: |
| Largest of three counts | 83/83 | 5.19 s | 16.72 s |
| Add three counts | 83/83 | 4.63 s | 14.09 s |
| Most expensive item | 63/63 | 4.37 s | 12.00 s |
| Total of three prices | 63/63 | 4.27 s | 8.58 s |
| What overlaps Design? | 0/43 | 4.83 s | 6.84 s |
| Meeting length | 43/43 | 4.79 s | 7.34 s |
| Fewest unresolved issues | 16/16 | 5.19 s | 9.10 s |
| Total unresolved issues | 0/16 | 5.16 s | 7.08 s |

* Counts were Juniper 12, Alder 18 and Maple 5. Expected Alder and 35.
* Groceries were apples $6, rice $13 and tea $4. Expected rice and 23.
* Design ran 09:00–09:30, Budget 09:20–10:00 and Hiring 13:15–14:00. Expected Budget and 45. Qwen repeated the meeting named in the question instead of identifying the conflict.
* May closed 8 of 18, Tim 19 of 23 and Ali 2 of 14. Expected Tim and 26.

An answer had to match the expected value after trimming outer punctuation and spaces and ignoring case. The planner also had to return an answer without proposing a change.

### Is faster reading worth it?

We also ran **24 different questions** in three rotating configurations against the same local model server, with temperature zero. This smaller experiment sent the row text directly over loopback and timed the full streamed response. There were no app controls, images or desktop actions.

| Configuration | Exact answers | Median | p95 |
| --- | ---: | ---: | ---: |
| Current prompt | 11/24 | 1.88 s | 2.33 s |
| Longer instructions | 5/24 | 1.90 s | 2.47 s |
| Reasoning off | 4/24 | 65 ms | 108 ms |

[Questions, expected values and results](reading.csv) · [Separate trial with quotes around each row](quoted.csv). The quoted format differs from the plain text Cloudy uses for static rows. The longer prompt asked the model to compare rows and check calculations. The fast setting turned reasoning off. The product keeps the existing prompt and reasoning budget for these questions.

## Qwen and Codex on the same requests

We used **Codex CLI 0.178.0-alpha.5** with a ChatGPT sign-in, model `gpt-6.1-terra` and low effort for the first comparison. The app asked Codex to plan in a read-only session without tools. The local server ran Qwen3.5 0.8B Q8_0 through llama.cpp. Neither comparison used a metered API key. Only fixture data went to the hosted planner.

### Read a schedule, compare prices or do the arithmetic

| Planner | Exact answers | First text | Median total | p95 total |
| --- | ---: | ---: | ---: | ---: |
| Qwen3.5 0.8B | 11/24 | 5.61 s | 5.64 s | 8.90 s |
| Codex CLI · gpt-6.1-terra | 24/24 | 2.12 s | 2.14 s | 4.14 s |

[Paired response times](codex-vs-qwen.csv) use the IDs from [the question bank](reading.csv). The test alternated which planner went first. Both received the same question, data and task instructions. Codex also receives Cloudy’s planner constraints. Qwen used reasoning. First text measures the first nonempty response fragment. It says nothing about when an app action ran.

This comparison started near minute 56. The ongoing local workload shared the Qwen server and both tests shared the Mac. Queue time, cache warmth and variable network latency all count. The main run lasted 90 minutes. Codex ran a shorter comparison. Treat the speed difference as a result for this workload on one computer.

### Change the state of an app

| Planner | Passed | Calls | First input (n) | Success median | All median | All p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Qwen3.5 0.8B | 3/11 | 15 | 5 ms (2) | 87 ms | 908 ms | 2.35 s |
| Codex CLI · gpt-6.1-terra | 10/11 | 22 | 2.40 s (9) | 5.76 s | 4.95 s | 8.83 s |

| Request | Qwen | Codex CLI |
| --- | ---: | ---: |
| Zoom in twice | Miss · 1.10 s | Pass · 8.83 s |
| Make the selected text larger | Miss · 908 ms | Pass · 4.45 s |
| Bold the selected text | Miss · 864 ms | Pass · 4.95 s |
| Calculate 37 plus 58. | Miss · 496 ms | Miss · 2.54 s |
| Type "Check tickets" into Body | Pass · 87 ms | Pass · 7.17 s |
| Type one  two  three | Miss · 938 ms | Pass · 4.62 s |
| Make the selected words bold and italic. Keep the underline. | Miss · 1.03 s | Pass · 6.70 s |
| Replace just the selected time with 16:45. Keep the platform in bold. | Miss · 471 ms | Pass · 6.57 s |
| Type "Aisle 6, bin B" into Pickup location | Pass · 86 ms | Pass · 6.78 s |
| Type the displayed typing test exactly, including punctuation. | Miss · 1.14 s | Pass · 4.90 s |
| Which train costs less after booking fees? Give only its departure time as HH:MM. | Pass · 2.35 s | Pass · 2.71 s |

[Matched app timings](paired-apps.csv) come from separate runs using the same eleven fixtures and strict completion rules. First input is the median time to dispatch a control action among attempts that actually dispatched one, including misses. A blank cell in the CSV means no action. Success median counts only passes. A fast failure still contributes to the last two columns. Planner calls include retries. Direct actions can finish with zero calls. We did not use these trials to time the new Smart routing switch.

Codex answered the calculator request with the right number, 95, but left the calculator unchanged. The task required entering the expression. That counts as a miss.

## Smart routing with your Codex model

| Revision | Codex selection | Passes | CLI calls | No CLI | First input | All median | All p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| first-terra | gpt-6.1-terra | 10/11 | 18 | 2 | 2.17 s | 4.78 s | 7.72 s |
| partial-luna | gpt-6-luna | 0/3 | 6 | 0 | — | 5.95 s | 8.15 s |
| final-message | gpt-6-luna | 3/11 | 25 | 2 | 1.94 s | 4.90 s | 22.43 s |
| numbered-menus | gpt-6-luna | 5/11 | 22 | 2 | 2.39 s | 7.16 s | 20.79 s |
| candidate | gpt-6.1-terra | 10/11 | 24 | 2 | 3.25 s | 6.38 s | 53.39 s |
| candidate | gpt-6-luna | 8/11 | 22 | 2 | 1.90 s | 3.98 s | 21.72 s |

[All attempts with Smart routing enabled](smart-routing.csv). These eleven tasks test local field edits and handoff to the selected CLI model. Neither field edit needed Qwen inference or a hosted call. The other tasks needed more than a button-label choice. A zero in the calls column means no CLI use. The first-input column excludes attempts that sent no input. The row IDs correspond to [the same requests](paired-apps.csv).

The first Luna run stopped after three tasks because the fixture still had a cancelled request in flight. We kept those results and let cancellation drain between tasks on later runs. A planner could claim completion without changing the test control. We clarified what belongs in the final message, separated numbered menu choices from shortcut glyphs and handled a short answer object on a read-only question. The strict score also checks the reported outcome. Changing something and calling it already complete can fail.

**Choosing a model.** With the candidate, Terra completed 10/11 and Luna completed 8/11. Luna had a shorter median time in these two runs. Terra was more reliable for the harder formatting and zoom steps. Both missed the calculator. These were sequential tests during builds under memory pressure, with one sample per task and model. Terra’s first zoom attempt took 43 seconds. Repeating these runs on an idle Mac may give very different timings. We make no claim about which model another product uses.

### When can Qwen act locally?

On [eight local button trials and four handoffs](local-choices.csv), a warm Qwen chose the correct control in 8/8 trials. We rotated four pairs of labels twice. The median to dispatch into a simulated window was **38 ms**. A stand-in planner verified the change after each press. The four visual or compound requests went directly to that stand-in with an image in 4/4 trials. The zeros for those handoffs reflect an immediate test response. They do not measure hosted latency. This checks routing and input selection, not full task completion time.

### Can reducing reasoning effort speed up a simple choice?

Cloudy passes Low on every Codex turn. On this Mac the CLI model list reported a default of Low for Terra and Medium for Luna. Low was the lowest level offered by either. Both tests used Low. We did not change the user’s global Codex configuration.

| Model | Correct | Median first text | Median answer | p95 answer |
| --- | ---: | ---: | ---: | ---: |
| gpt-6.1-terra | 6/6 | 1.56 s | 1.58 s | 3.54 s |
| gpt-6-luna | 6/6 | 1.51 s | 1.56 s | 2.15 s |

[Six matched text-only button choices](cli-buttons.csv) after the builds finished. Each planner saw two labels and a request like “Click the Show Details button”. We alternated the order, reused the CLI process across turns, and accepted only the letter corresponding to the independently verified row. This timed choosing a control, with no screenshot, pointer movement, microphone or app interaction. The first request includes startup. Six responses per model cannot establish which is faster in general.

## Can Cloudy do the whole task?

We gave the planner editable AppKit controls, synthetic observations and an expected end state. We scored the final state and task result. A confident answer alone could not pass a typing or formatting request. All model calls went to Qwen on this Mac. Zero calls means the planner could bind a control directly.

| Approach | Passed | Local calls |
| --- | ---: | ---: |
| First run | 1/11 | 16 |
| Copy a whole menu row, discarded | 1/11 | 21 |
| Allow a row on first action only, discarded | 3/11 | 16 |
| Retest | 3/11 | 15 |

Copying a menu row caused Zoom In to run four times when asked for two. We discarded both experiments. The retest uses the stricter parser and checks named fields against the intended control and value.

| Case | Request | Result | Calls | Elapsed |
| --- | ---: | ---: | ---: | ---: |
| two-steps-offline | Zoom in twice | Miss | 2 | 1.10 s |
| size-natural | Make the selected text larger | Miss | 2 | 908 ms |
| bold-offline | Bold the selected text | Miss | 2 | 864 ms |
| calculator-offline | Calculate 37 plus 58. | Miss | 1 | 496 ms |
| note-body-offline | Type "Check tickets" into Body | Pass | 0 | 87 ms |
| typing-offline | Type one  two  three | Miss | 2 | 938 ms |
| keep-underline | Make the selected words bold and italic. Keep the underline. | Miss | 2 | 1.03 s |
| time-correction | Replace just the selected time with 16:45. Keep the platform in bold. | Miss | 1 | 471 ms |
| lookalike-fields | Type "Aisle 6, bin B" into Pickup location | Pass | 0 | 86 ms |
| copy-challenge | Type the displayed typing test exactly, including punctuation. | Miss | 2 | 1.14 s |
| fare-comparison | Which train costs less after booking fees? Give only its departure time as HH:MM. | Pass | 1 | 2.35 s |

[All 11 requests on each attempt](app-tasks.csv). The three local retest successes were two direct field edits plus a model answer about fares. For three typing and replacement requests, Cloudy correctly reported that no edit was confirmed, but those requests still count as failures. The calculator case specifically required entering the expression and reaching 95 in the control. The typing test required exact spaces and punctuation. These results use test controls, not a live user's documents.

### Other control checks

Across three repeats of 52 tasks, **135/156** checks passed, including four expected refusals per run. In each run 26 checks provided a planned action, so they demonstrate delivery and verification. The other 22 positive cases included direct routing and completion acknowledgments without a supplied action. Six needed an unavailable model and one could not verify the calculator result. [Everyday control results](controls.csv) include the path and supplied decisions.

### What happens when requests depend on one another?

We ran the same 30 requests five times. Six in-memory panels kept their state from one task to the next. The exercise involved changing page zoom, preparing a workshop note, using a calculator to split the cost of kits and delivery, entering a typing challenge, editing a styled time and revising the amount after a person dropped out.

| What the runner supplied | Strict passes | How to read it |
|---|---:|---|
| No model output | 80/145 | Includes lookups and checks that must leave the UI alone. Complex goals could reach the missing model. |
| Scripted planner output | 50/55 | Checks delivery and state changes with a chosen plan. |
| Last attempt per goal, both kinds | 130/150 | Includes scripted recovery. This is not autonomous task accuracy. |

The failures involved enlarging a time, calculating a quote, copying the typing prompt and rescheduling without changing the formatting. All six final panels matched in each replay. Checking only the last screen would have missed the earlier errors. We observed no cross-panel writes. [Every attempt](workflows.csv) · [Five sessions](sessions.csv).

## Can I work in another window?

| Minute | Windows | Action | Result | Pointer activity |
| --- | ---: | ---: | ---: | ---: |
| 5 | 4 | buttons | Pass | No |
| 15 | 2 | menu | Pass | No |
| 30 | 4 | buttons | Pass | Yes |
| 45 | 2 | buttons | Pass | Yes |
| 60 | 4 | buttons | Pass | Yes |
| 75 | 2 | menu | Miss | Yes |
| 88 | 4 | buttons | Pass | No |

Isolated macOS test apps received distinct Accessibility writes, a separate MCP counter update per window, then two named buttons or a background menu operation. We checked the foreground app through the run. Where pointer motion was observed it came from outside the test. This did not simulate competing edits in the same window.

At minute 75 the two-window Accessibility and MCP checks passed, then the background menu check returned `unsupported`. The Mac was under memory pressure. A [separate repeat](workspace-retry.csv) passed with foreground focus unchanged. The missed run remains in the table. We did not establish the cause.

For the **18 timed button pairs**, median time to accept the first press was **608 ms**. Both buttons and final readback took **1.43 s** at the median. These were exact labels with 0 model attempts. The initial two-window pilot is marked *first* in the [individual button timings](button-pairs.csv) and excluded here. [All scheduled runs](workspace.csv).

### Two physical displays

On an ultrawide and the built-in display, 8 of 12 original requests had a direct match. We added explicit current-window transfers and shrinking. The retest reached the target on **12/12 moves and resizes**, with zero model calls. Moving to the other display took 339 ms. Moving back took 266 ms. Repeating the last request made no change. “Make it smaller” was left for clarification or a planner.

[Window timings](two-displays.csv). We used a real nonactivating panel and verified its frame with AppKit and WindowServer. A test adapter supplied the focus identity and applied frame writes. This does not test whether every third-party app accepts resizing.

### Freeform, Notes, Calculator and TextEdit

The [menu scan](menu-discovery.csv) asked four hidden apps for 16 specific menu titles at three time budgets. At 240 ms it found six shortcuts, including New Board and New Note. A menu match alone does not show that Cloudy can create the board or note. We left personal documents untouched.

### Blender

We created nine Blender 5.3.1 scenes with arrays, bevels, rotations and different spacing. All nine passed a geometry check. Cloudy verified 189 of 198 panel changes. Nine object duplication operations needed independent verification. A test adapter supplied the controls and action order, corrected a spacing error and applied the edits to real Blender geometry. This was a controlled integration test. **Autonomous scene creation remains unverified.** [Blender measurements](blender.csv).

## Can the chess planner finish a game?

The offline test rebuilt 64 accessibility squares from each position. Stockfish checked legal moves independently. Both colors played against depth 1, 4, 6, 8, 10, 12 and 13 opponents. A game stopped at 200 half-moves, checkmate, stalemate, a draw condition or an unrecognized move. No online opponent or physical mouse was involved.

The first adapter stopped at 4 possible promotions because it recorded only the two square presses. The revised adapter added a queen suffix only when the source and destination alone failed and that queen promotion was legal. We replayed the six harder levels as both sides. Cloudy delivered checkmate in **6 of 12** replay games. The other results appear below. This checks planning and position changes. It does not verify the Apple Chess promotion dialog.

| Depth | Side | Replay result | Half-moves | Queen conversions | Move median |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | w | checkmate by Cloudy | 61 | 1 | 61 ms |
| 4 | b | checkmate by Cloudy | 112 | 1 | 60 ms |
| 6 | w | checkmate by Cloudy | 103 | 1 | 61 ms |
| 6 | b | 3-fold repetition | 79 | — | 61 ms |
| 8 | w | checkmate by Cloudy | 139 | 2 | 60 ms |
| 8 | b | checkmate by Cloudy | 118 | 1 | 61 ms |
| 10 | w | 3-fold repetition | 124 | — | 62 ms |
| 10 | b | 3-fold repetition | 140 | — | 62 ms |
| 12 | w | 3-fold repetition | 180 | — | 61 ms |
| 12 | b | checkmate by opponent | 165 | — | 60 ms |
| 13 | w | checkmate by Cloudy | 145 | 1 | 60 ms |
| 13 | b | 3-fold repetition | 117 | — | 61 ms |

[All games including stopped runs](games.csv). The median is the time to plan a legal Cloudy move, excluding the opponent’s turn and animations.

## Does the next utterance get through?

Both passes used eight [LibriSpeech](https://www.openslr.org/12) recordings per reader from 40 readers at normal speed in 20 ms packets, with 1.8 seconds of quiet after each clip. There were three additional minute-long breaks per pass. No microphone or generated speech was used during these replays. No recognized words were sent to desktop actions. We bypassed the check for whether someone was addressing Cloudy and kept speaker focus enabled.

| Playback | Delivered | Focus misses | Empty | Duplicate | Errors | Idle |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Separate session per reader | 312/320 | 8 | 6 | 0 | 0 | 320 |
| Alternating readers in one session | 21/320 | 313 | 16 | 0 | 0 | 320 |

Some clips contain pauses and yield multiple turns. A successful clip delivered at least one new nonempty caption, had no duplicate turn ID or decoder error and returned to idle. Event counts can include multiple events per clip. A successful delivery says nothing about the exact words. The first clips after the long breaks in the separate-session pass were 78 pass, 158 pass, 238 pass.

* [One session per reader](single-reader.csv) used the revised retry code and kept the decoder warm. There were 21 retries. Speaker focus flagged 7 mixed, 1 other-speaker and 0 unclear events even though each group was a single reader.
* [Alternating readers](changing-readers.csv) used the original continuous build. Speaker focus may lock onto a reader, so rejecting another voice can be intended. This also exposed a long clip with two blank pieces. On a separate replay, padding those pieces restored a single final caption.

**Follow-up on long requests.** A second 10.545 s recording still missed its final words after padding. Cloudy split it just as speech ended. The candidate now avoids that split while the end pause is already underway. We kept the earlier failure above. With the change, both problem clips produced a final caption on targeted replay. [Every 9–12 second clip replayed again](pause-boundaries.csv) delivered 31/31 clips, with 1 blank events. These shorter sessions kept only qualifying clips from each reader, so the prior voice history can differ. We kept the speaker filter unchanged. A single reader sometimes triggered the mixed-voice warning, even though the recognizer produced words.

The two passes changed both speaker order and the code under test. Comparing their totals as an accuracy improvement would be misleading. Real office noise, whispered instructions and a 90-minute live microphone session still need separate testing.
