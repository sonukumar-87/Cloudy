# Publishing a Cloudy preview

Use this checklist for each numbered build. Keep older release notes and test results under their original tags.

1. **Explain what changed.** Start the changelog with a date and version. Describe the problem people noticed, what now works differently, and any trade-off. Include an example request, any setup changes, and the issues people can still hit.
2. **Test the candidate.** Run the app and helper tests. Record passed, failed and skipped counts separately. Run the MCP checks, installation checks and website tests. Recheck a failed scenario on the new build and preserve the original result.
3. **Describe the setup.** Record the Mac, OS, planner and quantization, runtime, speech model, reasoning budget, microphone route, echo processing, voice reply setting and cold or warm state. Say which parts were local, hosted or deterministic.
4. **Measure real outcomes.** Time first input separately from the listening indicator. For each desktop task, report the first action and verified result when measurable. Include misses in latency summaries. Report repetitions, unique tasks, median and p95. Distinguish live apps, isolated windows, scripted actions, recorded public speech and user speech.
5. **Review the evidence.** Publish a small settings image with actual numbers, a concise summary and downloadable results. Remove private content, audio, screenshots, credentials, paths and raw diagnostics. Check the calculations against the exported tables. Document excluded trials and why they were excluded.
6. **Verify the download.** Build from the exact release source. Check the DMG, mount it read-only, copy the app, verify version and resources, and record the macOS launch assessment. Confirm the checksum file matches the installer. State signing and installation limitations plainly.
7. **Publish and check.** Attach the DMG and its SHA-256 file to the release. Confirm the public download matches the local hash before switching the website and README links. Test both download buttons, the setup guide and the bug report link. Open the published README and release page. Confirm the benchmark graphics render directly on each page.

### What readers should see without following a link

* Put each shipped fix in its own line. Say what a person saw and what happens now. Include changed settings or permission steps.
* Include the benchmark image, setup, hardware, model, number of attempts, success count, elapsed time and known misses. Distinguish direct actions from model inference, supplied inputs from live requests and mic startup from completed work.
* Keep later development changes under Unreleased until that source is in the downloadable build. Verify the release assets and their checksum after editing the notes.
* Keep the two unchanged license texts visible on the default branch and in the README. Credit Skydive for inspiration. Preserve component-specific terms in THIRD_PARTY.md.

Do not silently replace a published binary. If the code changes after publication, issue a new version.
