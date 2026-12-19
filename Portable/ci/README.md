# Cloudy portable checks

From `Portable`, use Python 3.12. These commands leave the app closed.

```sh
python -IB ci/lint.py
python -IB ci/native.py offline
python -IB -m unittest discover -s ci -v
python -IB package.py
python -IB package.py --check
```

The offline command uses standard unittest discovery in tests. On GitHub a failure also identifies the test class and source lines without copying the fixture or exception text to the public job summary.

Leave `CLOUDY_PORT_SMOKE` unset for local checks. The syntax pass compiles
the selected sources in memory and treats syntax warnings as errors. The
packager uses standard-library modules only. It never imports the app.

## Source preview

The output is `Portable/ci/dist/Cloudy-Portable-preview.zip`. Extract the full
archive and open a terminal inside `Cloudy-Portable` to run
`python -m cloudy_portable`. The preview includes the Python package, tests,
Markdown docs, a quick start and the app mark at `cloudy_portable/CloudMark.png`.
The build requires nonempty copies of `LICENSE`, `LICENSE-MIT`, `LICENSE-APACHE`
and `THIRD_PARTY.md` from the repository root. It includes the Parakeet
attribution at `tools/local-speech/NOTICE.md` without bundling the installer.
The quick start links to the online credits for files outside the preview.
Python, models, settings and installed environments stay outside the archive.
If the application has no `__main__.py` yet, the archive alone gets a small
launcher for `gui.run(Desktop())`. A source entry point always wins.

The build checks the runtime modules for both platforms, including setup,
background editing, the desktop engine and its planners.
It checks required files, Windows path compatibility, syntax, entry
order, CRCs and extracted bytes before replacing the output. The timestamp and
file modes are fixed. `--check` regenerates the bytes in memory on the same
interpreter and fails if any source changes. Compression libraries and
checkout line endings can differ across machines.

## Hosted checks

[The workflow](../../.github/workflows/portable.yml) uses the
[GitHub-hosted Ubuntu and Windows x64 images](https://docs.github.com/en/actions/reference/runners/github-hosted-runners).
Each job runs both offline suites and verifies the archive. Smoke opt-in is
limited to hosted desktop steps. The runner helper checks
[`RUNNER_ENVIRONMENT`](https://docs.github.com/en/actions/reference/workflows-and-actions/variables)
and runs an input probe followed by three Cloudy window tests.

- Ubuntu provisions Xvfb, Openbox, X11 utilities and the XKB bridge on the
  temporary VM. A private display with TCP disabled contains the disposable
  Tk window. A skipped Linux smoke test fails the job.
- Windows creates a Win32 EDIT in its own process. Missing interactive
  desktops, skipped native checks, lost focus and unexpected results fail
  the job. Check the step summary before retrying on another VM.
- Both OS probes submit placement and typing requests through the real
  dispatcher. They check the window location, focus and editor contents.
  Local requests must use zero screenshots and zero planner calls.
- On an interactive Windows runner, the background check appends text to an inactive EDIT control owned by the test and checks that it stayed in the background.
- Guide's interactive portal chooser stays off. The Wayland tests use mocks.

After a successful probe, `GuiLifecycleSmoke` opens Cloudy on the same
disposable desktop. It clicks Guide, Background and Act. It verifies the result and recent labels against a simulated background editor. It then invokes Run and Stop inside Tk, with an in-memory editor
in place of the desktop adapter. Three tasks must minimize and restore the
window. During a fourth task the test reopens Cloudy, queues another request
and presses Stop. Only the first edit of the interrupted task may land. A
fresh request must run once before Cloudy closes through its window protocol.
The fixture sends no OS input. The ordinary offline suite checks the same
interruption and recovery through the engine without loading Tk.

`FirstRunSmoke` follows on X11 and in the Windows `controls` step. It launches
the real Tk setup with a disposable configuration directory, visits all five
pages and checks that closing partway preserves the page. It previews a
sample without changing the draft, finishes setup, and checks that the next
launch skips the tour. The fixture replaces the desktop, tray, planner,
capture and speech services. It lives in `ci/` and stays out of the ZIP.

`VoiceOptionsSmoke` opens the speech picker in the main window and from
the setup guide. It checks keyboard navigation, scrolling, disclosure of
paid choices, missing prerequisites, Apply, Cancel and Escape at compact
window sizes. Its key, microphone, playback, download and network boundaries
are simulated. A passing desktop check does not verify a physical device
or a live OpenAI session.

Pull requests and pushes only validate. After both matrix jobs succeed, a
manual workflow run makes a fresh source ZIP available as a seven-day
workflow artifact. There is no release, deployment or repository write step.

## Action references

The workflow pins these upstream actions by commit. Their code is not
included in the preview.

| Action | Upstream inputs used | License |
| --- | --- | --- |
| [checkout v7.0.1](https://github.com/actions/checkout/blob/3d3c42e5aac5ba805825da76410c181273ba90b1/action.yml) | Credentials are not persisted in the working copy. | [MIT](https://github.com/actions/checkout/blob/3d3c42e5aac5ba805825da76410c181273ba90b1/LICENSE) |
| [setup-python v7.1.0](https://github.com/actions/setup-python/blob/6d4fd22b20465ccc0f7354476588e8df7c9ca0e0/action.yml) | Selects Python 3.12. | [MIT](https://github.com/actions/setup-python/blob/6d4fd22b20465ccc0f7354476588e8df7c9ca0e0/LICENSE) |
| [upload-artifact v7.0.2](https://github.com/actions/upload-artifact/blob/cf430e030ddbb5b0abf93d22962f4752f3646cd9/action.yml) | One file with `archive: false` avoids a second ZIP wrapper. | [MIT](https://github.com/actions/upload-artifact/blob/cf430e030ddbb5b0abf93d22962f4752f3646cd9/LICENSE) |
