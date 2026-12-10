# Benchmarks and Model Lab

Run all commands from the project root. Audio and reference fixtures live in
`Benchmarks/Fixtures/`.

## Model Lab

Build the standalone app with `make model-lab`, then open
`.build/release/Model Lab.app`. It has its own `ModelLab` executable, app identity
and microphone permission. Bunuvi has no Model Lab window or benchmark worker.
The apps share speech adapters and existing model caches, so there is no second
copy of the model implementation or forced weight download. They can run independently.
Use `make test-model-lab` for its comparison and streaming tests.

1. Choose two different models, a language hint, and **Individual**,
   **Simultaneous**, or both execution modes. The production batch adapters and
   Phonon-2.5 are available; first use may download weights. Phonon requires the
   one-time setup below and detects language automatically.
2. Choose an English, Spanish, or mixed reference passage, or write your own.
   Record yourself reading it (up to two minutes), or import an audio file.
3. Listen back and edit the reference to match what you actually said.
4. Run the comparison. Each model gets the exact same saved 16 kHz mono WAV.
   The default full test runs three inferences per model individually and three
   together. Simultaneous workers load first and wait at a shared start barrier
   before every repetition, keeping each pair of inferences aligned.
5. Compare transcripts side by side, word/character error rates, substitutions,
   omissions/additions, first inference, warm median, real-time factor, and peak
   process RSS. Individual mode launches one worker at a time; simultaneous mode
   measures contention. Batch models process the completed recording; live models receive paced audio packets and report partial text.

History is stored locally in `~/Library/Application Support/Model Lab/Comparisons`.
On first launch, existing history in `Bunuvi/Comparisons` is copied into the new
folder if it does not already exist. The original history is retained.
Each run retains its audio, reference, language, model selections, repetition
results, audio/executable SHA-256 hashes, OS/memory/CPU metadata, worker jobs and
runtime logs. **Files** reveals these artifacts, **Listen** plays the saved audio,
and **Retest audio** reuses it with a new configuration. Cancellation preserves
completed results; an interrupted app run is marked interrupted on next launch.
Recorded audio stays on disk with the history. Remove its run folder to delete it.

Each pass highlights wrong words in red with the expected word beside them,
missing words as orange `[missing: word]` markers, and added words in blue with
an underline and `+` marker. The original transcript remains available to copy.
Highlights are calculated from each run's saved reference, including older runs.

Scores ignore punctuation/case but preserve accents and numeric spellings. WER
can exceed 100%; an exact-match flag separately checks the original text. Warm
medians exclude each worker's first inference. Loading time can include downloads
and compilation; filesystem/model caches are not cleared. RSS is a worker's
lifetime process peak, not total GPU/Neural Engine memory or exclusive weight size.
For a cleaner baseline, quit Bunuvi before running comparisons; its resident
dictation model can still occupy memory while the separate app is running.

The existing CLI suite remains available for repeatable file/stress tests and
experimental configurations. Use **Import benchmark report…** to select an old
benchmark output folder containing `report.md`; the app copies its report,
`results.json`, and `manifest.json` into history. Imported reports keep their
original benchmark metrics and do not pretend to be native interactive runs.

### Streaming comparisons

The model pickers now include a **Live streaming** section: Apple Speech in
English or Mexican Spanish (macOS 26+), and Nemotron 3.5 with automatic/mixed language.
These reuse the adapters from Bunuvi's live dictation and streaming probes.
Streaming locales come from the chosen adapter; **Batch language** only controls
batch models.

Record or import audio as usual, then compare two streaming models or a streaming
model against a batch model. Each streaming pass feeds the same saved audio in
100 ms packets at speaking speed. The first packet arrives after 100 ms, as it
would during capture. Both model workers synchronize before every simultaneous
pass; sessions are prepared before the start barrier. No microphone is opened
during replay, and no audio is dropped to hide a model falling behind.

The running view shows cumulative partial hypotheses, replacing earlier text.
Each saved pass retains its partial timeline, time to first nonempty partial,
number of changed hypotheses before audio ends, final delay after the scheduled
end of audio, final-flush time, maximum input backlog, and session preparation
time. Unchanged/empty callbacks do not count as updates. Final transcripts use
the same WER/CER scoring and error highlighting as batch results.

Streaming wall times include audio pacing; their wall/audio ratios are not pure
inference RTF. Use first-text latency, final delay and backlog to assess live
responsiveness. Repeated streaming passes create fresh sessions; preparation is
reported separately and may include reloading a model. Each pass lasts at least
the recording's duration, so a full individual-plus-simultaneous test takes
several times that duration. This tests streaming with repeatable paced-file
input; microphone capture and live insertion into other apps are separate checks.

## CLI benchmarks

Build Model Lab and compare the supported batch models:

```sh
make model-lab
make setup-mlx-audio  # Python/MLX runtime required for Cohere 2.0 (8-bit & Nano)
make setup-phonon     # optional Python/MLX runtime, required for Phonon-2.5 (Legacy)
python3 Benchmarks/benchmark.py --stress
python3 Benchmarks/benchmark.py --models cohere-transcribe-2.0-8bit cohere-transcribe-2.0-nano-8bit --repetitions 3
python3 Benchmarks/benchmark.py --models parakeet-ultra qwen-1.7b-8bit --repetitions 3
python3 Benchmarks/benchmark.py --models phonon-2.5 --repetitions 3
python3 Benchmarks/benchmark.py --models parakeet-ultra --prepare-only
python3 -m unittest discover -s Benchmarks -p test_benchmark.py
```

The suite covers English, Spanish, mixed speech, language hints, repeated recordings,
and silence. Engines are `cohereTranscribe2`, `cohereTranscribe2Nano`, `parakeetUltra` (legacy),
`qwen` (legacy), and `phonon25` (legacy, benchmark-only). Model overrides are unsupported.
See [docs/benchmarks/2026-12-10-model-evaluation.md](../docs/benchmarks/2026-12-10-model-evaluation.md)
for the saved 7-model evaluation report.
`--suite` accepts another audio/reference
suite; `--jobs 2` runs concurrent workers and changes the meaning of latency results.

Reports default to a new directory in `/tmp`. Use `--output .build/benchmarks/my-run`
for an ignored local result folder. Existing output directories are never overwritten.
`report.md` is in Spanish; `results.json` preserves transcripts and WER/CER,
conversion/inference times, term checks, and process RSS. Workers retain their jobs
and logs. `--timeout` includes model preparation; interrupted runs retain completed
results and stop only their own workers. `--paste-results` attaches separately
measured delivery results. These file benchmarks never record audio or alter settings.

Historical reports for retired models are retained as evidence; they do not describe
the current supported catalog. Model Lab also compares Apple Speech (English/Spanish)
and Nemotron 3.5 in paced streaming mode.

### Phonon-2.5

[Phonon-2.5](https://huggingface.co/FermionResearch/Phonon-2.5) is Fermion Research's
multilingual model, derived from NVIDIA Parakeet TDT 0.6B v3, with CC-BY-4.0 weights.
This integration uses its official Python MLX runtime on Apple silicon. It is a
batch choice in Model Lab and is included in the default CLI suite, independently
of Bunuvi's production dictation choices.

Run `make setup-phonon` once. This creates `.build/phonon-venv` and installs
`fermion-research[mlx]==0.2.13`. Python 3.11 is the default; use
`make setup-phonon PHONON_PYTHON=/absolute/path/to/python3.13` to choose another
Python 3.10+ interpreter. First inference preparation downloads the publisher's
checksum-pinned model into its Fermion cache. The environment is local to this
checkout; a relocated checkout needs setup again. `BUNUVI_PHONON_PYTHON` can point
to another environment's absolute Python executable (also for a launched app).

The Swift worker converts audio through the same converter as Ultra/Qwen, saves
the exact 16 kHz Float32 samples, then replaces itself with the Python worker.
Cancellation and timeouts therefore target the inference process directly.
The model loads once per worker, with no inference warm-up before the first pass.
Repeated and simultaneous runs use the existing preparation and per-pass barriers.
Conversion excludes sample-file handoff; inference excludes reading those samples.
RSS uses the inference process's high-water mark, rather than exclusive model memory.

Phonon always detects language, including mixed English/Spanish: `en`/`es` suite
cases repeat the same automatic decoding, rather than force a language. Each raw
result records requested/effective language. Preparation records the runtime and
dependency versions, weight/config hashes and effective decoder configuration.
The benchmark fixes MLX with the publisher's default `tdt16,dense16` speed options
and 0.25-second leading pad. The 156 MB download size does not describe resident
memory; this default expands encoder weights to fp16 for inference.

## Paced Ultra versus Apple Spanish

```sh
make model-lab
python3 Benchmarks/benchmark_streaming.py --output .build/benchmarks/ultra-streaming-new
```

This headless benchmark replays `Benchmarks/Fixtures/spanish.mp3` in 100 ms packets at real-time speed,
three times per variant, one process at a time. It uses the existing Apple
SpeechTranscriber Spanish configuration (`es-MX`, volatile and fast results), Ultra
with independent 2/4-second chunks, and Ultra retranscribing the growing audio
every 2 seconds. Ultra uses the local pinned snapshot documented above; no app
settings, clipboard, microphone, or UI are involved. Prefix decoding can revise
earlier words and its compute cost grows with the recording.

The Spanish report includes WER/CER, first-text latency, and delay from the actual
audio end until the final result, including the final chunk decode. Raw JSONL
retains every hypothesis and supplied audio duration; logs and model/audio/binary
hashes are saved separately. Loading and file conversion are excluded from live
timing. Each repetition loads a new process; these are not controlled cold-cache
measurements. This evaluates one Spanish recording, not word-level latency,
long-session sustainability, live insertion, or the system keyboard Dictation UI.

## Diagnostics

### Live transcription and insertion probes

Build Model Lab with `make model-lab`, then replay a recording at speech speed:

```sh
.build/release/ModelLab --stream-apple --lang en --file Benchmarks/Fixtures/english.mp3 --seconds 120
.build/release/ModelLab --stream-apple --lang es --file Benchmarks/Fixtures/spanish.mp3 --seconds 120
.build/release/ModelLab --stream-nemotron --file Benchmarks/Fixtures/spanish-english.mp3 --seconds 120
```

Apple Speech uses a fixed English or Spanish locale and requires macOS 26+.
Nemotron 3.5 uses automatic language detection for mixed speech. First use downloads
missing assets. Both commands print cumulative partial transcripts as JSONL and
never insert text into another app. `--seconds` must be greater than zero and at
most 120. Omit `--file` to test microphone input; that requires permission.

The selected Apple/Nemotron adapters are also used by the app's optional live
dictation mode. Probe commands remain separate and never insert text. To verify
production live range replacement in a temporary AppKit field, with existing
Accessibility permission and without microphone capture:

```sh
.build/release/Bunuvi --benchmark-live-insertion --benchmark-output /tmp/live-insertion.json
```

This checks partial revisions, paste-only inputs, rapid updates, Unicode,
surrounding-text preservation, focus loss, manual edits, cursor movement and
clipboard restoration. It does not establish
compatibility with every destination app.

Run `make test` for the model-selection and shortcut/controller unit tests.
These do not download models or record audio.

A headless self-test transcribes an audio file and prints timing:

```sh
say -v Samantha -o /tmp/en.wav --data-format=LEI16@22050 "Hello world, this is a test."
.build/release/Bunuvi --transcribe /tmp/en.wav                  # Parakeet Ultra (default)
.build/release/Bunuvi --transcribe /tmp/en.wav --ultra          # Parakeet Ultra
.build/release/Bunuvi --transcribe /tmp/en.wav --qwen           # Qwen3-ASR 1.7B
.build/release/Bunuvi --transcribe /tmp/es.wav --lang es        # force Spanish
```

The standalone Model Lab executable also supports repeatable CLI comparisons:

```sh
make model-lab
python3 Benchmarks/benchmark.py --stress
```

Debug logging streams live via:

```sh
/usr/bin/log stream --predicate 'subsystem == "dev.elyager.bunuvi"' --info
```
