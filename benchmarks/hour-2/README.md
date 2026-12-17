# An extra hour with Cloudy

**18 December 2026 · M4 Pro · 48 GiB · macOS 26.6**
We ran a continuous test for **60 minutes and 2.757 seconds** on the same Mac as the [90-minute test](../preview-3/README.md). Separate jobs compared planners, exercised Mac windows and checked fixes. The two durations describe two runs. Each had its own start and finish.

![Results for 20 matched tasks, two edit sets and background checks](results.png)

## Which model should I use?

Use local Qwen for clear labels and simple edits. For multi-step work with complex screen context, the stronger result here came from **Codex CLI with GPT-6.1 Terra at Low effort**. It runs remotely using a signed-in ChatGPT plan. Compare it with the built-in Qwen3.5 0.8B Q8_0 on this Mac. Choosing Local only keeps the hosted planner disabled. The local model made errors with arithmetic and time.

| Same 20 tasks | Completed | Median elapsed across all attempts | Tasks using inference | Model calls |
| --- | ---: | ---: | ---: | ---: |
| Codex CLI · Terra · Low | 20/20 | 4.15 s | 16/16 passed | 27 |
| Qwen · local | 8/20 | 1.66 s | 4/16 passed | 24 |

Both configurations completed four direct field edits without a model. Those included a Japanese station name, a literal formula and similar field labels. The formula check tested entry, not calculation. The other 16 attempts had median elapsed times of **4.49 s for Terra** and **1.71 s for Qwen**. Quick failures lower these times. For successful Terra tasks with inference and a dispatched action, median time to first dispatch was 3.85 s. Qwen's four successful inference tasks were answers and had no dispatch.

**Method.** Each model saw the same 20 requests, one turn at a time, with staggered starts. Both used their respective Cloudy planning paths. A test adapter supplied isolated controls, generated window images and accessibility rows. The models supplied real responses. A pass required the correct end state, outcome and input cleanup. Questions required the exact answer with an unchanged window. We excluded speech. Other work ran at the same time, so this is a practical sample on one busy computer. The results do not rank other products or measure a private Skydive service.

**Where local missed.** Qwen passed the early meeting, duplicate room, budget and nonzero inventory questions. It missed four typing requests including Hindi and emoji, one replacement, two zoom changes, three formatting requests and two longer questions. That makes 12 misses in total. See [every matched task](pair.csv). Only the first run counts for this comparison.

## What changed after those misses?

The [development changes](https://github.com/sonukumar-87/Cloudy/commit/077aebfbcda3790ba5d3b77e4fbae85f973b9cdd) are newer than the Preview 3 download.

| Separate check | Result | What it covers |
| --- | ---: | --- |
| Verified | 16/16 · 157 ms median | Literal typing, accents, Japanese, Hindi, emoji, selection changes, zoom and text styles |
| Scale | 16/16 · 109 ms median | Currency, Arabic, decomposed accents, mixed scripts, exact spaces, replacement after an emoji and different zoom wording |
| Background window replay | 100/104 → 104/104 | Duplicate input, false completion, unwanted clicks on questions and a field whose label changed |

The edit sets used real local inference where needed. Five formatting requests used direct actions across the two sets. The test editor now supplies more selection and style information. These sets were used while debugging, so they are targeted retests. They do not replace the 8/20 result. One early retest picked the wrong zoom direction. A subsequent test reached 90% but could not confirm it. Cloudy now passes the previous percentage to the local verifier when it can match the control.

The background replay used deliberately bad planner replies as well as valid and overlapping jobs. An expected stop or clarification counts as a pass when no action should occur. [Edit checks](recheck.csv) · [Window checks](window-guard.csv)

## When is a screenshot worth it?

The same 12 questions were tested with only text labels and with labels plus a picture. We changed one part of the request path during development so a question after a sentence of context could reach the reading planner.

| Configuration | Labels only | Labels plus image |
| --- | ---: | ---: |
| Reasoning disabled | 5/12 · 138 ms | 3/12 · 552 ms |
| Original routing, 10 of 12 requested reasoning | 8/12 · 4.94 s | 8/12 · 4.75 s |
| Updated routing, all 12 requested reasoning | 8/12 · 1.89 s | 8/12 · 4.62 s |

The updated router recognized both longer questions. Qwen still gave a wrong split and missed an overnight shift. One text-only attempt ran for 33 seconds before the model stopped without a complete reply. Both inputs missed a train cutoff and a stock adjustment. These were small sets with visible labels. A visual question about a diagram or location can still need pixels. [All six runs](readings.csv) list the original fast runs as Words and Visual, the original reasoning runs as WordsLong and VisualLong, and the final pair as Labels and Camera.

## What lasted an hour?

A single background process ran **346 batches** covering **61 distinct case IDs**. It rotated multilingual notes, correction mid-task, repeated directions, keyboard typing, punctuation, zoom and formatting with pauses. The four larger checks ran at minutes 0, 20, 40 and 60. All keys were released after every check.

| Test group | Passed | Scope |
| --- | ---: | --- |
| Mixed batches | 684/684 | Repeated controls with planned pauses |
| Four 52-case checkpoints | 180/208 | Includes six requests per checkpoint without a usable planner |
| Combined | 864/892 | Control checks, including supplied commands and intentional planner outages |

| Input to the control run | Passed |
| --- | ---: |
| finish only | 20/20 |
| guidance echo | 138/138 |
| none | 329/333 |
| offline refusal | 0/24 |
| scripted actions | 308/308 |
| scripted choices | 69/69 |

The same seven requests missed at each checkpoint. With the fallback deliberately unavailable, the two-step zoom, selected text size, bold, arithmetic, note entry and repeated-space typing could not finish. In the seventh, the calculator showed 7 but Cloudy could not confirm the first press and stopped before + 5 =. These failures stay in the total. The control run is an endurance check with a mixture of direct, guided and scripted actions. It does not measure an hour of autonomous inference or microphone use.

**Real windows.** Four checks used real test windows at minutes 12, 27, 44 and 57. All four passed. We verified a menu in two windows twice, two presses apiece in four windows, and two presses apiece in two windows. Each check included separate Accessibility and MCP operations. The minute 44 run recorded four foreground switches between other apps and pointer motion while both sequences completed. We did not test concurrent edits to the same document. The controls were test apps, so user content stayed out of model requests.

**Drawing.** Two additional offscreen runs each passed 33/34 strict checks. At one waveform edge, opacity differed by one level out of 255. A separate Core Graphics stroke showed the same difference. The guide geometry alone did not prove the board was empty after partial erasure. The previous 90-minute report covers separate Blender and multi-display tests.

**Regression checks.** The non-speech suite passed 1,209 tests and skipped one user-selected-image test. Under the extra process sandbox the speech suite reported 18 issues. All 58 passed in an isolated rerun without that wrapper. These tests used public recordings, never the user's microphone. Another 22 MCP checks passed.

## Check the numbers

Run `python3 -IB verify.py` inside this folder. The script reads five CSV files and makes no network or model requests. In [the control timeline](controls.csv), `batch_end_ms` measures elapsed wall time since startup and is shared by cases from the same batch. `total_ms` measures one attempt. `first_ms` is blank when no action ran. `pass` requires both state and behavior. The published files contain case identifiers, outcomes and timings. They omit screenshots, audio and request text.
