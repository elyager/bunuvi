# Bunuvi

A small, local dictation app for macOS.

## Usage

- **Hold to talk** (`Right Option`): hold, speak, and release to insert text at your cursor.
- **Hands-free** (`Fn+Space`): press once to start and again to stop.
- **Remember word** (`Control+Option+W`): highlight a word or short phrase in any app to add it to **My words**.

Click any shortcut in the menu bar panel to rebind it, or use **Reset** to restore defaults.

- **After recording** (default): transcribes locally after you stop, pastes into the focused field, and restores your previous clipboard (or leaves the text on the clipboard if no field is focused).
- **Live streaming** (Settings → Dictation): updates text in place via Accessibility (or keyboard selection/paste fallback). Either shortcut toggles start/stop; listening continues if you edit or switch apps.
- **After recording** streams audio to a temporary file on disk (up to a 1-hour cap); **Live streaming** runs indefinitely with bounded rolling audio windows in memory and no temp-file cap. Both Hands-Free and Live streaming support configurable silence auto-stop (`30 s`, `1 min` default, `2 min`, `5 min`, or `Off`), show an elapsed timer in the recording overlay, and capture a 350 ms stop-tail to avoid clipping the final word.
- **My words**: saved words/phrases boost recognition during transcription. With **Auto-save when I fix pasted text** enabled, Bunuvi watches edited insertions for 2 minutes to learn recurring corrections automatically.
- **Auto-updates**: powered by Sparkle 2 (optional beta channel in Settings).

## Requirements

**To run:**
- Apple Silicon Mac, macOS 14+
- Optional (recommended for Cohere 2.0 Nano): Python 3.13+ with `mlx-audio` via `make setup-mlx-audio` (or `BUNUVI_MLX_AUDIO_PYTHON`). Without it, Bunuvi falls back to Parakeet Ultra (batch) and Nemotron 3.5 (live).

**To build from source:**
- Xcode 26+ (macOS 26 SDK) with the Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).

## Build & run

```sh
make setup-mlx-audio  # one-time Python venv for Cohere 2.0 Nano (8-bit)
make run              # build, bundle, sign, and launch from .build/release/
```

Other targets: `make install` (copies to `/Applications`), `make stop`, `make check` (runs `BunuviTests`, `ModelLabTests`, and Python benchmark tests).

**First launch:**
1. Grant **Microphone** and **Accessibility** permissions from the menu bar panel (Bunuvi detects changes automatically).
2. Wait for **Ready to dictate**; use **Try again** if model loading fails.

Models download once and run locally afterward:
- **Cohere 2.0 Nano (8-bit)**: `mlx-community/cohere-transcribe-2.0-nano-8bit` (Hugging Face cache, via local `mlx-audio` worker in `.build/mlx-audio-venv`, `~/Library/Application Support/Bunuvi/mlx-audio-venv`, or `BUNUVI_MLX_AUDIO_PYTHON`).
- **Parakeet Ultra**: pinned Core ML snapshot (~600 MB) in `~/Library/Application Support/Bunuvi/models/`.
- **Nemotron 3.5** (live fallback): `mlx-community/nemotron-3.5-asr-streaming-0.6b` (Hugging Face cache).

Local builds auto-select an installed `Developer ID Application` or `Apple Development` certificate, falling back to ad-hoc (`-`). Override with `SIGNING_IDENTITY="..."`. Accessibility permission may need to be re-granted after a rebuild.

## Architecture

Swift targets in [Package.swift](Package.swift) and `iOS/`:

- `Sources/Bunuvi/`: menu bar UI (`DictationPanel`), history (`DictationHistory`), dictation lifecycle (`DictationController`), global shortcuts (`HotkeyMonitor`), text insertion (`TextInserter`, `LiveTextInsertion`), vocabulary/learning (`CorrectionDictionary`, `CorrectionMonitor`), Sparkle updates (`UpdaterController`), and `Diagnostics/`.
- `Sources/BunuviShared/`: lightweight `Foundation`-only App Group handoff store (`DictationHandoffStore`), shared `My words` vocabulary (`SharedVocabularyStore`), and deep-link helpers shared between macOS, the iOS companion app, and the iOS custom keyboard extension.
- `Sources/SpeechCore/`: 16 kHz mono audio capture (`AudioRecorder`), automatic batch router (`AutoTranscriber`), vocabulary rescoring (`ConfidenceVocabularyRescorer`), batch adapters (`CohereTranscriber` + bundled `cohere_server.py`, `UltraTranscriber`/`ParakeetTranscriber`, legacy `QwenTranscriber`), and streaming adapters (`CohereStreamingTranscriber`, `NemotronStreamingTranscriber`, `AppleStreamingTranscriber`).
- `Sources/ModelLab/`: standalone model comparison app and benchmark workers.
- `iOS/BunuviIOS.xcodeproj`: iOS 17+ companion app (`BunuviIOS`, using `SpeechCore` + `BunuviShared`) and custom keyboard extension (`BunuviKeyboard`, linking `BunuviShared` only to stay within iOS's extension memory limit).

**iOS Companion & Keyboard:**
- Build for iOS Simulator via Xcode or:
  ```sh
  xcodebuild -project iOS/BunuviIOS.xcodeproj -scheme BunuviIOS -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
  ```
- Enable under **Settings -> General -> Keyboard -> Keyboards -> Add New Keyboard -> Bunuvi**. Tapping **Dictate with Bunuvi** bounces via `bunuvi://dictate`, transcribes locally in the companion app using Parakeet Ultra / `SpeechCore`, and inserts the result via the shared `group.com.bunuvi.shared` App Group.

**Automatic routing:**
- **Batch (`AutoTranscriber`)**: uses Cohere 2.0 Nano for all clips, with Parakeet Ultra (Core ML) loaded lazily only as an automatic fallback if Cohere Nano is unavailable or fails.
- **Live**: Cohere 2.0 Nano rolling-prefix streaming, with automatic fallback to Nemotron 3.5.

`Resources/` contains app metadata, entitlements, and the icon (`swift Scripts/make-icon.swift`). Packaging and release scripts live in `Scripts/` (`make-dmg.sh`, `release.sh`).

## Documentation

- [Benchmarks & Model Lab](Benchmarks/README.md): comparison app, CLI benchmarks, diagnostics, and debug logs.
- [Releasing](docs/releasing.md): Developer ID signing, notarization, DMG packaging, and Sparkle releases.
