# ASR Model Evaluation — 2026-12-10

Comparative evaluation of Bunuvi's existing batch dictation models against four 2026 multilingual open-weight models from Hugging Face (`mlx-community`), run sequentially (`--jobs 1`, 2 repetitions per case) on the same machine and fixture suite.

## Test Environment

- **Hardware:** Apple M3 (`Mac15,12`), 16 GiB unified memory
- **OS:** macOS 27.2.1 (26B131)
- **Suite:** `Benchmarks/suite.json` (`Fixtures/spanish-english.mp3` 181.3s, `Fixtures/spanish.mp3` 27.5s, `Fixtures/english.mp3` 33.4s)
- **Runtimes:**
  - `parakeet-ultra`: Core ML via FluidAudio 0.15.4
  - `qwen-1.7b-8bit`: MLX Swift (`mlx-audio-swift` 0.1.3)
  - `phonon-2.5`: Python MLX (`fermion-research[mlx]==0.2.13`)
  - New MLX models: Python MLX (`mlx-audio==0.6.10`, `mlx==0.32.5`)

## Models Evaluated

| Model ID | Hugging Face Repo | Size (disk) | License | Outcome |
|---|---|---:|---|---|
| `cohere-transcribe-2.0-8bit` | `mlx-community/cohere-transcribe-2.0-8bit` | 2.45 GB | Apache 2.0 | **Adopted (Recommended)** |
| `cohere-transcribe-2.0-nano-8bit` | `mlx-community/cohere-transcribe-2.0-nano-8bit` | 542 MB | Apache 2.0 | **Adopted (Recommended)** |
| `parakeet-ultra` | `FluidInference/parakeet-ultra-coreml` | ~600 MB | CC-BY-4.0 | Retained (**Legacy**) |
| `qwen-1.7b-8bit` | `mlx-community/Qwen3-ASR-1.7B-8bit` | ~2.3 GB | Apache 2.0 | Retained (**Legacy**) |
| `phonon-2.5` | `FermionResearch/Phonon-2.5` | 156 MB | CC-BY-4.0 | Retained in Model Lab (**Legacy**) |
| `voxtral-mini-4b-realtime-4bit` | `mlx-community/Voxtral-Mini-4B-Realtime-2602-4bit` | 3.00 GB | Apache 2.0 | **Dropped** (slower than real-time on M3 16 GB) |
| `nemotron-unified-0.6b-8bit` | `mlx-community/nemotron-labs-unified-asr-0.6b-8bit` | 710 MB | NVIDIA Open | **Dropped** (weak Spanish & mixed WER) |

## Comparative Results

Lower WER and RTF are better. Warm RTF uses the second repetition (`transcribe_seconds / audio_seconds`); `< 1.0` is faster than real-time. Peak RSS is the worker process lifetime high-water mark (`ru_maxrss`).

| Model | Mixed `auto` WER | Mixed `es` WER | Mixed `en` WER | Spanish `auto` WER | English `auto` WER | Mixed RTF | Spanish RTF | English RTF | Peak RSS (MiB) | Terms (`mixed-auto`) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **`cohere-transcribe-2.0-8bit`** | **7.61%** | 8.63% | **7.36%** | **0.00%** | **1.52%** | 0.036x | 0.045x | 0.051x | 3,142 | 4/5 |
| **`cohere-transcribe-2.0-nano-8bit`** | **10.15%** | 9.90% | 10.41% | **0.00%** | **1.52%** | **0.011x** | **0.015x** | **0.012x** | 1,270 | 4/5 |
| `voxtral-mini-4b-realtime-4bit` | 9.64% | —* | —* | **0.00%** | **1.52%** | 1.503x | 1.285x | 1.309x | 3,223 | **5/5** |
| `parakeet-ultra` | 14.47% | 24.87% | 14.47% | 2.99% | 1.52% | 0.036x | 0.018x | 0.026x | **604** | 2/5 |
| `qwen-1.7b-8bit` | 16.75% | **7.36%** | 23.60% | 2.99% | 3.03% | 0.339x | 0.308x | 0.226x | 721 | 3/5 |
| `phonon-2.5` | 17.77% | 17.77% | 17.77% | 4.48% | 1.52% | 0.021x | 0.017x | 0.015x | 2,272 | 2/5 |
| `nemotron-unified-0.6b-8bit` | 25.13% | 17.77% | 37.31% | 10.45% | 1.52% | 0.030x | 0.025x | 0.029x | 1,479 | 0/5 |

*\*`voxtral-mini-4b-realtime-4bit` always auto-detects language; its `mixed-es`/`mixed-en` repetitions were skipped after `mixed-auto` measured 225–272s per pass.*

## Term Recognition (`mixed-auto`)

Tracked terms: `machine learning`, `déjà vu`, `GitHub`, `SwiftUI`, `ChatGPT`.

| Model | `machine learning` | `déjà vu` | `GitHub` | `SwiftUI` | `ChatGPT` | Score |
|---|:-:|:-:|:-:|:-:|:-:|:-:|
| `voxtral-mini-4b-realtime-4bit` | Yes | Yes | Yes | Yes | Yes | 5/5 |
| `cohere-transcribe-2.0-8bit` | Yes | No | Yes | Yes | Yes | 4/5 |
| `cohere-transcribe-2.0-nano-8bit` | Yes | No | Yes | Yes | Yes | 4/5 |
| `qwen-1.7b-8bit` | Yes | No | Yes | No | Yes | 3/5 |
| `parakeet-ultra` | Yes | No | Yes | No | No | 2/5 |
| `phonon-2.5` | Yes | No | Yes | No | No | 2/5 |
| `nemotron-unified-0.6b-8bit` | No | No | No | No | No | 0/5 |

## Decisions Taken

1. **Promoted `Cohere 2.0 (8-bit)` and `Cohere 2.0 Nano (8-bit)`** into Bunuvi's speech model picker (`SpeechCore.Engine`) and Model Lab as recommended options (`make setup-mlx-audio` installs the local `mlx-audio==0.6.10` runtime).
   - `Cohere 2.0 (8-bit)` delivers the lowest auto-detect mixed WER (7.61%), 0.00% Spanish WER, 1.52% English WER, and ~9.4x faster inference than Qwen3-ASR 1.7B.
   - `Cohere 2.0 Nano (8-bit)` delivers the fastest overall inference (0.011x RTF, ~90x real-time) with 10.15% mixed WER, 0.00% Spanish WER, 1.52% English WER, and ~1.27 GB RSS.
2. **Flagged `Parakeet Ultra`, `Qwen3-ASR 1.7B`, and `Phonon-2.5` as Legacy** (`isLegacy = true`) in model pickers while preserving backwards compatibility for existing preferences.
3. **Removed `voxtral-mini-4b-realtime-4bit` and `nemotron-unified-0.6b-8bit`** from Model Lab, `Benchmarks/suite.json`, and local Hugging Face caches (~3.7 GB reclaimed).
