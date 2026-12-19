# Contributing to Cloudy

Small changes with an example are easiest to review. For a new integration, start with an issue describing the task, the app it should work in and what a successful result looks like.

## Set up

Follow the [Mac build guide](README.md#build-on-your-mac). To work on logic without a signing identity, use the unsigned build and tests from the repository root.

```sh
python3 -IB tools/verify_project.py
tools/build-app --unsigned --release
tools/swift-local test --no-parallel
python3 -IB -m unittest discover -s tools -p 'test_*.py'
```

If you add a Swift source or test file, regenerate the Xcode project with `python3 -IB tools/generate_project.py` before verification. Keep signing configuration, keys and downloaded models out of Git.

## A useful change includes

- A small example using fabricated data. For a voice issue, separate the transcript from the action it triggered.
- A test for the original failure and a case where behavior should stay the same.
- A brief description of what you ran and which checks still need a real Mac, model, microphone or permission.
- For a performance change, the hardware, task, number of runs, timer boundaries and failures. A fast screenshot and a completed task answer different questions.

Keep unedited personal screenshots, recordings, logs and credentials out of issues and pull requests. See [security reporting](SECURITY.md) for sensitive bugs. Submit code you have rights to contribute and keep any applicable [third-party notices](THIRD_PARTY.md).
