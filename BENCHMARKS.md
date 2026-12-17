# Cloudy benchmarks

## Extra hour · 18 December 2026

![Same tasks, two planners](benchmarks/hour-2/results.png)

[How the 20 tasks, continuous control run and separate retests were scored](benchmarks/hour-2/README.md). The development fixes came after Preview 3. The original comparisons include failed attempts.

## Preview 3 · 18 December 2026

[Read the 90-minute report and check the raw results](benchmarks/preview-3/README.md) · [Settings and timings](docs/cloudy-setup.png) · [Changes in this release](CHANGELOG.md)

On an M4 Pro Mac, the built-in microphone started delivering audio in **1.497 s, 0.572 s and 0.361 s** with on-device recognition and spoken replies off. Those are three real starts. The task tests used supplied requests or recordings, so the table excludes the time spent speaking.

| Test | Passed | Median elapsed |
|---|---:|---:|
| Read 24 different sets of sample data, Qwen3.5 0.8B Q8_0 | 11/24 | 5.64 s |
| Same text questions, Codex CLI with gpt-6.1-terra | 24/24 | 2.14 s |
| Harder app tasks, Fully local | 3/11 | 0.91 s |
| Same app tasks, Codex CLI with gpt-6.1-terra | 10/11 | 4.95 s |
| Smart routing with gpt-6-luna, candidate | 8/11 | 3.98 s |
| Smart routing with gpt-6.1-terra, candidate | 10/11 | 6.38 s |

These medians include failed attempts. An immediate refusal can have a low time. The comparison used isolated test controls and sample data. The continuous local test ran for 90 minutes. Both Codex models ran shorter samples. Qwen shared the machine and model server with other work. Release builds ran during the Smart routing comparison, so the timings cannot isolate the effects of switching models.

**Settings to try.** Use installed Qwen with **Local only** for offline use. For a mix of requests, pair Qwen with a hosted planner under **Settings → Agents → Models → Smart routing**. On this small sample, Terra made fewer mistakes. Two verified background field edits used no CLI calls. Both models missed the calculator task. [Read the per-task results and limits](benchmarks/preview-3/README.md#smart-routing-with-your-codex-model).

## Earlier results from Preview 2


17 December 2026 · Apple M4 Pro · 48 GiB unified memory · macOS 26.6 (25G72)

**How long until the first click?** In a simulated two-step task, local Qwen took a median **75 ms** to press Next. We launched the app five times and warmed the planner before timing each task. In an earlier separate Codex check, GPT-6.1 Terra took **2,054 ms** in one run. Both reached Finish. These timings start with the task in hand. They exclude speaking and transcription.

## Which local model heard quiet and fast speech better?

We sent identical human recordings to [NVIDIA Parakeet v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) and [OpenAI Whisper large-v3-turbo](https://huggingface.co/openai/whisper-large-v3-turbo). Fewer word edits means fewer insertions, deletions and substitutions. Times are per-clip medians after warm-up.

| Speech | Clips | Words | Parakeet edits | Parakeet time | Whisper edits | Whisper time |
|---|---:|---:|---:|---:|---:|---:|
| Whispered English | 12 | 75 | 3 | 70 ms | 2 | 486 ms |
| Indian English | 12 | 128 | 14 | 85 ms | 14 | 490 ms |
| Faster Indian English subset | 6 | 75 | 9 | 89 ms | 7 | 491 ms |
| Combined | 24 | 203 | 17 | 79 ms | 16 | 488 ms |

[Aggregate results](benchmarks/quiet-speech.csv) · [Voice setup](CLOUDY.md#in-a-shared-office)

The set includes 12 English whispers from four speakers in [Expresso](https://huggingface.co/datasets/shangeth/expresso) and 12 [MonsoonASR Indian English](https://huggingface.co/datasets/VoiceArena/MonsoonASR-Open-ASR-leaderboard-en-IN) clips. Six of the latter were picked for high word density, with a median of 213 words per minute. They count once in the combined total. The two groups cover different speakers and material. This small comparison cannot predict how well the models handle any one person’s accent or their whispers.

We replayed whole clips at 16 kHz mono. Cloudy’s Parakeet ONNX int8 worker ran through its local pipe. [Whisper MLX 8-bit](https://huggingface.co/mlx-community/whisper-large-v3-turbo-8bit) ran in Python with English selected, temperature zero and independent clips. Each runtime processed one warm-up clip before timing. We ignored punctuation and case. Timings exclude mic input, silence detection, speaker checks and desktop actions.

### Why did the meter move without a reply?

Speaker matching is separate from reading the words. We used three regular recordings and three separate whisper readings per speaker. On 16 fresh whispered clips from those same four speakers, ordinary references accepted 0 of 16. With the optional whisper reference they accepted 15 of 16, with 0 matches in 48 comparisons to other speakers. When we replayed these 16 through Cloudy’s local speech pipeline in four consecutive groups, 15 produced a final transcript that passed the speaker check. One failed the match.

We used a different set of 16 utterances to tune the cutoff. Both sets use the same four speakers. This measures a specific regression on public recordings. A match is an estimate and can be wrong. No personal microphone recordings, profiles or transcripts are published here.

## How fast is Codex with just the button labels?

Cloudy asked each model to pick one of three controls by letter. Each got the same three targets, Properties, Guides and Comments. We rotated both the correct letter and the model order. All nine choices were right.

| Codex model | Median to first text | Median to completed choice |
| --- | ---: | ---: |
| GPT-6.1 Terra | 3,156 ms | 3,241 ms |
| GPT-6 Luna | 3,297 ms | 3,335 ms |
| GPT-6.2 Sol | 3,343 ms | 3,401 ms |

These [nine text-only trials](benchmarks/codex-labels.csv) used Cloudy’s signed-in Codex adapter, CLI 0.178.0-alpha.5, standard speed and low reasoning. Each request used a fresh process with a 400 ms head start. That lead time is excluded. The timer includes any remaining setup, network and service time. It excludes voice, capture, clicking and verification. Three trials per model give a rough latency check. They cannot establish a general speed ranking or predict API latency.

For a unique, directly actionable button, Cloudy can often skip model choice entirely. A grounded choice between labels can omit the image sent to Codex. A screen-relative target may still require a frame.

## Does the chess engine need to start every move?

Cloudy reads Apple Chess squares through Accessibility and runs Stockfish 19 locally when available. We timed planning from a prepared board to a proposed move. Reusing the verified engine within a game leaves more time for the opponent and the interface.

| Pace | Restart each move | Reuse within a game |
| --- | ---: | ---: |
| Faster | 189 ms | 60 ms |
| Normal | 267 ms | 140 ms |
| Slower | 403 ms | 280 ms |

The [72 measurements](benchmarks/stockfish-moves.csv) come from optimized builds. Each pace cycled through four synthetic positions three times, with identical search budgets before and after. The table shows the median of the 11 moves after the first in each run. No screen images were used. Reading the live board, input events, animation and the opponent’s turn are outside the timer.

## When does a screenshot help?

We asked two local models to pick one of three labeled buttons. For example, “Click the Show Details button” had one exact match alongside Show Grid and Show Rulers. Each model received the same labels and instructions twice, once with a matching 1024 × 640 JPEG and once without it.

| Qwen3.5 0.8B, Q8_0 | Labels + JPEG, median | Labels only, median | Correct with JPEG | Correct with labels only |
| --- | ---: | ---: | ---: | ---: |
| Standard | 346.7 ms | 39.9 ms | 10/11 | 11/11 |
| Community | 372.9 ms | 41.8 ms | 10/11 | 11/11 |

We rotated the answer position and alternated which input came first. We excluded one warm-up pair per model. The [44 individual results](benchmarks/qwen-labels.csv) measure the local HTTP request through the end of the response stream on llama.cpp b13368 with Metal, temperature zero and thinking disabled. The fixtures were synthetic. These times exclude speech recognition, screen capture, app launch, action execution and verification.

This small comparison isolates the cost of attaching an image. It says little about tasks that need vision. Cloudy can omit images from a local decision when one complete accessibility label resolves the target. The foreground path can still capture a frame locally to check state. A request to open Chrome and search for a specific phrase can skip both capture and planning by handing a search URL directly to Chrome. The search provider still receives the query.

## From a request to an action

There are two different waits in these numbers. The **2,054 ms** above came from a single earlier Codex run with three calls. In the development build, a request such as “press Next, then press Finish” can use the buttons that macOS exposes. Cloudy checks each result before pressing the next button. A picture puzzle still needs a model.

| Task | Median to first result | What we counted |
| --- | ---: | --- |
| Named buttons in a simulated window | 4 ms | First accepted press in 12 runs, no model calls |
| Two inactive Mac windows | 221 ms | First acknowledged press in 6 jobs |
| Four inactive Mac windows | 294.5 ms | First acknowledged press in 8 jobs |
| Picture puzzle with Cloudy and Codex | 2,662.5 ms | First parsable click command in 6 trials |
| Same pictures with Freefall and Codex | 3,698 ms | First parsable click command in 6 trials |

The window jobs used disposable test apps and required the correct final count. The picture tests used the same warmed Codex model in both apps. Both adapters found the right target six times. No clicks were sent to the Mac in those picture tests. The small sample cannot tell us which app is faster in general. **None of these timers include dictation.** The [full comparison and raw runs](docs/codex-and-native.md) explain the setup, misses and limits. The published Preview 1 DMG predates the new named-button path.

### Does a second voice request reload Parakeet?

On this Mac the first load took 625 ms in the development build. Across the next five requests within a minute, median decoder setup was **0.25 ms** with reuse and **639 ms** with a new worker each time. Decoding the complete clips on the warm worker took another **65–208 ms**. Both paths returned the same final text in six of six pairs.

We replayed six public LibriSpeech clips from five recordings, alternating which path went first. Each request got a fresh caption stream. Only the model process could be reused. We also checked worker expiry, cancellation, late cleanup and the first request after expiry. The clips were already in memory. These timings exclude microphone startup, speaking, silence detection, planning and desktop input. In normal use some setup overlaps speech. They do **not** predict a 639 ms improvement after every utterance.

[Paired local timings](benchmarks/held-speech.csv) · [Voice setup](CLOUDY.md#choose-how-cloudy-listens)

## Local recheck on December 17

[First five launches](benchmarks/turns-local.csv) · [Next five launches](benchmarks/turns-local-recheck.csv)

| Task | First series | Second series | Range in second series |
| --- | ---: | ---: | ---: |
| First image, start through answer | 1,129 ms | 643 ms | 594–758 ms |
| Same image again | 19 ms | 23 ms | 21–26 ms |
| Find the largest count | 1,657 ms | 1,900 ms | 1,885–1,963 ms |
| Add three counts | 1,609 ms | 1,870 ms | 1,858–1,919 ms |
| First press in the two-step task | 67 ms | 75 ms | 73–79 ms |
| Finish the two-step task | 343 ms | 415 ms | 405–428 ms |

Both series passed 30 of 30 checks. Each column shows medians over five launches, or ten samples for the repeated image. The second series started faster on the first image and took longer on the warm tasks. At 415 ms, the two-step task took 72 ms longer. Each launch starts a new app process, though the Mac can still cache model files. The two-step task runs last, with Qwen already warm, and takes three planner calls. This is a test of planning and feedback on fixed inputs. A real app also has to respond, redraw and expose its updated state.

The hosted results below are from the earlier run. No paid requests were made for the second series.

## What does a faster answer cost?

The local planner can return a button choice quickly. Reading a number, comparing rows and working out a total put different demands on it. We gave the optional Qwen3.5-0.8B Q8_0 configuration the same 24 short reading questions twice on this Mac.

| Question | Reasoning off | Reasoning on, 256-token budget |
| --- | ---: | ---: |
| Copy a value | 9/10 | 8/10 |
| Compare values | 2/6 | 6/6 |
| Do arithmetic | 1/6 | 4/6 |
| Identify missing information | 1/2 | 2/2 |
| **Total correct** | **13/24** | **20/24** |
| Median first visible answer | 24.5 ms | 1,733 ms |
| Median complete answer | 42 ms | 1,742 ms |

The faster setting got just one of six calculations right. Even with reasoning on, the model missed two. For a real bill, let the spreadsheet calculate and verify the formula. The launch film shows an example with sample data.

**How we ran it.** We sent synthetic text directly to the warm loopback server using the current reading prompt, temperature zero, streaming on and the two thinking settings in alternating order for each case. Times start before sending a request and end at the first content token or the end of the stream. The test excludes app launch, speech, screenshots, clicks and window verification. Scoring used a case-insensitive match after trimming whitespace, a dollar sign, quotes and terminal punctuation. All rows count, including wrong answers. The sample is small, with one attempt per case per setting.

A second run started a new server for each reasoning budget. Reducing the token limit did not preserve accuracy.

| Token budget | Correct out of 24 | Median complete answer |
| ---: | ---: | ---: |
| 32 | 7 | 272.5 ms |
| 64 | 13 | 490 ms |
| 96 | 11 | 695.5 ms |
| 128 | 11 | 906.5 ms |
| 192 | 15 | 1,333.5 ms |
| 256 | 20 | 1,774.5 ms |

[Questions and accepted answers](benchmarks/reading-cases.json) · [Paired runs](benchmarks/reading.csv) · [Budget sweep](benchmarks/reading-budgets.csv)

## First December 17 comparison

[Five local runs](benchmarks/turns-local.csv) · [One Codex run](benchmarks/turns-terra.csv) · [Previous results](benchmarks/terra.csv)

| Simulated task | Local Qwen, previous | Local Qwen, first series | Terra, previous | Terra, latest |
| --- | ---: | ---: | ---: | ---: |
| Identify a blue tile on first use | 1,185 ms | 1,129 ms | 3,524 ms | 3,281 ms |
| Find the largest count | 1,815 ms | 1,657 ms | 2,179 ms | 1,923 ms |
| Add three counts | 1,802 ms | 1,609 ms | 1,948 ms | 1,897 ms |
| First press in the two-step task | 71 ms | 67 ms | 3,365 ms | 2,054 ms |
| Finish the two-step task | 393 ms | 343 ms | 8,141 ms | 5,730 ms |

The previous column comes from one run per planner. The second local column gives medians across five launches, with 30 of 30 checks successful. The local two-step task took 342–350 ms in total. Starting the model and recognising the first image took **574–10,935 ms**. Repeating the same image in one process took a median 19 ms across ten checks. Fresh screens can take substantially longer.

The latest Codex run used one generated tile, two text questions and a simulated task with three model calls. All four passed through the app’s Codex adapter on a ChatGPT plan with GPT-6.1 Terra selected. The repeat-image trials were omitted to limit usage to six calls. A separate restricted test process had failed during startup before sending anything. These are the results from the working app adapter. No API key, personal windows, microphone or private files were used.

Each run uses a fresh debug process. The simulated task starts after the image and text work, with the model already available. The first accepted press and the final state are timed separately. System load and server latency differed. A film was rendering during the latest Codex run. A single remote trial cannot establish a general speedup or a comparison with another product.

## Native app checks

Cloudy now compresses foreground screenshots off the main thread. At 1024 × 576, median wait for a queued UI job during compression fell from 3.22 ms to 0.007 ms. Compression itself took slightly longer, from 3.21 ms to 3.33 ms. All 180 paired JPEGs were byte-identical across three sizes. This isolates UI responsiveness during image encoding. It does not measure microphone or model latency.

### Four windows, one foreground app

[All 12 background runs](benchmarks/background-recheck.csv) · [Earlier window measurements](benchmarks/windows.csv)

A signed debug build opened four disposable Mac windows in four processes. Each received a text change and a button press through Accessibility, then another verified batch through MCP. The menu step read a deeply nested tool, checked the key binding and pressed a separate menu command exactly once. The target counter had to advance while the neighboring one stayed put. A two-planner trial followed in two of every four launches.

| Test conditions | Completed | Pointer movement during completed runs | Two local planners verified |
| --- | ---: | ---: | ---: |
| While compiling a clean build | 3/4 | 2 | 1 |
| Standalone, foreground app fixed | 4/4 | 1 | 2 |
| While building the release tests | 4/4 | 3 | 2 |

One attempt timed out after 6,956 ms waiting for a test app to announce its window. It never reached the menu or planner. **All 11 runs that reached the menu verified the change.** The foreground app stayed the same throughout those runs, so these data cannot establish behavior across app switches. Separate tabs in one browser process were outside the test.

| Two simultaneous jobs | First accepted action | Verified result |
| --- | ---: | ---: |
| Built-in Qwen option | 525 ms | 1,075 ms |
| Optional community variant | 442 ms | 953 ms |

Medians across the five completed pairs start when the two jobs are submitted, after launch and model readiness. Each job reads a window, selects a control and checks the changed counter. These real-window jobs took longer than the simulated warm task. Neither configuration met a 300 ms first-action target here. The tests do not use a microphone.

For both series during compilation, the test guard allowed switching between unrelated apps. It stopped on activation of Cloudy or any test target. The standalone series required an unchanged foreground app. The fixture records whether the pointer moved and excludes app names and content.

The window motion check used Cloudy’s own moving test panel. VideoToolbox encoded five frames, the motion detector retrieved two earlier images and the buffer was cleared on stop. Audio was disabled. No camera, microphone or user application was captured.

A separate set of 50 conversation checks passed with controlled captions and speaker labels. It includes short answers, a missed clause, an interrupted hold, a later retry and a change of goal. This tests turn handling. Accuracy for your voice in a busy room remains unmeasured.

With Voice settings open and the microphone idle, the app used 4.80 seconds of CPU time over 12.01 seconds before the mascot animation change. After moving the repeating motion to Core Animation, it used 0.07 and 0.04 seconds in two 12-second checks. That works out to 40.0%, 0.6% and 0.3% of one core, respectively. These short samples measure idle UI work on this Mac. They cannot predict battery life or speech latency.

## Model selection and local speech

[Raw planner run](benchmarks/terra.csv) · [Finalization samples](benchmarks/finalization.csv)

The signed debug build ran six checks per planner. Each answered three blue-tile questions, found the largest count, added the counts and completed a two-screen task using three planner calls. Both passed all six. The rows below compare one new run per planner with the previous recheck. That recheck used three Qwen runs and one Codex run with the account default. The earlier model ID was not recorded. Hardware load and service time vary, so a difference here does not establish a model ranking.

| Planner | First simulated press, previous | First simulated press, new | Completion, previous | Completion, new |
| --- | ---: | ---: | ---: | ---: |
| Local Qwen | 69 ms | 71 ms | 348 ms | 393 ms |
| Codex, default then explicit GPT-6.1 Terra | 4,050 ms | 3,365 ms | 11,080 ms | 8,141 ms |

In **Settings → General → Codex model**, pick a compatible model before running the benchmark. This test used a generated solid-blue tile, a fixed list and a simulated window. No account or screen content appears in the fixture.

Five replays of one public LibriSpeech clip measured how long Parakeet v3 took to produce the final caption after the end signal. Median times were **6 ms** on an exact key-release match, **7 ms** on a matched quiet pause and **95 ms** when the changed audio needed decoding again. The first two cases reused work done before the end signal. These are separate inputs. The numbers exclude the wait for silence, speaker matching, model planning and desktop response. Live microphone accuracy remains unmeasured.

## Chrome, background work and voice continuity

**[15 verified Chrome tab operations](benchmarks/chrome-tab.csv)** across three fresh Chrome profiles on this Mac. Each session received five final captions in order, through one signed debug instance of Cloudy. Create a tab, select the previous tab, move forward and create two more tabs. The median from final caption to a verified tab change was **104 ms**. The range was 65–557 ms and 14 of 15 finished within 300 ms. The independent check column includes a second accessibility read and a minimum 35 ms wait. It is measured from the same start. The pointer stayed still.

These timings exclude microphone capture, recognition, app launch and planner calls. The browser was already active. Earlier diagnostic runs in development hit an incomplete menu scan or lacked a verified result. The table covers all three runs immediately after switching Chrome to scoped menu lookup. There is no matched before-and-after timing for the same tab sequence.

**Four background windows** completed independent accessibility actions and four MCP sessions in one signed local fixture. The foreground app stayed unchanged while pointer activity was observed. This checks separate app processes. It does not measure four jobs in one browser or a named third-party integration.

**Local voice** recognized the same public LibriSpeech utterance twice on one Parakeet worker with 75 seconds between utterances on the audio clock. The test feeds audio directly, without a microphone or wall-clock sleep. In a separate speaker-filter check on 40 readers, matching-speaker accepts rose from 186/191 to 191/191 on excerpts up to four seconds. Other-speaker accepts stayed at 16/7,449. Truncating clips to 800 ms gave 179/191 matches and 68/7,449 other-speaker accepts. The comparison uses three consistent enrollment samples per reader. These clean recordings cannot predict recognition in a shared office.

## Recheck against the GitHub baseline

[Published runs](benchmarks/planner.csv) · [Pre-fix replay](benchmarks/precheck.csv) · [Recheck](benchmarks/recheck.csv) · [Recognition](benchmarks/speech-recheck.csv) · [First spoken reply](benchmarks/replies.csv)

These numbers compare the same fixtures on the same Mac. Values are medians in milliseconds. The earlier recheck passed 18 of 18 local checks and 6 of 6 Codex checks. The original comparison cohort also passed 24 of 24.

| Timing | Published | Recheck | Change |
| --- | ---: | ---: | ---: |
| Qwen, first simulated press | 66 | 69 | +3 |
| Qwen, verified completion | 371 | 348 | −23 |
| Codex, first simulated press | 3,283 | 4,050 | +767 |
| Codex, verified completion | 11,330 | 11,080 | −250 |
| Qwen, first text for a new image | 592 | 642 | +50 |
| Codex, first text for a new image | 4,685 | 4,532 | −153 |
| Parakeet, worker ready | 573 | 974.5 | +401.5 |
| Parakeet, first recording decoded | 266 | 111.2 | −154.8 |
| Parakeet, warm recording decoded | 141 | 177.6 | +36.6 |

Codex took longer to act and finished a little sooner in this run. Each comparison has **one Codex run** and three local runs. Concurrent build activity, server load and startup costs vary. The CLI version was still 0.178.0-alpha.5, using ChatGPT sign-in, account default model and low effort. We did not record the resolved model ID. These measurements do not establish a performance improvement or a change of model.

The historical figures come from the [published benchmark](https://github.com/sonukumar-87/Cloudy/blob/abb097e8b1a76c783d2f4f6791547435913ba909/BENCHMARKS.md). A separate one-run replay before the new completion check recorded 124 ms to first press for Qwen and 3,556 ms for Codex. The recheck used a separate Debug bundle built from the updated source with the same on-disk weights. It required a complete Codex message before treating a turn as successful. The later reply preparation runs only during live voice use and does not enter the planner benchmark.

Run `python3 -IB tools/benchmark-report.py --compare` to calculate all planner changes. Add paths to complete run CSVs to compare your own runs with the published baseline. The report counts failures and uses successful timings for the medians. To test the calculator offline, run `python3 -IB tools/test_benchmark_report.py`.

### Local speech and spoken replies

The speech recheck reused the six public test-clean recordings from one LibriSpeech reader, in the same order. Each of three fresh Parakeet processes received the same six inputs. The table pools fifteen warm decodes. All three processes produced the same text for each clip. Only the short reference phrase was checked verbatim through the live-input code with prerecorded speech. All four model file hashes matched. The timings omit capture, silence detection, the planner and desktop actions.

For **spoken replies on this Mac**, the first system-voice audio buffer took 4,186 and 1,908 ms in two fresh processes. With silent preparation already complete, the first reply took 256 and 211 ms in two other processes. Preparation itself took 1,329 and 2,865 ms. The four finished replies were byte-identical. This is an offline first-buffer measurement with “Your draft is ready.” Actual speaker playback and subjective voice quality were outside the test. No historical reply measurement was published.

Cloudy starts that work once when local spoken replies are enabled and live listening begins. The preparation writer discards its audio. The microphone and the real reply do not wait for it. A quick request can still overlap startup. The hosted voice service was not called.

## Original measurement

[All 66 planner trials including earlier failures](benchmarks/planner.csv) · [Six Mac window results](benchmarks/windows.csv) · [Run the checks](tools/benchmark-planners) · [Calculate medians](tools/benchmark-report.py) · [Implementation](App/WorkspaceSelfTest.swift)

**What these results cover.** The planner trials measure visual recognition, two questions about screen text and a simulated two-screen action. The window trials time real macOS controls. A check passing in a simulated app does not establish that a person can complete the same task by voice.

## Same inputs, two planners

| Scenario | Local Qwen, final three runs | Codex subscription, one run |
| --- | ---: | ---: |
| First small image, time to first text | 464–593 ms | 4,685 ms |
| Same image repeated twice per run, first text | 12–14 ms | 3,156–3,559 ms |
| Largest count, complete answer | 1,614–1,708 ms | 4,346 ms |
| Sum, complete answer | 1,588–1,729 ms | 4,121 ms |
| Two screens, first simulated press | 65–66 ms | 3,283 ms |
| Two screens, completion including verification | 364–386 ms | 11,330 ms |
| Passed checks | 18/18 | 6/6 |

The final local numbers are from `repeat1` through `repeat3`. Codex is from `planner-after`, the same prompt suite on the earlier build after fixing empty attachments. The subsequent changes targeted local inference. The account’s default Codex model was requested at low effort with Codex CLI 0.178.0-alpha.5. Its resolved model ID was not recorded. No direct API-key benchmark was run. These results cannot establish which billing option is faster, nor identify Skydive’s backend.

These are **four distinct tasks**, one repeated three times, using small known inputs. The development set was used during tuning. Pass counts measure repeatability. They provide no estimate of general desktop ability. Repeated identical pictures may benefit from caching. The first image includes process startup and local model loading or CLI launch, excluding the prior sign-in status check. Timing starts immediately before dispatch and ends at the first nonempty text delta or the complete result. The CSV uses −1 when first output was omitted or never received. Attempts count planner invocations, including rejected requests, and cannot be used as a billing record.

### What counts as success

1. Three identical generated 128 × 128 JPEGs per run. Return only the color name, blue. The concatenated text stream must match the completed result.
2. Read three labeled counts from a synthetic accessibility row. Choose the largest by name. The exact expected answer is Alder.
3. Sum those three counts and return just 35. Any extra text beyond surrounding punctuation fails.
4. A simulated wizard changes its control IDs after Next. The previous ID now points to Back. Cloudy must choose Next, then Finish, then verify the final state. Any other press, field edit, scroll, incomplete job or false completion fails. This uses the window agent loop with a synthetic accessibility surface. There is no real mouse click.

Local used Qwen3.5 0.8B Q8_0 with its matching projector, llama.cpp b13368, Metal, Flash Attention, 32,768 context and two server slots. Managed local planning uses deterministic decoding. Cloudy allows up to 256 reasoning tokens on read-only window questions and leaves reasoning off for direct actions. Both planners received the same task data with their respective production adapters. Codex used a fresh ephemeral thread per request on a reusable CLI process.

### Earlier failures retained

| Run | Finding |
| --- | --- |
| Initial development probes | A color fixture used the wrong color space. Replaced it with explicit RGB bytes. A separate in-memory preference fixture forgot the selected provider and ended early. Both incomplete probes are excluded from the matrix. |
| planner-mac | The CLI image tasks worked. Cloudy passed empty bytes as a picture on text-only jobs. All three such cases failed before inference. Local missed both numerical questions. |
| planner-after | Omitting the empty attachment fixed all three Codex failures. The local model still missed the numerical questions. |
| planner-local-reasoning | Added extra reasoning for local read-only questions. The largest-item result improved. The sum was wrong. |
| local-final1–3 | Sent decoded accessibility text with real line breaks. Both number questions passed each time. One of three wizard runs failed. |
| repeat1–3 | Set temperature to zero for managed actions as well as questions. All three complete runs passed. More varied inputs are needed before treating the improvement as general. |

## Real app windows on the Mac

Each run created four separate test app processes. Cloudy checked distinct fields and counters, a combined SDK client, four MCP sessions, a menu command and independent cleanup. Two local agents then worked concurrently on separate windows. One used official Qwen, the other a community Q8 variant. No hosted calls were needed. This does not test two tabs in one process.

| Run | Local dispatch | macOS accepted | Independent readback |
| --- | --- | ---: | ---: |
| fullnative3 | Exact, unique control via Accessibility | 248 / 252 ms | 733 / 612 ms |
| fullinfer3 | Both local models interpreted the request | 503 / 567 ms | 1,236 / 1,110 ms |
| fullinfer4 | Both models, pointer activity observed | 568 / 615 ms | 1,251 / 1,142 ms |

Times are from job submission, with the windows already selected. Each pair lists community then official Qwen. Acceptance is the return of the Accessibility operation. Verification is a fresh independent read of the expected counter. The foreground app stayed unchanged in all runs. The monitor saw pointer activity during the third run. It cannot identify who moved the pointer. Compiles overlapped part of this series. The under-300 ms goal was reached only on the direct button path in these Mac tests.

A separate Apple Chess trial used Stockfish 19 locally. Cloudy verified 36 moves over about 342 s and White won. A stationary cursor check found all 64 board squares. The game measures engine integration and continuity. It does not measure either language model’s chess ability.

## Local speech recognition

On the same Mac, a single Parakeet TDT v3 int8 process took 573 ms to report ready. Six public LibriSpeech recordings were decoded one at a time, using up to the first seven seconds of each. PCM was delivered at 16 kHz mono. Timing starts at the local pipe write and ends when the complete text is received.

| First recording | Next five recordings, same worker | Warm median |
| ---: | --- | ---: |
| 266 ms | 81, 142, 141, 141, 122 ms | 141 ms |

The recordings and model were already present. Resampling, microphone capture, waiting for silence, speaker checks and desktop actions are outside these times. The 295 ms short pause alone can exceed a fast decode. These figures cannot establish a 300 ms voice-to-action time. No comparison with Whisper, a live microphone or hosted transcription was run in this test.

The first public recording initially gained an extra word with the shorter buffer. Copying 400 ms of existing audio ahead of the detected onset corrected it in the same fixture. Both hands-free and key release produced one complete matching final. This checks a specific regression on a known utterance. It does not establish an overall error rate.

## Reproduce on a development Mac

To check the two local series from the committed data, run each report separately. The two-step task is labelled `wizard`. For text-only answers, a first-action value of `-1` means no press was expected.

```sh
python3 -IB tools/benchmark-report.py benchmarks/turns-local.csv
python3 -IB tools/benchmark-report.py benchmarks/turns-local-recheck.csv
```

Follow the [build prerequisites](README.md#build-on-your-mac) first. Use a signed debug build with the project’s local model files. Quit any running copy first. The first two commands install the pinned local files and build the app. Skip the download when files are already verified.

```sh
tools/setup-local-models --download --with-stockfish
tools/build-app
tools/benchmark-planners
```

To include hosted requests, sign in using ChatGPT in Codex and explicitly opt in. This uses plan capacity. Only the synthetic tile, generated rows and fixed tasks are supplied to the planner. The comparison does not read the microphone, personal windows, desktop, task history or a stored API key.

```sh
tools/benchmark-planners --include-codex
```

The current harness asks the image question three times. The archived six-call Terra recheck used one image question. Its CSV identifies the provider only, so keep the model selection with the run notes. The CSV alone cannot verify the resolved model ID.

Exit 0 means every scenario passed, 1 means at least one failed and 2 means incomplete results or missing prerequisites. Keep CSV files from every attempt. The harness is excluded from release builds.

Run `python3 -IB tools/benchmark-report.py` to recompute the comparison from the archived results without starting Cloudy. The archive includes nine failed trials in earlier builds. The comparison groups are the final runs identified above. To compare new results, pass the paths of the matching `.build/Benchmarks/run.*/results.csv` files as arguments. Keep different builds, devices and model configurations separate. The report rejects incomplete or duplicated trials and counts failures in the denominator. Latencies use successful trials. P95 uses the nearest rank and is omitted for groups under 20 successful samples. A first timing for the wizard means a simulated press. For the tile it means the first text. The two counting tasks record only the complete answer.

For the live window checks, keep the signed debug build, grant Cloudy Accessibility and Screen Recording, and build the signed test fixture below. The two-model run requires the optional community model from [local setup](docs/local-setup.md). The first invocation may use the native path. The second requires interpretation.

```sh
tools/build-window-fixture
open -g -W Build/Cloudy.app --args --workspace-self-test --while-working --combined-client --with-local-planner --background-menu --four-windows
open -g -W Build/Cloudy.app --args --workspace-self-test --while-working --combined-client --with-local-planner --background-menu --four-windows --infer-control
```

The background CSV records four launches per series. Run the second command twice, once without `--combined-client` and once with it. Repeat that pair with both `--with-local-planner` and `--infer-control` removed. The two series under compilation also used `--switch-apps`, a debug fixture option that requires `--while-working`. Blank timing cells mean that stage was not reached or requested. A false stage flag on a failed launch means it never passed that stage.

For a broader release study, use fresh documents and unseen tasks, repeat across multiple Macs, report failures alongside median and p95 timings, and separate cold from warm starts. Include end-of-speech, recognition, first action, verification, timeouts and the proportion of tasks that need intervention. This round did not test a real microphone, paid API comparison, independent users or continuous two-hour use.
