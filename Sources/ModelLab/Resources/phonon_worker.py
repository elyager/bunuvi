"""Isolated Phonon-2.5 worker, using the same JSONL protocol as BenchmarkWorker."""
import argparse
import hashlib
from importlib.metadata import version
import json
import os
from pathlib import Path
import resource
import sys
import time

RUNTIME_VERSION = '0.2.13'
MODEL_ID = 'FermionResearch/Phonon-2.5'

SUPPORTED_LANGUAGES = frozenset({
    'auto', 'ar', 'de', 'el', 'en', 'es', 'fr', 'it', 'ja', 'ko', 'nl', 'pl', 'pt', 'vi', 'zh',
})


def file_sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as file:
        for block in iter(lambda: file.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def wait_for_signal(path):
    if path is None:
        return
    deadline = time.monotonic() + 900
    while not Path(path).is_file():
        if time.monotonic() >= deadline:
            raise TimeoutError('Timed out waiting for comparison start/repetition')
        time.sleep(0.01)


def run(job, output, speech, np, prepare_seconds, runtime):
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
            if case['language'] not in SUPPORTED_LANGUAGES:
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
                result = speech.transcribe_array_detailed(samples)
                elapsed = time.perf_counter() - start
                if result.truncated:
                    raise RuntimeError('Phonon reached its output limit')
                emit(dict(type='result', case=case['id'], iteration=iteration,
                          audio_seconds=len(samples) / 16000,
                          conversion_seconds=case['conversion_seconds'],
                          transcribe_seconds=elapsed, prepare_seconds=prepare_seconds,
                          text=result.text.strip(), requested_language=case['language'],
                          effective_language='auto', samples_sha256=sample_hash))
        except Exception as error:
            emit(dict(type='case_error', case=case['id'], error=str(error)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--benchmark-job', type=Path, required=True)
    parser.add_argument('--benchmark-output', type=Path, required=True)
    args = parser.parse_args()
    job = json.loads(args.benchmark_job.read_text())
    if job['model']['engine'] != 'phonon25':
        raise ValueError('Unsupported Phonon engine')
    start = time.perf_counter()
    if version('fermion-research') != RUNTIME_VERSION:
        raise RuntimeError(f'Phonon requires fermion-research=={RUNTIME_VERSION}; run make setup-phonon')
    # Fix the backend and speed options so shell preferences cannot silently
    # change this benchmark. This is the publisher's default MLX configuration.
    os.environ['FERMION_DEVICE'] = 'mlx'
    os.environ['FERMION_P2_FAST'] = 'tdt16,dense16'
    os.environ['FERMION_P2_LEAD_PAD'] = '0.25'
    import numpy as np
    from fermion import load_speech
    speech = load_speech(MODEL_ID)
    configuration = speech.describe()
    model_directory = Path(configuration['model_dir'])
    model_hashes = {name: file_sha256(model_directory / name)
                    for name in ('model.fermion', 'config.json')}
    prepare_seconds = time.perf_counter() - start
    runtime = dict(model_id=MODEL_ID, runtime_version=RUNTIME_VERSION, backend='mlx',
                   python=sys.version, packages={name: version(name) for name in
                   ('mlx', 'mlx-audio', 'mlx-lm', 'numpy', 'torch', 'transformers')},
                   configuration=configuration, model_sha256=model_hashes)
    with args.benchmark_output.open('w') as output:
        run(job, output, speech, np, prepare_seconds, runtime)
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f'Phonon benchmark failed: {error}', file=sys.stderr)
        raise SystemExit(1)
