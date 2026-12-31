"""Isolated TinyASR C-API worker, using the same JSONL protocol as BenchmarkWorker."""
import argparse
import array
import ctypes
import hashlib
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import time

SUPPORTED_LANGUAGES = frozenset({'auto', 'en', 'es', 'it', 'pt'})
DEFAULT_MODEL_PACK = 'en-es-it-pt.tzf'


def wait_for_signal(path):
    if path is None:
        return
    deadline = time.monotonic() + 900
    while not Path(path).is_file():
        if time.monotonic() >= deadline:
            raise TimeoutError('Timed out waiting for comparison start/repetition')
        time.sleep(0.01)


def performance_core_count():
    try:
        result = subprocess.run(
            ['/usr/sbin/sysctl', '-n', 'hw.perflevel0.physicalcpu'],
            capture_output=True, text=True, timeout=5,
        )
        if result.returncode == 0:
            count = int(result.stdout.strip())
            if count > 0:
                return count
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return max(1, min(4, os.cpu_count() or 1))


def join_words(words):
    parts = []
    for word in words:
        text = word.get('text', '')
        if not text:
            continue
        if not parts or word.get('join'):
            parts.append(text)
        else:
            parts.append(' ' + text)
    return ''.join(parts).strip()


class TinyASRRuntime:
    def __init__(self, lib_path, models_dir, threads=None):
        self.lib_path = Path(lib_path)
        self.models_dir = Path(models_dir)
        self.threads = threads or performance_core_count()
        self.lib = ctypes.CDLL(str(self.lib_path))
        self._bind()

        asr_path = self.models_dir / DEFAULT_MODEL_PACK
        vad_path = self.models_dir / 'silero_vad.onnx'
        lid_path = self.models_dir / 'tinylid.bin'
        for path in (asr_path, vad_path, lid_path):
            if not path.is_file():
                raise FileNotFoundError(f'TinyASR model file missing: {path}')

        err = ctypes.create_string_buffer(512)
        self.models = self.lib.tinyasr_load_file(
            str(asr_path).encode('utf-8'),
            str(vad_path).encode('utf-8'),
            err,
            len(err),
        )
        if not self.models:
            raise RuntimeError(f"tinyasr_load_file failed: {err.value.decode('utf-8', 'replace')}")
        self.lib.tinyasr_set_threads(self.models, ctypes.c_uint32(self.threads))

        lang_count = self.lib.tinyasr_lang_count(self.models)
        self.languages = [
            self.lib.tinyasr_lang(self.models, ctypes.c_uint32(i)).decode('utf-8')
            for i in range(lang_count)
        ]
        self.candidates = ','.join(self.languages).encode('utf-8')

        lid_bytes = lid_path.read_bytes()
        self.lid = self.lib.tinylid_load(lid_bytes, len(lid_bytes))
        if not self.lid:
            self.lib.tinyasr_free(self.models)
            self.models = None
            raise RuntimeError('tinylid_load failed')
        vad_bytes = vad_path.read_bytes()
        self.lib.tinylid_set_vad(self.lid, vad_bytes, len(vad_bytes))
        self.lib.tinylid_set_threads(self.lid, ctypes.c_uint32(self.threads))
        self.api_version = int(self.lib.tinyasr_version())

    def _bind(self):
        c_void_p = ctypes.c_void_p
        c_char_p = ctypes.c_char_p
        c_float_p = ctypes.POINTER(ctypes.c_float)
        c_size_t = ctypes.c_size_t
        c_uint32 = ctypes.c_uint32
        c_int32 = ctypes.c_int32
        c_float = ctypes.c_float

        self.lib.tinyasr_version.argtypes = []
        self.lib.tinyasr_version.restype = c_uint32

        self.lib.tinyasr_load_file.argtypes = [c_char_p, c_char_p, c_char_p, c_size_t]
        self.lib.tinyasr_load_file.restype = c_void_p

        self.lib.tinyasr_free.argtypes = [c_void_p]
        self.lib.tinyasr_free.restype = None

        self.lib.tinyasr_set_threads.argtypes = [c_void_p, c_uint32]
        self.lib.tinyasr_set_threads.restype = None

        self.lib.tinyasr_lang_count.argtypes = [c_void_p]
        self.lib.tinyasr_lang_count.restype = c_uint32

        self.lib.tinyasr_lang.argtypes = [c_void_p, c_uint32]
        self.lib.tinyasr_lang.restype = c_char_p

        self.lib.tinyasr_file_new.argtypes = [c_void_p, c_char_p, c_uint32, c_char_p, c_size_t]
        self.lib.tinyasr_file_new.restype = c_void_p

        self.lib.tinyasr_file_set_context.argtypes = [c_void_p, c_char_p, c_char_p, c_char_p, c_float]
        self.lib.tinyasr_file_set_context.restype = None

        self.lib.tinyasr_file_push.argtypes = [c_void_p, c_float_p, c_size_t]
        self.lib.tinyasr_file_push.restype = None

        self.lib.tinyasr_file_finish.argtypes = [c_void_p]
        self.lib.tinyasr_file_finish.restype = None

        self.lib.tinyasr_file_next.argtypes = [c_void_p]
        self.lib.tinyasr_file_next.restype = c_char_p

        self.lib.tinyasr_file_free.argtypes = [c_void_p]
        self.lib.tinyasr_file_free.restype = None

        self.lib.tinylid_load.argtypes = [c_char_p, c_size_t]
        self.lib.tinylid_load.restype = c_void_p

        self.lib.tinylid_free.argtypes = [c_void_p]
        self.lib.tinylid_free.restype = None

        self.lib.tinylid_set_vad.argtypes = [c_void_p, c_char_p, c_size_t]
        self.lib.tinylid_set_vad.restype = c_int32

        self.lib.tinylid_set_threads.argtypes = [c_void_p, c_uint32]
        self.lib.tinylid_set_threads.restype = None

        self.lib.tinylid_detect.argtypes = [
            c_void_p, c_float_p, c_size_t, c_char_p, c_char_p, c_size_t, ctypes.POINTER(c_float),
        ]
        self.lib.tinylid_detect.restype = c_int32

    def close(self):
        if getattr(self, 'lid', None):
            self.lib.tinylid_free(self.lid)
            self.lid = None
        if getattr(self, 'models', None):
            self.lib.tinyasr_free(self.models)
            self.models = None

    def transcribe(self, samples_bytes, sample_count, language, vocabulary=()):
        pcm = (ctypes.c_float * sample_count).from_buffer_copy(samples_bytes)
        effective_language = language
        if language == 'auto':
            lang_out = ctypes.create_string_buffer(32)
            prob = ctypes.c_float(0.0)
            rc = self.lib.tinylid_detect(
                self.lid, pcm, sample_count, self.candidates, lang_out, len(lang_out), ctypes.byref(prob)
            )
            effective_language = lang_out.value.decode('utf-8') if rc == 1 else 'en'

        err = ctypes.create_string_buffer(512)
        f = self.lib.tinyasr_file_new(
            self.models, effective_language.encode('utf-8'), ctypes.c_uint32(0), err, len(err)
        )
        if not f:
            raise RuntimeError(f"tinyasr_file_new({effective_language}) failed: {err.value.decode('utf-8', 'replace')}")
        try:
            if vocabulary:
                ctx = ', '.join(vocabulary).encode('utf-8')
                self.lib.tinyasr_file_set_context(f, ctx, None, None, ctypes.c_float(0.0))
            words = []
            chunk_size = 16000 * 5
            offset = 0
            while offset < sample_count:
                n = min(chunk_size, sample_count - offset)
                ptr = ctypes.cast(ctypes.byref(pcm, offset * ctypes.sizeof(ctypes.c_float)), ctypes.POINTER(ctypes.c_float))
                self.lib.tinyasr_file_push(f, ptr, n)
                while True:
                    chunk = self.lib.tinyasr_file_next(f)
                    if not chunk:
                        break
                    words.extend(json.loads(chunk.decode('utf-8')))
                offset += n
            self.lib.tinyasr_file_finish(f)
            while True:
                chunk = self.lib.tinyasr_file_next(f)
                if not chunk:
                    break
                words.extend(json.loads(chunk.decode('utf-8')))
            return join_words(words), effective_language
        finally:
            self.lib.tinyasr_file_free(f)


def load_samples_bytes(path):
    raw = Path(path).read_bytes()
    if len(raw) % 4 != 0:
        raise ValueError('Corrupt float32 sample file')
    return raw, len(raw) // 4


def run(job, output, runtime, prepare_seconds, metadata):
    vocabulary = job.get('vocabulary') or []

    def emit(record):
        record['model'] = job['model']['id']
        record['peak_rss_bytes'] = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        output.write(json.dumps(record, ensure_ascii=False, sort_keys=True) + '\n')
        output.flush()
        os.fsync(output.fileno())

    emit(dict(type='prepared', prepare_seconds=prepare_seconds, **metadata))
    signal = job.get('startSignal')
    wait_for_signal(signal)
    for case in job['cases']:
        try:
            if 'error' in case:
                raise ValueError(case['error'])
            if case['language'] not in SUPPORTED_LANGUAGES:
                raise ValueError(f"Unsupported language for TinyASR en-es-it-pt: {case['language']}")
            samples_bytes, sample_count = load_samples_bytes(case['samples'])
            if sample_count == 0:
                raise ValueError('Empty audio')
            sample_hash = hashlib.sha256(samples_bytes).hexdigest()
            for iteration in range(max(1, job['repetitions'])):
                if signal:
                    emit(dict(type='iteration_ready', iteration=iteration))
                    wait_for_signal(f'{signal}-{iteration}')
                start = time.perf_counter()
                text, effective_language = runtime.transcribe(
                    samples_bytes, sample_count, case['language'], vocabulary=vocabulary
                )
                elapsed = time.perf_counter() - start
                emit(dict(
                    type='result', case=case['id'], iteration=iteration,
                    audio_seconds=sample_count / 16000,
                    conversion_seconds=case['conversion_seconds'],
                    transcribe_seconds=elapsed, prepare_seconds=prepare_seconds,
                    text=text, requested_language=case['language'],
                    effective_language=effective_language, samples_sha256=sample_hash,
                ))
        except Exception as error:
            emit(dict(type='case_error', case=case['id'], error=str(error)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--benchmark-job', type=Path, required=True)
    parser.add_argument('--benchmark-output', type=Path, required=True)
    parser.add_argument('--lib', type=Path, required=True)
    parser.add_argument('--models-dir', type=Path, required=True)
    args = parser.parse_args()
    job = json.loads(args.benchmark_job.read_text())
    if job['model']['engine'] != 'tinyASR':
        raise ValueError(f"Unsupported TinyASR engine: {job['model']['engine']}")
    start = time.perf_counter()
    runtime = TinyASRRuntime(args.lib, args.models_dir)
    prepare_seconds = time.perf_counter() - start
    metadata = dict(
        model_pack=DEFAULT_MODEL_PACK,
        languages=runtime.languages,
        threads=runtime.threads,
        api_version=runtime.api_version,
        backend='tinyasr-cpu',
        python=sys.version,
    )
    try:
        with args.benchmark_output.open('w') as output:
            run(job, output, runtime, prepare_seconds, metadata)
    finally:
        runtime.close()
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f'TinyASR benchmark failed: {error}', file=sys.stderr)
        raise SystemExit(1)
