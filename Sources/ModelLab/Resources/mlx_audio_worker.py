"""Isolated mlx-audio STT worker, using the same JSONL protocol as BenchmarkWorker."""
import argparse
import hashlib
from importlib.metadata import version
import json
import os
from pathlib import Path
import resource
import sys
import time

RUNTIME_VERSION = '0.6.10'

ENGINES = {
    'cohereTranscribe2': {
        'model_id': 'mlx-community/cohere-transcribe-2.0-8bit',
        'language_mode': 'hint',
    },
    'cohereTranscribe2Nano': {
        'model_id': 'mlx-community/cohere-transcribe-2.0-nano-8bit',
        'language_mode': 'hint',
    },
}


def wait_for_signal(path):
    if path is None:
        return
    deadline = time.monotonic() + 900
    while not Path(path).is_file():
        if time.monotonic() >= deadline:
            raise TimeoutError('Timed out waiting for comparison start/repetition')
        time.sleep(0.01)


def transcribe_samples(engine, model, samples, language, mx):
    if engine in ('cohereTranscribe2', 'cohereTranscribe2Nano'):
        result = model.generate(
            samples,
            language=language,
            transcript_mode='verbatim',
            max_tokens=1024,
            sample_rate=16000,
        )
        return result.text.strip(), language
    raise ValueError(f'Unsupported mlx-audio engine: {engine}')


def run(job, output, model, np, mx, prepare_seconds, runtime):
    engine = job['model']['engine']

    def emit(record):
        record['model'] = job['model']['id']
        record['peak_rss_bytes'] = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        output.write(json.dumps(record, ensure_ascii=False, sort_keys=True) + '\n')
        output.flush()
        os.fsync(output.fileno())

    emit(dict(type='prepared', prepare_seconds=prepare_seconds, **runtime))
    signal = job.get('startSignal')
    wait_for_signal(signal)
    for case in job['cases']:
        try:
            if 'error' in case:
                raise ValueError(case['error'])
            if case['language'] not in ('auto', 'en', 'es'):
                raise ValueError('Invalid language')
            samples = np.fromfile(case['samples'], dtype='<f4')
            if not len(samples):
                raise ValueError('Empty audio')
            sample_hash = hashlib.sha256(samples.tobytes()).hexdigest()
            for iteration in range(max(1, job['repetitions'])):
                if signal:
                    emit(dict(type='iteration_ready', iteration=iteration))
                    wait_for_signal(f'{signal}-{iteration}')
                start = time.perf_counter()
                text, effective_language = transcribe_samples(
                    engine, model, samples, case['language'], mx
                )
                elapsed = time.perf_counter() - start
                if mx is not None and hasattr(mx, 'clear_cache'):
                    mx.clear_cache()
                emit(dict(type='result', case=case['id'], iteration=iteration,
                          audio_seconds=len(samples) / 16000,
                          conversion_seconds=case['conversion_seconds'],
                          transcribe_seconds=elapsed, prepare_seconds=prepare_seconds,
                          text=text, requested_language=case['language'],
                          effective_language=effective_language, samples_sha256=sample_hash))
        except Exception as error:
            emit(dict(type='case_error', case=case['id'], error=str(error)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--benchmark-job', type=Path, required=True)
    parser.add_argument('--benchmark-output', type=Path, required=True)
    args = parser.parse_args()
    job = json.loads(args.benchmark_job.read_text())
    engine = job['model']['engine']
    if engine not in ENGINES:
        raise ValueError(f'Unsupported mlx-audio engine: {engine}')
    model_id = ENGINES[engine]['model_id']
    os.environ.setdefault('HF_HUB_DISABLE_XET', '1')
    start = time.perf_counter()
    installed = version('mlx-audio')
    if installed != RUNTIME_VERSION:
        raise RuntimeError(
            f'mlx-audio worker requires mlx-audio=={RUNTIME_VERSION} (found {installed}); run make setup-mlx-audio'
        )
    import mlx.core as mx
    import numpy as np
    from mlx_audio.stt.utils import load
    model = load(model_id)
    prepare_seconds = time.perf_counter() - start
    packages = {}
    for name in ('mlx', 'mlx-audio', 'numpy', 'transformers', 'huggingface-hub'):
        try:
            packages[name] = version(name)
        except Exception:
            pass
    runtime = dict(model_id=model_id, runtime_version=RUNTIME_VERSION, backend='mlx',
                   python=sys.version, packages=packages)
    with args.benchmark_output.open('w') as output:
        run(job, output, model, np, mx, prepare_seconds, runtime)
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f'mlx-audio benchmark failed: {error}', file=sys.stderr)
        raise SystemExit(1)
