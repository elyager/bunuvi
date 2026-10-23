# Bunuvi: Linux migration checklist

## TL;DR

**Feasible, but a substantial port.** Replace the macOS UI, microphone capture, shortcuts, text insertion, and packaging; adapt model execution for Linux. Full live dictation is harder than recording and pasting. Start with one Linux desktop, one model, and batch dictation; evaluate sherpa-onnx, verify compatible model weights, and keep FluidAudio on macOS. Prove model speed and text insertion on Linux before building the full UI.

Bunuvi can have a Linux version, but it needs a new desktop integration layer and changes to how models run. It is more than recompiling the Swift code.

The biggest challenges are model execution, global shortcuts, and inserting text into other apps. Microphone capture is a more straightforward replacement.

This assessment is based on the current source code and upstream documentation reviewed on October 22, 2026. Linux compatibility and performance have not been tested.

## 1. Will the models work the same?

The model families can remain, but the current runtimes and downloaded files are not all portable. Accuracy, speed, memory use, and streaming latency need testing on the target Linux hardware.

| Current model | What needs to change for Linux |
|---|---|
| **Parakeet Ultra**, the default | The current adapter loads compiled Core ML components through FluidAudio. Those files cannot run directly on Linux. Use a Linux runtime with compatible original weights, and replace the adapter. The original [Parakeet Ultra model](https://huggingface.co/moondream/parakeet-ultra) is available separately from the Core ML conversion. |
| **Qwen3-ASR 1.7B, MLX 8-bit** | The model can be retained, but the current pipeline needs validation or replacement. Qwen provides a [Python runtime using Transformers or vLLM](https://github.com/QwenLM/Qwen3-ASR). That route uses compatible Qwen weights rather than directly loading the existing MLX quantization. |
| **Nemotron 3.5 streaming** | The model has a [NeMo implementation and Transformers support](https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b). Replace or port the MLX streaming adapter, including session state, partial results, and finalization. |
| **Apple Speech**, used for English/Spanish live dictation | Replace it entirely. Apple's Speech framework and downloaded speech assets are unavailable on Linux. Nemotron is one candidate for these modes too. |

MLX Swift now documents Linux CPU and CUDA builds, so retaining some Swift model code is worth investigating. However, that does not establish compatibility for Bunuvi's pinned MLX Audio package or its complete dependency chain. See the [MLX Swift Linux instructions](https://github.com/ml-explore/mlx-swift#2-linux).

Models do not need retraining just to support Linux. They need compatible weights, preprocessing, decoding, and an execution runtime. Different quantization and decoding settings can produce different transcripts.

## 2. What depends on macOS?

| Area | Current dependency | Linux work required |
|---|---|---|
| **App interface** | AppKit and SwiftUI: menu panel, settings, dictionary, recording overlay | Build a Linux UI using a supported toolkit. Preserve the existing interaction design where the desktop permits it. |
| **Microphone** | `AVAudioEngine` and `AVAudioConverter` | Replace capture and conversion, for example with PipeWire. Keep the existing **16 kHz, mono, Float32** audio contract. |
| **Keyboard shortcuts** | Core Graphics event taps and macOS key codes | Implement Linux shortcut registration and key mapping. Choose Linux defaults; Right Option and Fn+Space cannot be assumed to behave identically. |
| **Pasting text** | `NSPasteboard` and synthetic Command+V | Replace clipboard access and input injection. Paste shortcuts also differ between normal applications and terminals. |
| **Live text replacement** | Accessibility text ranges, focused-element queries, synthetic selection | Reimplement against Linux accessibility/input facilities and verify application compatibility. This is a substantial part of the port. |
| **Automatic correction learning** | Monitoring accessible text and clipboard changes | Keep the correction algorithm, but replace how corrected text is observed. |
| **Permissions** | macOS microphone consent, Accessibility permission, System Settings links | Replace with Linux capability checks and any desktop/package permission flows. |
| **Settings and model storage** | Foundation preferences and application-support directories | Define Linux config, data, and cache locations; support importing dictionary rules if desired. |
| **Build and distribution** | Xcode, Metal compilation, app bundles, signing, DMG | Add a Linux build and package, desktop entry, icons, dependency handling, and CPU/GPU requirements. |
| **Model Lab** | AppKit/SwiftUI, AVFoundation, Darwin metrics | Port separately if needed. Scoring and report data are reusable; UI, audio playback, and platform metrics need changes. |

Relevant source files:

- `Package.swift`: current model dependencies and target structure.
- `Sources/SpeechCore/AudioRecorder.swift`: microphone capture and audio conversion.
- `Sources/SpeechCore/ParakeetTranscriber.swift` and `UltraTranscriber.swift`: Core ML loading and model downloads.
- `Sources/SpeechCore/QwenTranscriber.swift`: Qwen's MLX adapter.
- `Sources/SpeechCore/StreamingTranscriber.swift`: Apple Speech and Nemotron streaming adapters.
- `Sources/Bunuvi/HotkeyMonitor.swift` and `KeyboardShortcut.swift`: global keyboard handling.
- `Sources/Bunuvi/TextInserter.swift` and `LiveTextInsertion.swift`: clipboard, synthetic input, and accessibility integration.
- `Sources/Bunuvi/CorrectionMonitor.swift`: observing corrections in destination apps.
- `Sources/Bunuvi/Permissions.swift`: macOS permission handling.

For capture, [PipeWire provides microphone stream APIs](https://docs.pipewire.org/audio-capture_8c-example.html). Preserve level metering, silence detection, the two-minute cap, and audio delivery to streaming engines. Also test device changes and USB/Bluetooth microphones.

## 3. The biggest Linux complication: Wayland versus X11

"Linux compatible" needs a defined desktop target. GNOME, KDE, and other desktops do not provide identical integration behavior.

- **Global shortcuts:** use the [Global Shortcuts portal](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.GlobalShortcuts.html) where supported. It provides activation and deactivation events, but exact shortcut support needs testing.
- **Input injection on Wayland:** investigate the permission-controlled [Remote Desktop portal and libei](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html). Do not assume arbitrary background keystroke injection will work everywhere.
- **Reading and replacing editor text:** investigate [AT-SPI EditableText](https://gnome.pages.gitlab.gnome.org/at-spi2-core/libatspi/iface.EditableText.html). Support depends on what each destination application exposes.

Batch transcription followed by paste is a smaller first release than full live insertion with correction monitoring.

## 4. What can be reused?

The clearest reusable pieces are:

- The audio format and `Transcriber` interface.
- Dictation lifecycle rules, cancellation, and recording limits.
- Dictionary matching and correction inference.
- Transcript segmentation, comparison scoring, and report formats.

Some of that logic currently lives beside AppKit or Combine code, so it needs a small separation before it can compile independently. Swift itself does not require a wholesale language rewrite.

## 5. Recommended implementation order

1. **Choose one initial target:** distribution, GNOME or KDE, Wayland or X11, CPU architecture, and GPU.
2. **Prove one model with recorded files.** Measure English, Spanish, mixed speech, loading time, memory, and transcription latency. Check MLX portability before deciding to replace it.
3. **Replace microphone capture**, retaining the current audio contract.
4. **Prove a global shortcut and insertion into another app.** Do this before investing in the complete UI.
5. **Build the minimal Linux interface:** recording status, model preparation, settings, and copy-result fallback.
6. **Add live streaming, live replacement, and correction learning** after basic dictation works reliably.
7. **Package and verify on a clean Linux installation.**

Start with one model, one desktop environment, and after-recording dictation. Keep the macOS app working while adding Linux adapters.

## 6. Transcription library conclusion

Keep **FluidAudio on macOS** and evaluate **sherpa-onnx for Linux**, with Windows as a possible later target. Share the transcription interface while allowing each platform to use a different implementation. This is a recommendation based on integration fit; no comparative performance benchmark has been run.

- **[FluidAudio](https://github.com/FluidInference/FluidAudio)** already fits Bunuvi's Swift app and runs supported models through Core ML, including Neural Engine acceleration where supported. Keeping it avoids replacing the working macOS adapter solely for portability.
- **[sherpa-onnx](https://k2-fsa.github.io/sherpa/onnx/)** supports macOS, Linux, and Windows and offers multiple speech models. Its documented [Parakeet v3 support](https://k2-fsa.github.io/sherpa/onnx/pretrained_models/offline-transducer/nemo-transducer-models.html) does not establish compatibility with Bunuvi's exact Parakeet Ultra checkpoint or compiled Core ML files; verify compatible weights and decoding before selecting it.
- **[whisper.cpp](https://github.com/ggml-org/whisper.cpp)** is another cross-platform option, with Metal and optional Core ML encoder acceleration on Macs. It runs Whisper rather than Parakeet, so adopting it also changes the recognition model and requires an accuracy comparison.

Cross-platform support does not inherently make a library slower or less accurate. The trade-offs depend on the model, quantization, hardware acceleration, and native-library packaging. One shared library can reduce duplicated integration work; separate implementations can preserve platform-specific optimizations. Neither approach removes the need to port microphone capture, shortcuts, and text insertion.

Before replacing FluidAudio on macOS, compare the candidate against it using the same recordings and Mac: measure English, Spanish, and mixed-speech accuracy, response time, loading time, memory, and energy use. Separately validate the Linux candidate on the intended Linux hardware. There is currently no measured performance winner for Bunuvi.

## Key findings

- Model identity differs from runtime compatibility: retaining a model family does not mean retaining its current runtime or downloaded format.
- Desktop text integration is the largest portability risk, particularly live replacement and correction monitoring.
- Validate the existing MLX path before introducing a replacement inference stack.
- The next decision is the intended Linux distribution, desktop environment, and CPU/GPU.
