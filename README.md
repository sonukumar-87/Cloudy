<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/"><img src="App/Resources/CloudMark.png" width="148" alt="Cloudy, a smiling lavender cloud with a blue cursor"></a>
</p>

<h1 align="center">Cloudy</h1>

<p align="center">
  <strong>An open-source alternative to Skydive for Mac.</strong><br>
  Speak or type a request. Cloudy can show you where to click or work in another window while you type.
</p>

<p align="center">
  <a href="#install-cloudy"><img alt="Apple silicon, macOS 26 or later" src="https://img.shields.io/badge/Apple_silicon-macOS_26%2B-abbcff?style=flat-square&amp;labelColor=25264f"></a>
  <a href="#choose-a-model"><img alt="Local AI, Codex or API" src="https://img.shields.io/badge/models-local_%C2%B7_Codex_%C2%B7_API-cbc3ff?style=flat-square&amp;labelColor=25264f"></a>
  <img alt="MIT License" src="https://img.shields.io/badge/license-MIT-bae8d4?style=flat-square&amp;labelColor=25264f">
  <img alt="Apache License 2.0" src="https://img.shields.io/badge/license-Apache_2.0-ffbfd8?style=flat-square&amp;labelColor=25264f">
</p>

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#four-moves"><img alt="Watch Four Moves, the 50-second animated demo" src="https://img.shields.io/badge/Watch_the_demo-50_seconds-ffd3a9?style=for-the-badge&amp;labelColor=25264f"></a>
  <a href="https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3"><img alt="Releases and Mac installer" src="https://img.shields.io/badge/Releases-Preview_3-bae8d4?style=for-the-badge&amp;labelColor=25264f"></a>
  <a href="https://www.linkedin.com/in/sonu-k-99a860354/"><img alt="Sonu Kumar on LinkedIn" src="https://img.shields.io/badge/LinkedIn-Sonu_Kumar-bad9ff?style=for-the-badge&amp;labelColor=0a66c2"></a>
</p>

<p align="center">
  <a href="https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.3/Cloudy-0.1.0-preview.3-arm64.dmg"><strong>Download Preview 3 for Mac (DMG)</strong></a> ·
  <a href="#install-cloudy">Install</a> ·
  <a href="CLOUDY.md">User guide</a> ·
  <a href="#cloudy-and-skydive">Compare</a> ·
  <a href="#benchmarks">Benchmarks</a> ·
  <a href="#faq">FAQ</a>
</p>

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#four-moves"><img src="Website/assets/cloudy-guide.webp" width="850" alt="Choose a model, say “Play chess while I work,” then keep editing a poster while Cloudy plays in Apple Chess."></a>
</p>

### Try the Windows and Linux preview

Open the [source preview](Portable/README.md) and choose **Set up**. It works with a keyboard before you install a model. The Mac installer and the timings below only cover macOS.

| Start here | What to try |
| --- | --- |
| **Native** | Say or type “Open Chrome and search NASA satellite photos.” Google receives the query. This path uses no planner or screenshots. |
| **Choose a planner** | Connect Ollama, Codex, OpenAI or OpenRouter. The guide links to Ollama and explains how to install and select a model. |
| **Voice options** | Download Parakeet v3 under **Set up → Listening**. Hold **F8** in Cloudy for one turn. [GPT Live and GPT voices](Portable/docs/voice.md#voice-options) are separate paid options, off by default. |
| **Work mode** | Switch between Act, Guide and Background for supported text editors. On Windows or X11, “Move Chrome to the left monitor” changes displays. “Put Chrome on the left half” tiles the window. Wayland has [more limited controls](Portable/docs/linux.md). |

## In the Mac development build

**Stay in your app.** Click the Cloudy menu bar icon or choose **Cloudy → Quick Controls**. Type a request or press **Talk**. Choose Auto, Background, Guide or Private. **Dry run** previews the route locally without sending the draft or running anything. The recent list shows action categories, times and status. Open the bookmark icon and choose **Pin draft** to keep up to six requests until you quit. Pick one to edit before sending. Right-click the icon for the classic menu.

**Adjust a running task.** When one window task is eligible, set its action pace in Quick Controls. Click the active microphone meter to mute it while the task keeps going. Use Stop to cancel work.

**Use OpenRouter.** Open **Agents & MCP → Models → Other providers**. If **Local only** is on, choose **Allow hosted providers** first. Click **Add OpenRouter…**. Fetch models, choose one and enter its OpenRouter API key. The main bar needs image support. Text-only models can use supported window controls. The public model list needs no key. Requests can go to OpenRouter and the selected model provider, who may charge for use. Fully local mode blocks this option.

**Try it on a line of code.** Select a formula or an error, or point to a single line. Select **Auto** in Quick Controls with drawing on and ask “Can you explain this line?” Cloudy can mark it on screen while the answer appears. If an app hides the selection or there isn’t room for a mark, you may get text alone. The selected planner can receive the current screen and window text. Choose Local only to keep that step on this Mac.

**Check the microphone mid-task.** Say “Can you hear me?” while listening. Cloudy writes back on screen without calling the planner. To stop just one game, say “Cancel Chess.”

## New in Preview 3

**Start talking sooner.** With on-device recognition and spoken replies off, Cloudy received audio in **1.50 s** on the first try and **0.57 s** and **0.36 s** on two restarts. These were three starts on one Mac. Direct input can pick up more room noise.

**Use two models automatically.** Choose a hosted planner in **Settings → Agents → Models** and turn on **Smart routing**. With the built-in Qwen installed, Cloudy can handle simple requests on your Mac and send harder work to your selected planner. **Local only** keeps the hosted route closed.

**Move a window between screens.** Try “Move this window to the other display”, “Make this window smaller” or “Move this window back to the main display”. Cloudy checks where the window landed.

**Check the result.** For a request like `Type "Check tickets" into Body`, a background agent can fill a single matching empty field and verify it locally. Cloudy flags replies that only repeat requested text. It rejects duplicate writes in a background batch and tells MCP clients when zero actions ran.

**Keep a long request together.** Cloudy prepares the speech decoder as you approach the mic. It avoids a second split during a pause and retries a blank section once. It asks you to repeat any section it still cannot hear.

**Know the limits.** Direct input can pick up nearby voices. Busy apps may not expose the controls Cloudy needs. Check calculations and formatting, especially with a small local model. This preview is ad hoc signed. macOS blocked our test copy.

### What Preview 3 fixed

| What you might have noticed | What changed |
| --- | --- |
| The mic took a long time to start | On-device recognition can start with direct input while spoken replies are off. Cloudy reuses a prepared echo path when available. |
| A breath split a long request twice | Cloudy keeps the end of the current pause together. It retries a blank section once with quiet padding. |
| A simple request needed a hosted round trip | Smart routing can use a local button or field directly. A warm local Qwen can handle some short requests. |
| Cloudy repeated a command | Codex now receives numbered menus and the last command Cloudy delivered. |
| A window went to the wrong display | Cloudy checks the final frame and leaves a window alone if it is already on the requested display. |
| A background edit looked done without typing | Cloudy checks the value in one named empty field. It reports an unconfirmed edit when a reply merely echoes the text. |
| A batch targeted one field twice | Cloudy rejects that batch before delivery. An MCP client sees that zero actions ran. |

## Install Cloudy

**Apple silicon · macOS 26 or later** · [Download the DMG](https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.3/Cloudy-0.1.0-preview.3-arm64.dmg) · [Release notes][release] · [Checksum][checksum] · [Source][source]

> [!IMPORTANT]
> Apple hasn’t verified this preview. macOS blocked the test copy. If macOS blocks yours, see [Apple’s guidance](https://support.apple.com/en-us/102445) or [build and sign Cloudy yourself](#build-on-your-mac).

1. Open the DMG. Drag **Cloudy** into **Applications**, eject the disk image and open the installed copy.
2. Choose **Cloudy → Welcome and practice… → Practice → Try an example**. Click the cloud when it says **Reply ready**. This offline walkthrough needs no model or microphone.
3. In **Welcome**, [choose a model](#choose-a-model), review **Permissions** and check **Shortcuts**. Keep Cloudy open for shortcuts to work.

## How it works

Tap <kbd>Control</kbd> + <kbd>Space</kbd> to type, then press <kbd>Return</kbd>. To speak, hold the shortcut, wait for the mic indicator and release when you finish. If another app uses that shortcut, check **Welcome → Shortcuts**.

<p align="center">
  <a href="https://cloudy-for-mac.netlify.app/#try-cloudy">
    <picture>
      <source media="(prefers-reduced-motion: reduce)" srcset="https://raw.githubusercontent.com/sonukumar-87/Cloudy/v0.1.0-preview.3/docs/cloudy-split-bill.webp">
      <img src="https://raw.githubusercontent.com/sonukumar-87/Cloudy/v0.1.0-preview.3/docs/cloudy-split-bill.gif" width="672" alt="Cloudy fills two spreadsheet formulas. A $54 grocery bill comes to $4.50 each for twelve friends.">
    </picture>
  </a><br>
  <sub>Native window demo with a scripted planner, sample data and edited timing. <a href="https://cloudy-for-mac.netlify.app/#try-cloudy">Try the example in your browser.</a></sub>
</p>

| Welcome → Work mode | Try this | What happens |
| --- | --- | --- |
| **Guide** | “Where do I change the font?” | Cloudy points. You click. |
| **Automatic** | “Open a new tab.” | With Chrome in front, Cloudy looks up the shortcut and checks the tab strip when available. |
| **Private** | “When is this invoice due?” | Choose the invoice window. Cloudy can see and use only that window. |
| **Background** | “Play chess while I work.” | Install [Stockfish][local]. Start a standard game against the computer in Apple Chess with English labels, then switch to your work. |

**To stop all tasks**, choose **Stop** in the Cloudy menu. With Input Monitoring enabled, you can also press <kbd>Esc</kbd> twice within one second. Stopping won’t undo completed actions.

### Background agents

Cloudy can work in up to **four supported apps** at once, one job per app process. Keep windows open and unminimized on the current desktop. Two tabs in one browser process share a slot.

Pick a window in **Settings → Agents → Background**. For voice control, choose a model that accepts images and select **Use with main bar** before **Run task**. [Manage window tasks][background]

## Choose a model

In **Welcome → Model**, check **Main bar** to see which planner will handle requests. Pick the microphone and voice separately under **Voice**. Reopen the tour from **Cloudy → Welcome and practice**.

<p align="center">
  <a href="Website/assets/model-setup.png"><img src="Website/assets/model-setup.png" width="48%" alt="Cloudy model setup with separate downloads for Qwen alone or Qwen with the optional chess engine"></a>
  <a href="Website/assets/voice-setup.png"><img src="Website/assets/voice-setup.png" width="48%" alt="Cloudy voice setup showing local Parakeet, microphone selection and spoken replies"></a>
  <br><sub>Mac development build. Preview 3 has the earlier setup screens.</sub>
</p>

| Option | How to start |
| --- | --- |
| **Fully local** | Download **Qwen only** (967 MB) or [Qwen and Stockfish][local] (1.05 GB) for chess. Preview 3 offers the combined download. No subscription or key needed. |
| **ChatGPT plan** | Sign in to the [Codex CLI](https://developers.openai.com/codex/cli/) with ChatGPT. Choose **ChatGPT plan**. If prompted, finish signing in and click **Check again**. Look for **Codex in use**. Plan limits apply. |
| **Existing local server** | Start Ollama, LM Studio or llama.cpp. Choose **Fully local → Add a local model…**. Use **Fetch models** and [check image support](Website/assets/add-model.png). |
| **API key** | Choose **OpenAI API key → Use for main bar** or **Other providers → Allow hosted providers** (if prompted) **→ Add model…**. Check the [provider][providers] before entering a key. Charges can apply. |

**Smart routing** pairs installed Qwen with Codex or your chosen hosted vision model. Verified shortcuts and simple field edits can skip both models. Qwen gets short requests or matching button labels. Your hosted planner handles other work and may see the current screen for verification, even after a local action. [Setup and privacy](CLOUDY.md#smart-routing)

### Live voice and replies

In the Mac development build, open **Welcome → Voice** or **Settings → Voice**. Leave listening off if you prefer typing.

| What you want | Choose |
| --- | --- |
| Local speech input | **Download Parakeet** for NVIDIA Parakeet v3, our recommended local recognizer. Allow about 670 MB for the model plus its runtime. Expand **Python 3.12 and uv required** for installation links. With **Automatic**, English uses Parakeet when installed and Apple Speech otherwise. [Manual setup][speech] |
| Check the mic | With local input selected, pick a microphone and choose **Check this microphone**. The level check works without Parakeet. The recognition checks need it installed. Automatic prefers the built-in input. If you choose a specific device, reconnect it or change the selection if it disappears. |
| Read short replies aloud | Stop listening, enable **Speak brief replies** and choose **System voice**. For a hosted voice, select **GPT Realtime · API**, a reply model and a voice. |
| Stream speech to OpenAI | Turn off **Local only**, choose **GPT Live** under **Listen with** and confirm the paid option. For individual recordings, use **Recorded clip · API**. This option requires a planner other than Codex. |

**API speech costs extra**, including with a ChatGPT plan. Both input and replies need your explicit choice and an OpenAI API key. **Test** checks whether the selected models are listed for that key. It sends no speech and does not confirm that a live session will work.

## What leaves your Mac

- **Offline use.** After setup, use built-in Qwen with **Local only**, on-device recognition and System voice. Websites and connected apps can still use the internet.
- **Screen.** A hosted model can receive your request, an image of the active display and text from the focused window. **Guide** can read the display too. Pick **Private** to share one window. [Screen access][screen]
- **Voice.** **GPT Live · API** sends speech to OpenAI, so nearby voices can be included. **GPT Realtime · API** sends brief reply text. [Voice settings][speech]
- **Task history.** Cloudy saves an encrypted journal by default. Turn off **Save task history** before a new foreground task to keep its journal in memory. Earlier entries remain. [Storage and limits][storage]

## Connect an MCP client

Connect an AI tool through the Model Context Protocol (MCP) to let it work in a window you choose.

In **Automatic** or **Background**, go to **Settings → Agents → MCP**. Pick a window and choose **Connect MCP… → Create session**. A connected client can read the window, operate its controls and forward what it sees. Share the configuration only with a trusted client, then disconnect when finished.

[Connect one or more windows][mcp] · [Window tools and requirements](tools/WindowMCP/README.md)

## Cloudy and Skydive

Both take spoken and typed requests. Cloudy lets you choose the model, run a task locally and connect an MCP client to a single window.

| | Cloudy Preview 3 | OpenAI Skydive |
| --- | --- | --- |
| Getting started | Download Qwen, use a ChatGPT plan through Codex or connect a compatible provider. | OpenAI offers Skydive in the ChatGPT Mac app on eligible plans. |
| Screen access | Choose the active display or limit access to one window with Private. | OpenAI describes a live desktop video feed during use. |
| While you type | Taking over can pause desktop control. A separate window job can continue. | Moving the pointer or typing can pause a task. Some actions may continue. |

Based on OpenAI’s [Mac guide][skydive-guide] and [launch article][skydive]. Cloudy is independent of OpenAI. There’s no head-to-head speed test.

## Benchmarks

### Preview 3 · 90 minutes on one Mac

![Preview 3 settings, microphone starts and planner timings on an M4 Pro](docs/cloudy-setup.png)

**Which setup should I try?** For offline work, choose Fully local with Qwen3.5 0.8B and Parakeet v3. For the mic timings above we used the built-in microphone with spoken replies off. For harder tasks, we got the best completion rate with Codex CLI and GPT-6.1 Terra at Low effort. Hosted planning can send screen data to your provider.

| What we checked | What happened |
| --- | --- |
| Continuous local run | 90 minutes 11 seconds, 205 rounds without relaunching. Qwen answered 351 of 410 repeats across eight questions correctly. |
| Harder tasks on test controls | Local Qwen finished 3/11. Codex with Terra finished 10/11. Smart routing finished 10/11 with Terra and 8/11 with Luna. Both hosted models missed the calculator. |
| Windows | All 12 two-display moves and resizes passed. One background menu check failed at minute 75 and passed on repeat. |
| Recorded voices (earlier build) | 312/320 clips produced a caption in separate sessions per reader. With speaker focus on, only 21/320 did when readers alternated. The development build removes speaker matching. These figures describe the older filter. |
| Continuous captions (development build) | Parakeet v3 delivered a caption for 320/320 LibriSpeech clips over 55 minutes, up from 318/320 before the empty-result retry. We alternated 40 readers and included three one-minute breaks. This checks caption delivery from recorded audio. It does not measure microphone pickup, word accuracy or task completion. |
| Release checks | 1,244 passed, one skipped. All 22 MCP checks passed. Three speech tests failed during builds and passed when repeated separately. |

These results come from one M4 Pro. Microphone startup ends at first audio. Task times exclude speech. The hosted comparison was shorter than the continuous local run. Fast failures count toward the median.

### Another hour · development tests

![Twenty common and unusual requests with Terra and Qwen, plus two edit retests and 104 window checks](benchmarks/hour-2/results.png)

**The same 20 requests.** Terra finished **20/20** at a median **4.15 s**. Local Qwen finished **8/20** at **1.66 s**. Four field edits in each run skipped inference. Qwen missed typing, formatting, zoom and two multi-sentence questions. We tested isolated controls with real model replies.

**Fixes awaiting release.** Cloudy now checks the selection before replacing it, preserves accents and spaces, and reads back formatting before toggling again. It checks zoom direction and can recognize a question after a sentence of context. Background tasks reject a duplicate write, a renamed field and changes during a read-only request.

**What we retested.** Two focused edit sets passed 16/16 each with richer editor feedback. Background checks improved from 100/104 to 104/104. Local Qwen still missed the cost split and overnight shift. These fixes are in the development branch. The Preview 3 DMG has not changed.

**An hour of repeated actions.** Cloudy passed 864/892 control checks. The same seven cases missed at each of four checkpoints. Six needed a planner that was deliberately unavailable and one stopped after the first calculator press. All 684 mixed checks passed and no keys stayed down. This run included scripted inputs. Separate two-window and four-window tests passed, including one with pointer movement and app switching.

The task tables, timings and offline verification scripts are in `benchmarks/preview-3` and `benchmarks/hour-2`.

## FAQ

<details>
<summary><b>Which permissions do I need?</b></summary>

For desktop control, review Screen Recording, Accessibility, pointer and keyboard control, and Input Monitoring in **Welcome → Permissions**. Allow Microphone in **Welcome → Voice** if you want to speak. You can type instead.

</details>

<details>
<summary><b>Why can’t I switch models?</b></summary>

Finish running tasks and stop listening. Open **Settings → Agents → Models**. For a different Codex model, select **ChatGPT plan**, then open **Settings → General → Codex model**. Try **Account default** if a saved choice is unavailable.

</details>

<details>
<summary><b>The level bars move. Why didn’t Cloudy act?</b></summary>

In the development build, **Starting mic** means the first audio buffer is still pending. If the stream stalls, **No mic signal** replaces the last reading. Recorded clips use the selected mic too. Check that it is connected before starting a clip. For a missed command, stop listening, wait for the bar to be idle and open **Cloudy → Recent Activity…**. Check your input device and preferred language. Hold the shortcut through the whole request. The [development build][office] accepts any speaker. A wake name is optional. In **Assistant → Voice check**, test captions without actions or play six requests to check real launches of Calculator and Chess.

</details>

<details>
<summary><b>Can I pause a task or queue the next one?</b></summary>

Say “Hold on” to pause and “Continue” to resume. Say “After this, open Notes” to queue a follow-up. [More voice commands][commands]

</details>

## Build on your Mac

<details>
<summary><b>Build Preview 3 from the tagged source</b></summary>

Use Apple silicon, macOS 26 or later, Apple Command Line Tools, Swift 6.2 or later and Python 3.9 or later. Clone the project and verify it before building. The development build no longer requires a separate voice matching model.

```sh
git clone https://github.com/sonukumar-87/Cloudy.git
cd Cloudy
python3 -IB tools/verify_project.py
```

Create `Configuration/Team.local.xcconfig` with `DEVELOPMENT_TEAM = YOUR_TEAM_ID`. Use your ten-character team ID and one matching Apple Development signing identity.

```sh
tools/build-app --release
open Build/Cloudy.app
```

Keep this build in the project for local downloads. For Xcode, use the same team file and run the **DesktopAssistant** scheme. [Source setup and checks][build] · [Contributing][contribute]

</details>

## Project and license

Built by [Sonu Kumar](https://www.linkedin.com/in/sonu-k-99a860354/). Inspired by Skydive.

**MIT OR Apache-2.0** · Copyright © 2026 Sonu Kumar

Choose either license for Cloudy’s original software and technical documentation. Open **MIT** or **Apache-2.0** in the GitHub sidebar, or expand the full text below. The entry called **License** explains what the two options cover.

The Cloudy name, mascot, artwork, screenshots, demo film, music and recordings are outside this grant. Third-party components keep their own terms and notices in `THIRD_PARTY.md`.

<details>
<summary><strong>MIT License</strong> · Read the full text here</summary>

```text
MIT License

Copyright (c) 2026 Sonu Kumar

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

</details>

<details>
<summary><strong>Apache License, Version 2.0</strong> · Read the full text here</summary>

```text
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright [yyyy] [name of copyright owner]

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
```

</details>

[Report a bug](https://github.com/sonukumar-87/Cloudy/issues) · [Report a security or privacy concern privately][security] · [Website](https://cloudy-for-mac.netlify.app/)

[release]: https://github.com/sonukumar-87/Cloudy/releases/tag/v0.1.0-preview.3
[checksum]: https://github.com/sonukumar-87/Cloudy/releases/download/v0.1.0-preview.3/Cloudy-0.1.0-preview.3-arm64.dmg.sha256
[source]: https://github.com/sonukumar-87/Cloudy/archive/refs/tags/v0.1.0-preview.3.zip
[background]: CLOUDY.md#work-while-cloudy-works
[local]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/docs/local-setup.md
[providers]: CLOUDY.md#other-providers
[speech]: CLOUDY.md#choose-how-cloudy-listens
[screen]: CLOUDY.md#what-the-agent-sees
[storage]: CLOUDY.md#storage-and-limits
[mcp]: CLOUDY.md#connect-an-mcp-client
[skydive-guide]: https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac
[skydive]: https://openai.com/index/meet-skydive/
[office]: CLOUDY.md#in-a-shared-office
[commands]: CLOUDY.md#using-voice-for-several-tasks
[build]: CLOUDY.md#build-from-a-source-copy
[contribute]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/CONTRIBUTING.md
[security]: https://github.com/sonukumar-87/Cloudy/blob/v0.1.0-preview.3/SECURITY.md
