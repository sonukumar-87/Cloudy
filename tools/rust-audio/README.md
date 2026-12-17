# Optional Rust microphone conversion

The Mac app normally converts input frames in Swift. This developer build links a small Rust library into the same audio callback. Both paths use the same system input, echo cancellation, level display, speaker check and transcription model. Preview 2 ships with the Swift path.

Run the following from the checkout root with Apple command line tools and a native Rust compiler on your PATH. Set RUSTC to an absolute path if you keep the compiler elsewhere. Prepare the [voice matching resources](../../README.md#build-on-your-mac) first.

```sh
tools/rust-audio/check test
tools/rust-audio/check build
```

The test command checks conversion against Swift for different block sizes, measures both paths, then runs Cloudy’s voice integration suites with Rust enabled. The build command produces a separate release executable under `.build/rust-audio/swift/release`. Neither command replaces an installed copy. No crates are downloaded. To return to the default path, use the normal developer build.

## Scope of the speed comparison

On an M4 Pro, the first isolated run took 1.38 microseconds in Swift and 0.77 microseconds in Rust per 1,024 frames. Both produced identical 16-bit output and signal energy. That saves about 0.0006 milliseconds per block. Each measurement is the median of eleven alternating batches of 20,000 conversions on preallocated memory. This comparison excludes capture, buffer growth, audio graph setup, echo cancellation, speech recognition and desktop work.

The work that delays a cold microphone happens before this code receives a frame. For that reason, the default build keeps Swift and prepares the stopped audio graph early.
