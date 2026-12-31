# Benchmarks & Model Lab

Run commands from the project root. Audio and reference fixtures live in `Benchmarks/Fixtures/`.

## Model Lab

```sh
make model-lab
open ".build/release/Model Lab.app"
```

Model Lab is a standalone comparison app sharing `SpeechCore` adapters and model caches with Bunuvi (quit Bunuvi first for clean memory baselines). It compares two batch or paced-streaming models (100 ms real-time packets) individually or simultaneously across a synchronized start barrier, reporting WER/CER, latency, RTF, partial timelines, and peak process RSS.

- Comparison history is saved in `~/Library/Application Support/Model Lab/Comparisons` (supports retesting audio and importing CLI benchmark folders).
- Run `make test-model-lab` for its unit tests.

## CLI benchmarks

```sh
make model-lab
make setup-mlx-audio  # required for Cohere 2.0 / Nano (Python 3.13+)
make setup-tinyasr    # optional, for TinyASR INT4 Zipformer (Rust/cargo)
make setup-phonon     # optional, for legacy Phonon-2.5 (Python 3.11; override with PHONON_PYTHON=...)

python3 Benchmarks/benchmark.py --stress
python3 Benchmarks/benchmark.py --models cohere-transcribe-2.0-8bit cohere-transcribe-2.0-nano-8bit --repetitions 3
python3 Benchmarks/benchmark.py --models parakeet-ultra qwen-1.7b-8bit phonon-2.5 --repetitions 3
python3 Benchmarks/benchmark.py --models parakeet-ultra --prepare-only
make test-benchmarks
```

- Suite config: `Benchmarks/suite.json` (English, Spanish, and mixed ES/EN). Engines: `cohereTranscribe2`, `cohereTranscribe2Nano`, `tinyASR` (benchmark-only; override with `BUNUVI_TINYASR_LIB` / `BUNUVI_TINYASR_MODELS`), `parakeetUltra` (legacy), `qwen` (legacy), `phonon25` (legacy, benchmark-only; override Python with `BUNUVI_PHONON_PYTHON`).
- Reports default to a new directory in `/tmp`; pass `--output .build/benchmarks/<name>` for an ignored local folder. Output includes `report.md`, `results.json`, and worker logs.
- Paced Spanish streaming benchmark:

```sh
python3 Benchmarks/benchmark_streaming.py --output .build/benchmarks/streaming-run
```

## Latest batch comparison (3 repetitions, `--jobs 1`)

| Model | English `auto` (33.4 s) | Spanish `auto` (27.5 s) | Mixed ES/EN `auto` (181.3 s) | Prepare | Peak RSS |
|---|---:|---:|---:|---:|---:|
| `cohere-transcribe-2.0-8bit` | 1.52% WER · 1.15 s | 0.00% WER · 0.98 s | 7.61% WER · 6.44 s | 2.11 s | 1,036 MiB |
| `cohere-transcribe-2.0-nano-8bit` | 1.52% WER · 0.40 s | 0.00% WER · 0.41 s | 10.15% WER · 3.29 s | 0.99 s | 707 MiB |
| `parakeet-ultra` | 1.52% WER · 0.17 s | 2.99% WER · 0.15 s | 14.47% WER · 0.68 s | 13.57 s | 649 MiB |
| `tinyasr-en-es-it-pt` | 3.03% WER · 0.36 s | 2.99% WER · 0.23 s | 49.75% WER · 1.83 s | 0.31 s | 328 MiB |

- **TinyASR takeaway:** Fast (~41 MB on disk, 0.31 s load, 0 hallucinations on 5 s / 30 s silence, linear scaling to 12 min at RTF 0.011) and competitive on monolingual EN/ES, but enforces strictly one language per recognition (`tinylid` locks to a single language upfront), causing 49.75%–56.60% WER on mixed ES/EN code-switching. Kept as a benchmark-only engine; **Cohere 2.0 Nano (8-bit)** remains the default with **Parakeet Ultra** as fallback.

## Diagnostics & logs

**Headless batch self-test** (prints prepare/transcribe timing and transcript):

```sh
say -v Samantha -o /tmp/en.wav --data-format=LEI16@22050 "Hello world, this is a test."
.build/release/Bunuvi --transcribe /tmp/en.wav [--cohere-nano|--ultra] [--lang en|es|auto]
```

**Live insertion verification** (tests Accessibility range replacement, paste fallback, and clipboard restoration in a temporary field):

```sh
.build/release/Bunuvi --benchmark-live-insertion --benchmark-output /tmp/live-insertion.json
```

**Streaming probes** (prints JSONL partial transcripts; never inserts text; omit `--file` to test mic input):

```sh
.build/release/ModelLab --stream-apple --lang en --file Benchmarks/Fixtures/english.mp3 --seconds 120
.build/release/ModelLab --stream-apple --lang es --file Benchmarks/Fixtures/spanish.mp3 --seconds 120
.build/release/ModelLab --stream-nemotron --file Benchmarks/Fixtures/spanish-english.mp3 --seconds 120
```

**Live debug logging:**

```sh
/usr/bin/log stream --predicate 'subsystem == "dev.elyager.bunuvi"' --info
```
