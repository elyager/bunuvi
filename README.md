# Bunuvi

A small, local dictation app for macOS. Hold Right Option, speak, and release,
or press Fn+Space once to start hands-free dictation and again to stop.
The text appears at your cursor.

- Menu bar controls for shortcuts, language, speech model, and dictation mode.
- Local batch transcription with Parakeet Ultra or Qwen3-ASR 1.7B (8-bit).
- Optional live dictation with Apple Speech (macOS 26+) or Nemotron for mixed speech.
- A local correction dictionary that learns recurring edits.

## Requirements

- Apple Silicon Mac, macOS 14+
- Xcode 26+ with Swift 6.2+ and the Metal Toolchain installed (required to build
  Qwen’s MLX shaders; command line tools alone are insufficient)

## Build & run

```sh
make run        # builds, signs, launches from .build/
```

If Xcode reports a missing Metal Toolchain, install it once with
`xcodebuild -downloadComponent MetalToolchain`.

Run these commands from this checkout. `make install` installs to `/Applications`;
`make stop` quits the app.

First launch:

1. The menu bar panel opens automatically. Use **Enable** beside Microphone and
   Accessibility to grant access. Permission rows disappear when enabled.
2. Wait for **Ready to dictate**, then click into a text field and use a shortcut.
   Leave Bunuvi running while granting permissions; it detects changes automatically.
3. If the speech model fails to load, use **Try again** in the panel.

Parakeet Ultra downloads its pinned Core ML snapshot (~600 MB) on first use
into `~/Library/Application Support/Bunuvi/models/`. Qwen downloads its 8-bit
weights from [mlx-community/Qwen3-ASR-1.7B-8bit](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit)
into the Hugging Face cache. Allow several GB of disk space and memory for Qwen.
After downloading, both transcribe locally. The panel shows preparation status
and offers **Try again** if loading fails. No Python or external native runtime
installation is needed.

`make build` uses `xcodebuild` to compile the app and MLX Metal shaders, then stages
the executable and resource bundles in `.build/release`. Keep the bundles beside
the executable when using the headless command; `make bundle` includes them in the app.

Local builds use ad-hoc signing. No Apple account, signing certificate, or paid
developer membership is required, and you do not need to sign out of Xcode.
Microphone and Accessibility permissions still need to be granted; Accessibility
permission may need to be granted again after a rebuild.

To use your own installed signing certificate instead:

```sh
make run SIGNING_IDENTITY="Developer ID Application: Your Name (TEAM_ID)"
```

Release DMGs require an explicit `RELEASE_SIGNING_IDENTITY`; see the release guide.

## Architecture

The Swift package has three targets:

- `Sources/Bunuvi/`: menu bar UI, dictation lifecycle, shortcuts, text insertion,
  and correction learning. `Diagnostics/` holds the insertion verification tools.
- `Sources/SpeechCore/`: shared audio capture, model types, and batch/streaming adapters.
- `Sources/ModelLab/`: the independent comparison app and benchmark workers.

`DictationController` connects shortcuts, recording, transcription, and insertion.
Batch dictation transcribes after recording; live dictation updates the focused
field as speech arrives. Both use the shared speech adapters.

`Resources/` contains app metadata and the icon. Generate the icon with
`swift Scripts/make-icon.swift`; packaging scripts live in `Scripts/`.

## Verification

```sh
make check
```

This runs both Swift test targets and the Python benchmark tests. Python 3 is
needed for the benchmark tests, but not for building or running the app.
Run `make test`, `make test-model-lab`, or `make test-benchmarks` for a single suite.

## Documentation

- [Using Bunuvi](docs/usage.md): shortcuts, live insertion, and correction learning.
- [Benchmarks and Model Lab](Benchmarks/README.md): comparisons, metrics, CLI tests,
  diagnostics, and debug logging.
- [Direct download releases](docs/releasing.md): DMG packaging and notarization.
- [Linux migration](docs/linux-migration.md): portability assessment and future work.
