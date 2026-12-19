# Cloudy portable checks

From `Portable`, use Python 3.12. These commands leave the app closed.

```sh
python -IB ci/lint.py
python -IB -m unittest discover -s tests -v
python -IB -m unittest discover -s ci -v
python -IB package.py
python -IB package.py --check
```

Leave `CLOUDY_PORT_SMOKE` unset for local checks. The syntax pass compiles
the selected sources in memory and treats syntax warnings as errors. The
packager uses standard-library modules only. It never imports the app.

## Source preview

The output is `Portable/ci/dist/Cloudy-Portable-preview.zip`. Extract the full
archive and open a terminal inside `Cloudy-Portable` to run
`python -m cloudy_portable`. The preview includes the Python package, tests,
Markdown docs, a quick start, the app mark and any available recognized root
license or notice texts. The mark goes to `cloudy_portable/CloudMark.png`.
Python, models, settings and installed environments stay outside the archive.
If the application has no `__main__.py` yet, the archive alone gets a small
launcher for `gui.run(Desktop())`. A source entry point always wins.

The build checks required files, Windows path compatibility, syntax, entry
order, CRCs and extracted bytes before replacing the output. The timestamp and
file modes are fixed. `--check` regenerates the bytes in memory on the same
interpreter and fails if any source changes. Compression libraries and
checkout line endings can differ across machines.

## Hosted checks

[The workflow](../../.github/workflows/portable.yml) uses the
[GitHub-hosted Ubuntu and Windows x64 images](https://docs.github.com/en/actions/reference/runners/github-hosted-runners).
Each job runs both offline suites and verifies the archive. Smoke opt-in is
limited to one step per job. The runner helper checks
[`RUNNER_ENVIRONMENT`](https://docs.github.com/en/actions/reference/workflows-and-actions/variables)
and selects exactly one native test.

- Ubuntu provisions Xvfb, Openbox, X11 utilities and the XKB bridge on the
  temporary VM. A private display with TCP disabled contains the disposable
  Tk window. A skipped Linux smoke test fails the job.
- Windows creates a Win32 EDIT in its own process. A confirmed lack of an
  interactive input desktop yields a warning and a skipped result in the
  summary. Treat it as missing native coverage. Lost focus, exceptions or a
  wrong result fail the job.
- Guide's interactive portal chooser stays off. The Wayland tests use mocks.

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
