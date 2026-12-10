# Bunuvi: Linux and Windows Migration Plan

*Prepared: December 10, 2026*  
*Companion to [linux-migration.md](linux-migration.md), expanded to cover both **Linux** and **Windows** and updated for Bunuvi's current model stack (including Cohere Transcribe 2.0).*

---

## 1. Executive Summary

**Feasibility:** Yes, a Linux and Windows version of Bunuvi is realistic. The current application is compact (~3,400 lines of Swift across `Sources/Bunuvi/` and `Sources/SpeechCore/`), well-structured, and already has a clear separation between audio/transcription contracts and UI.

**Scope of work:** This is a **platform and runtime port**, not a Swift recompile. Nearly every system-integration and inference layer currently relies on Apple-only frameworks:

- UI & lifecycle: `AppKit`, `SwiftUI`, `Combine`, `Sparkle`
- Audio & permissions: `AVFoundation`, `AVAudioEngine`, `ApplicationServices` (Accessibility)
- Input & text insertion: `CoreGraphics` (`CGEventTap`), `NSPasteboard`, `AXUIElement`
- Speech inference: `MLX` / `mlx-audio` (Cohere 2.0, Qwen3-ASR, Nemotron), `CoreML` / `FluidAudio` (Parakeet Ultra), Apple `Speech` framework

**Recommended strategy:**

1. Keep the existing native macOS Swift app intact (preserving Core ML/ANE, MLX, and Apple Speech performance).
2. Build a **shared cross-platform app for Windows and Linux** (recommended stack: **Rust + Tauri** for a lightweight native tray app, or Python + Qt if bundling a Python inference runtime).
3. Start with **batch dictation (record → transcribe → paste)** on **Windows first**, then **Linux** (starting with one target desktop), before attempting live streaming text replacement or automatic correction monitoring.

---

## 2. Architectural Options

Choose the codebase strategy before writing platform code:

| Option | Approach | Pros | Cons |
|---|---|---|---|
| **A. Keep macOS Swift app + shared Windows/Linux app (Recommended)** | Leave the macOS app untouched. Build one shared app for Windows and Linux (e.g., **Rust + Tauri**). | Zero regression on macOS; mature cross-platform crates for tray, audio (`cpal`), packaging, and auto-updates; single codebase for both new platforms. | Maintains two UI codebases (macOS Swift vs. Windows/Linux). |
| **B. Shared Swift core + native OS shells** | Extract pure logic (`CorrectionDictionary`, `LiveTranscriptSegments`, dictation state machine) into a platform-neutral Swift package; write Win32/WinUI and GTK/Qt shells. | Reuses business logic in Swift. | Swift's desktop UI and OS-binding ecosystem on Windows/Linux is thin; still requires writing C/C++/Win32/DBus bridges and replacing `Combine`/`os.Logger`. |
| **C. Single cross-platform rewrite (all 3 OSes)** | Migrate macOS, Windows, and Linux to one stack (e.g., Tauri + Rust + ONNX/sidecar). | One codebase long-term. | Discards a working native macOS app and Apple-specific optimizations (Core ML/ANE, MLX, Apple Speech). |

---

## 3. Component-by-Component Migration Matrix

| Subsystem | Current macOS Implementation | Linux Changes | Windows Changes |
|---|---|---|---|
| **Batch Speech Models** | Cohere 2.0 / Nano via Python `mlx-audio` (`Sources/SpeechCore/CohereTranscriber.swift`, `cohere_server.py`); legacy Parakeet Ultra via Core ML / `FluidAudio` (`UltraTranscriber.swift`, `ParakeetTranscriber.swift`); legacy Qwen3-ASR via MLX (`QwenTranscriber.swift`) | Replace MLX and Core ML with **ONNX Runtime / `sherpa-onnx`** (CPU/CUDA), **`whisper.cpp`**, or adapt `cohere_server.py` to PyTorch/Transformers/ONNX. | Same cross-platform runtime (**`sherpa-onnx`** with CPU/CUDA/DirectML, **`whisper.cpp`**, or PyTorch/ONNX worker). MLX does not run on Windows. |
| **Live Streaming** | Apple `Speech` framework + Nemotron MLX (`Sources/SpeechCore/StreamingTranscriber.swift`) | Replace Apple Speech entirely. Use a streaming ONNX or NeMo model (e.g., streaming `sherpa-onnx` or Nemotron). | Same streaming backend as Linux. |
| **Audio Capture** | `AVAudioEngine` + `AVAudioConverter` → 16 kHz mono Float32 (`Sources/SpeechCore/AudioRecorder.swift`) | PipeWire (preferred) or PulseAudio/ALSA. Libraries like `cpal` (Rust) or `PortAudio` abstract both Linux and Windows. Preserve 16 kHz mono Float32 output, level metering, silence detection, and the 2-minute cap. | WASAPI (also covered by `cpal` / `PortAudio`). Preserve the same 16 kHz mono Float32 contract and device-change handling (USB/Bluetooth headsets). |
| **Global Shortcuts** | `CGEventTap` + macOS virtual keycodes (`HotkeyMonitor.swift`, `KeyboardShortcut.swift`). Defaults: Right Option (hold), Fn+Space (toggle). | **X11:** `XGrabKey` / XInput2. **Wayland:** `xdg-desktop-portal` `GlobalShortcuts` (behavior varies across GNOME/KDE/wlroots). Choose Linux defaults (`Fn+Space` is not reliably interceptable; consider Right Alt or `Ctrl+Super+Space`). | `RegisterHotKey` for toggle shortcuts + low-level hook `SetWindowsHookEx(WH_KEYBOARD_LL)` for push-to-talk key-down/key-up detection (e.g., Right Alt). |
| **Text Insertion (Batch Paste)** | `NSPasteboard` + synthetic `Cmd+V` (`Sources/Bunuvi/TextInserter.swift`) | Clipboard (`wl-clipboard` on Wayland, X11 selection on X11) + input injection (`XTest` on X11; `RemoteDesktop` portal + `libei`, or `ydotool`/`wtype` on Wayland). Account for `Ctrl+V` vs `Ctrl+Shift+V` in terminals. | Win32 Clipboard (`OpenClipboard`/`SetClipboardData` with `CF_UNICODETEXT`) + `SendInput` (`Ctrl+V` or direct `KEYEVENTF_UNICODE` typing to avoid clobbering the clipboard). **UIPI caveat:** standard processes cannot inject input into elevated (Administrator) windows unless elevated or UIAccess-signed. |
| **Live Text Replacement** | Accessibility `AXUIElement` text ranges & focused element (`Sources/Bunuvi/LiveTextInsertion.swift`) | AT-SPI2 (`EditableText` interface). Support varies widely across browsers, Electron apps, and terminals. | Windows **UI Automation (UIA)** (`TextPattern` / `ValuePattern`). More consistent than AT-SPI2, though still uneven in Electron, browsers, and terminals. |
| **Automatic Correction Learning** | Monitors accessible text & clipboard changes (`Sources/Bunuvi/CorrectionMonitor.swift`) | Reuse matching/inference logic; replace observation layer with AT-SPI2 / clipboard hooks. | Reuse matching/inference logic; replace observation layer with UIA / clipboard hooks. |
| **UI, Tray & Recording Overlay** | `NSStatusItem`, `NSPopover`, floating `NSPanel` (`App.swift`, `DictationPanel.swift`, `RecordingOverlay.swift`, `Appearance.swift`) | System tray via StatusNotifierItem (SNI / AppIndicator) + GTK4/Qt/Tauri window. **Wayland caveat:** arbitrary always-on-top overlay positioning is restricted (`wlr-layer-shell` works on KDE/wlroots, not GNOME without an extension). | `Shell_NotifyIcon` system tray + borderless `WS_EX_TOPMOST \| WS_EX_NOACTIVATE` overlay window (Tauri, WinUI 3, WPF, or Qt). |
| **Permissions** | `AVCaptureDevice` mic consent + `AXIsProcessTrusted` Accessibility check (`Sources/Bunuvi/Permissions.swift`) | Portal/desktop permission prompts (Wayland GlobalShortcuts / RemoteDesktop), microphone device access checks. | Windows Privacy Settings microphone check; document UIPI limitation for Admin windows. |
| **Settings, Storage & Logging** | `UserDefaults` (`Settings.swift`), `~/Library/Application Support/Bunuvi/models/` (`Transcriber.swift`), `os.Logger` (`Log.swift`) | XDG Base Directories (`~/.config/bunuvi`, `~/.local/share/bunuvi`, `~/.cache/bunuvi`) with JSON/TOML settings and standard logging. | `%APPDATA%\Bunuvi` (config) and `%LOCALAPPDATA%\Bunuvi` (models/cache) with JSON/TOML settings and standard logging. |
| **Auto-Updates & Packaging** | `Sparkle` (`UpdaterController.swift`), Xcode/Metal build, ad-hoc or Developer ID signing, DMG (`Scripts/make-dmg.sh`, `Scripts/release.sh`) | AppImage, Flatpak, or `.deb`/`.rpm` with `.desktop` entry and icons; document CPU/GPU dependencies. | MSI / NSIS / MSIX installer; Authenticode code signing (required to avoid SmartScreen warnings); replace Sparkle with Tauri Updater, Velopack, or WinSparkle. |
| **Model Lab (Optional)** | AppKit/SwiftUI comparison app (`Sources/ModelLab/`) | Port separately only if needed; Python benchmark scripts in `Benchmarks/` are already cross-platform. | Same as Linux; `Benchmarks/` scripts can be run directly on Windows. |

---

## 4. Reusable Assets and Contracts

Even if the Windows/Linux client is written in another language, these parts of Bunuvi carry over cleanly:

- **Audio contract:** 16 kHz, mono, 32-bit little-endian float (`<f4`) PCM samples.
- **Worker IPC protocol:** The line-delimited JSON stdin/stdout protocol in `Sources/SpeechCore/Resources/cohere_server.py` (`ready` handshake, sample file path + language request, `text`/`error` response, `quit` shutdown) is OS-agnostic and works unchanged with a PyTorch/ONNX/Transformers worker on Linux and Windows.
- **Core domain rules:**
  - `Transcriber` interface (`prepare()`, `transcribe(_:language:)`) in `Sources/SpeechCore/Transcriber.swift`
  - Dictation lifecycle, cancellation, and 2-minute recording cap in `Sources/Bunuvi/DictationController.swift`
  - Correction dictionary matching and rule inference in `Sources/Bunuvi/CorrectionDictionary.swift`
  - Transcript segmentation in `Sources/Bunuvi/LiveTranscriptSegments.swift`
- **Benchmarking suite:** `Benchmarks/Fixtures/` (English, Spanish, and mixed Spanish-English recordings + reference transcripts) and `Benchmarks/benchmark.py` allow apples-to-apples WER/latency comparisons across macOS, Windows, and Linux.

---

## 5. Key Technical Risks

1. **Inference runtime vs. target hardware (CPU vs. GPU):**
   - If Windows and Linux users must run on **CPU-only** laptops, **`sherpa-onnx`** (Parakeet/Nemotron/Whisper ONNX) or **`whisper.cpp`** is strongly preferred for low memory footprint and no Python/CUDA dependency.
   - If an **NVIDIA GPU** is acceptable (or optional acceleration), a PyTorch/Transformers/vLLM or ONNX-CUDA backend can run Cohere Transcribe 2.0 and Qwen3-ASR with higher accuracy, but packaging CUDA/Python runtimes is significantly heavier.
2. **Wayland fragmentation on Linux:**
   - Global shortcuts, synthetic keystroke injection, and floating overlay windows behave differently across X11, GNOME Wayland, and KDE Wayland. Define one initial Linux target (distro + desktop environment + display server) before building.
3. **Windows UIPI (User Interface Privilege Isolation):**
   - A standard-privilege Windows app cannot send `SendInput` keystrokes into elevated (Administrator) terminals or apps. Always provide a clipboard fallback and clearly document this behavior.
4. **Live text replacement fragility:**
   - In-place streaming edits and automatic correction monitoring depend heavily on target-app accessibility support (UIA on Windows, AT-SPI2 on Linux). Both are noticeably less uniform than macOS Accessibility in Electron apps, browsers, and terminals.

---

## 6. Recommended Phased Implementation Plan

### Phase 0: Decisions & Model Validation
- Finalize the Windows/Linux stack (e.g., Rust + Tauri) and target hardware floor (CPU-only vs. GPU).
- Select 1–2 candidate cross-platform ASR engines (`sherpa-onnx`, `whisper.cpp`, or PyTorch/ONNX Cohere 2.0).
- Run `Benchmarks/Fixtures` (English, Spanish, mixed) on target Windows and Linux hardware; measure WER, model load time, RAM/VRAM, and transcription latency against current macOS baselines.

### Phase 1: Batch Dictation Vertical Slice (Windows First, Then Linux)
- **Start with Windows** because it has a single unified OS API surface (WASAPI + `WH_KEYBOARD_LL` + `SendInput` + `WS_EX_TOPMOST`), establishing a working reference before handling Linux's X11/Wayland split.
- Implement the minimal end-to-end loop:
  1. Global push-to-talk and toggle shortcuts
  2. 16 kHz mono Float32 microphone capture with level metering and silence/length caps
  3. Local batch transcription with the validated model
  4. Text insertion into the focused app (with copy-to-clipboard fallback)
- Repeat the vertical slice on the chosen initial Linux target (e.g., Ubuntu GNOME or KDE Plasma).

### Phase 2: Minimal UI, Dictionary & Packaging
- Build the system tray menu, recording overlay/indicator, model download & preparation status UI, shortcut picker, language selector, and manual correction dictionary UI.
- Implement XDG (Linux) and `%APPDATA%`/`%LOCALAPPDATA%` (Windows) storage and dictionary import/export.
- Set up packaging and updates:
  - **Windows:** NSIS or MSI installer, code signing, updater integration.
  - **Linux:** AppImage or Flatpak, `.desktop` entry, icon, clean-VM verification.

### Phase 3: Live Streaming & Automatic Correction Learning
- Add a cross-platform streaming ASR engine to replace Apple Speech / Nemotron MLX.
- Implement live in-place text replacement via UIA (Windows) and AT-SPI2 (Linux), with graceful fallback to commit-on-pause or batch paste for unsupported apps.
- Port automatic correction monitoring (`CorrectionMonitor`) once insertion is reliable across target apps.

---

## 7. Open Decisions for Future Implementation

Before starting Phase 1, confirm:

1. **Stack choice:** Keep the Swift macOS app and build a shared Rust + Tauri app for Windows/Linux, or use another stack?
2. **Hardware baseline:** Must the default model run smoothly on CPU-only machines, or is an NVIDIA GPU required/optional?
3. **Initial Linux target:** Which distribution, desktop environment (GNOME vs. KDE), and display server (Wayland vs. X11) will be supported first?
4. **Release priority:** Ship Windows first, Linux first, or both together at Phase 1?
