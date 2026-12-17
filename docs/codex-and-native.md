# When does Cloudy need to call Codex?

**December 17, 2026 · Apple M4 Pro with 48 GiB of memory · macOS 26.6**

“New tab” and “Which of these buttons names a tree?” can feel like the same sort of request. They have different costs. A browser can advertise its New Tab shortcut in a menu. A question about a picture may need a model to interpret it. We tested those paths separately.

[Matched Codex requests](#six-matched-codex-requests) · [Instant commands](#which-commands-skip-planning) · [Native Mac windows](#what-real-windows-add) · [Limits](#what-this-doesnt-test)

## Six matched Codex requests

We downloaded [Freefall 0.3.0 at 8fc22dd](https://github.com/walidboulanouar/freefall/tree/8fc22dd0255aebf05d1aa777dd2920ebdcdd472a) and ran its actual Python ChatGPT provider. We ran the Swift planner from Cloudy’s Preview 1 code before making the button and shortcut changes below. Both used a ChatGPT sign-in, the same local Codex CLI build (0.178.0-alpha.5), GPT-6.1 Terra and low reasoning effort. The model catalog on this Mac listed low as its lowest supported effort. No API key was used.

| Time after warm-up | Cloudy | Freefall |
| --- | ---: | ---: |
| Correct target | 6 of 6 | 6 of 6 |
| Median to first parsable click | **2,662.5 ms** | **3,698 ms** |
| Range for the first parsed click | 2,401–4,025 ms | 2,976–4,312 ms |
| Median to the end of the turn | 2,960 ms | 5,637 ms |

Cloudy returned a parsable click first on four of the six pairs. Freefall was first on the other two. **This sample does not establish a general speed advantage.** The two providers format requests differently and the service can vary between calls. Neither met a 300 ms target for this visual task.

<details>
<summary><b>Prompts, timing and scoring</b></summary>

Each adapter received the same six locally generated 960 × 600 JPEGs and matching requests, one at a time. Each image contained four choices. No user screen, microphone, Accessibility rows or live app controls were supplied. Only the scorer knew the expected hit rectangle. Two requests named the target directly. The requests covered direct recognition, a word category, arithmetic, a planet and units of time. The adapters used their normal command formats and instructions. Freefall’s model calls used its macOS app-client prompt and the dynamic command tool. Cloudy used its desktop agent instructions and a manually constructed example of screen context.

We alternated which adapter went first and ran the six pairs in two warmed blocks of two and four. The first block exposed a scoring issue. We stopped, checked it, then finished the remaining four pairs. There were 12 model requests in total. We excluded sign-in, discovery and warm-up. The warm-up intervals differ by design, so these results cannot compare cold starts.

The click timer stops at the first parsable click. The full turn must contain one valid click inside the expected rectangle. An initial pointer move or a final completion marker is allowed. This measures parser output, before live policy checks or delivery. No system event was posted. The first two Freefall results contained a click followed by a completion marker. Our original scorer rejected the marker. We verified the coordinates, counted the single click and corrected the scoring rule. All 12 original timings were retained. No failed result was replaced by another request.

[All paired timings, prompt text, target rectangles, coordinates and image hashes](../benchmarks/codex-matched.csv). The final column group records the expected rectangle in image pixels. The optional RPC column contains only Freefall’s thread-start and turn-start request times. A blank means that value was not instrumented.

</details>

## Which commands skip planning?

The revised shortcuts and button sequences below were tested on the [development branch](https://github.com/sonukumar-87/Cloudy/pull/1). Preview 1 predates these changes.

Freefall [checks for a routine command](https://github.com/walidboulanouar/freefall/blob/8fc22dd0255aebf05d1aa777dd2920ebdcdd472a/src/freefall/server/session.py#L1108-L1120) before asking a model. Its [Codex adapter](https://github.com/walidboulanouar/freefall/blob/8fc22dd0255aebf05d1aa777dd2920ebdcdd472a/src/freefall/providers/chatgpt.py#L741-L943) keeps a local app-server warm and can return commands through a tool during the turn. [Cloudy’s adapter](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/App/CodexPlanner.swift) also reuses workers. It starts a new read-only thread per request. In the foreground it can accept a complete command line while the turn is still running. Background operations are validated as a batch.

Both implementations received the same English requests and target app names. Cloudy received synthetic menus. Freefall’s instant matcher received its usual platform, app, pointer, geometry and optional scroll history, followed by its offline safety check. We scored what each could prepare immediately. A deferred prompt can still succeed after a screen read or a model turn.

| Standalone commands with a matching immediate plan | Before changes (Preview 1 shortcut logic) | Cloudy development build | Freefall 0.3.0 |
| --- | ---: | ---: | ---: |
| Browser | 13/17 | 15/17 | 11/17 |
| Writing | 2/11 | 2/11 | 3/11 |
| Window management | 0/5 | 0/5 | 0/5 |
| Pointer and scrolling | 2/5 | 4/5 | 5/5 |
| **Total** | **17/38** | **21/38** | **19/38** |

The 38 actions are part of 50 prompts. The other 12 include a question, follow-ups and cases where an immediate action may be inappropriate. We also ran 16 variations with different targets or context. [All 66 results](../benchmarks/instant-comparison.csv) include the original and revised decisions, including misses.

Cloudy learned to use the focused browser’s actual Reload command and to scale a full or half page of scrolling to the visible window. A separate app-name check stopped treating “a new tab and search for maps” as an application. The instant matcher deferred that request in both builds. Freefall handled some writing and scrolling prompts that Cloudy deferred. Cloudy could resolve “Open another tab” in Safari, where Freefall proposed opening “another tab” as an app or folder.

## What real windows add

For “Please press Next then press Finish”, [Preview 1 with Codex](https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.1/benchmarks/turns-terra.csv) took 2,054 ms to the first press and 5,730 ms through completion in a single simulated run with three model calls. For explicit sequences on Codex and built-in Qwen profiles, the updated code binds each title to one eligible, enabled Accessibility button. It verifies the change before reading the next page. If the next destination is unclear, the agent can wait, scroll or ask for help. A completed first press no longer counts as permission to repeat it.

| Updated source | First accepted press, median | Both presses verified, median | Correct | Model requests |
| --- | ---: | ---: | ---: | ---: |
| Simulated Next → Finish | 4 ms | 49 ms | 12/12 | 0 |
| Two simultaneous native windows | 343.5 ms | 893 ms | 6/6 | 0 |
| Four simultaneous native windows | 396 ms | 1,042.5 ms | 8/8 | 0 |

[Simulated runs](../benchmarks/named-buttons.csv) · [Native runs](../benchmarks/native-buttons.csv)

We selected the Codex profile with the planner disabled for these 12 simulated runs. The in-process fixture changes immediately and reuses a control number on the next page. The 4 ms value measures local selection and dispatch to a fixture. Real window response, microphone input, recognition, and hosted inference are absent.

For native runs we used a signed debug build and separate inactive macOS test windows. Each received an independent Accessibility batch and a separate MCP batch. Each job then requested two presses of its Increment button. The timer begins at job submission, after fixture startup. The first timestamp is the first acknowledgement. The second is the final in-job verification. An independent read then had to show the expected field and a count of four. We recorded three two-window runs and two four-window runs. We assigned a Codex or local profile ID directly and supplied a planner that would fail the test if called. Neither model was running for those jobs. Blender was rendering on the same Mac during this series.

Three earlier launches stopped during setup. One log showed a window missing from the onscreen inventory. The other two reported a stale target without identifying the cause. We made the disposable windows available across Spaces and reran them. The app still requires a valid visible target. We also ran separate smoke and profiling checks before this series. The table contains all five runs of this first reviewed build. The preview DMG is unchanged.

### Recheck after fixing pause and resume

We repeated the same five runs after removing redundant command parsing and two internal timing probes. The updated agent keeps the last verified press and checks for stale controls after a pause. No inference was allowed in either series.

| Inactive windows | Verified jobs | First acknowledgement, median (range) | Both presses verified, median (range) |
| --- | ---: | ---: | ---: |
| Two at once | 6/6 | **221 ms** (203–374) | 587.5 ms (516–770) |
| Four at once | 8/8 | **294.5 ms** (267–309) | 739.5 ms (725–773) |

[All 14 recheck timings](../benchmarks/native-resume.csv). Two runs saw pointer activity and still completed. The foreground app stayed in place. This tests the inactive-window driver. It does not demonstrate that foreground jobs keep control of a shared pointer. Load and scheduling varied during the two series, so timing differences cannot be attributed to any one change.

We also interrupted synthetic two-button tasks before dispatch, during delivery, during readback and while the page changed. The earlier code failed nine of 24 checks by losing progress or using an old destination. All 24 checks passed after the fix. A separate set of 10 checks caught four more failures when loading rolled back or a button returned late. After Cloudy started checking the page counter and keeping track of the old button during pauses, all 10 passed. These interruption checks are separate from the timed window jobs.

In two additional signed checks after the last fixes, the two-window jobs acknowledged the first press in 222 and 235 ms and verified both in 559 and 566 ms. Pointer movement during this run did not stop either job. Four simultaneous jobs under build and test load took 371, 409, 426 and 472 ms to the first acknowledgement and 1,051–1,086 ms through verification. All six jobs finished with the foreground application unchanged. The four-window check missed a 300 ms first-action goal. We kept these checks separate from the five-run series.

## What this doesn’t test

This does not measure either product from the last syllable to the first click. Speaker identification, microphone input, transcription, live navigation and long task success need separate tests. We did not run an identical test against OpenAI Skydive or the paid API. [OpenAI describes Skydive’s own voice and screen experience](https://openai.com/index/meet-skydive/). These results do not establish what internal model or transport it uses.

For Freefall we also ran selected upstream tests covering Codex, commands, voice recovery, local planning, MCP and retries. **743 passed, one skipped, two TCP cases were deselected.** The skip was caused by an absent protocol document. Five of those tests also ran against the previous version and failed on the [0.2.0 checkout](https://github.com/walidboulanouar/freefall/tree/9f629e494186bab87a19731037c3d03981a15d91). Those counts refer to software tests. They are independent of the six paired model tasks.
