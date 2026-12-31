#!/usr/bin/env python3
"""Dependency-free benchmark runner. Isolated workers own inference; this owns scoring/reports."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import hashlib
from collections import Counter
import json
import os
from pathlib import Path
import platform
import re
import statistics
import shutil
import subprocess
import time
import threading
import unicodedata

ROOT = Path(__file__).resolve().parents[1]
ACTIVE_WORKERS = set()
WORKER_LOCK = threading.Lock()
CANCELLED = threading.Event()


def hardware_info():
    info = {}
    for name in ('hw.memsize', 'hw.model', 'machdep.cpu.brand_string'):
        try:
            result = subprocess.run(['/usr/sbin/sysctl', '-n', name], capture_output=True, text=True, timeout=5)
            info[name] = result.stdout.strip() if result.returncode == 0 else None
        except (OSError, subprocess.TimeoutExpired):
            info[name] = None
    return info


def words(text):
    # Keep accents and numbers; ignore case/punctuation, including apostrophes.
    return re.findall(r"[^\W_]+", unicodedata.normalize("NFC", text).casefold(), re.UNICODE)


def edit_counts(reference, hypothesis):
    """Levenshtein with deterministic substitution/deletion/insertion accounting, O(m) memory."""
    row = [(i, 0, 0, i) for i in range(len(hypothesis) + 1)]
    for i, expected in enumerate(reference, 1):
        next_row = [(i, 0, i, 0)]
        for j, actual in enumerate(hypothesis, 1):
            if expected == actual:
                next_row.append(row[j - 1])
            else:
                cost, sub, delete, insert = row[j - 1]
                substitution = (cost + 1, sub + 1, delete, insert)
                cost, sub, delete, insert = row[j]
                deletion = (cost + 1, sub, delete + 1, insert)
                cost, sub, delete, insert = next_row[j - 1]
                insertion = (cost + 1, sub, delete, insert + 1)
                next_row.append(min((substitution, deletion, insertion), key=lambda x: x[0]))
        row = next_row
    cost, sub, delete, insert = row[-1]
    return dict(errors=cost, substitutions=sub, deletions=delete, insertions=insert)


def character_distance(reference, hypothesis):
    """Exact bit-vector Levenshtein; avoids a quadratic Python loop for long transcripts."""
    if not reference:
        return len(hypothesis)
    equality = {}
    for index, character in enumerate(reference):
        equality[character] = equality.get(character, 0) | (1 << index)
    mask = (1 << len(reference)) - 1
    high = 1 << (len(reference) - 1)
    positive, negative, distance = mask, 0, len(reference)
    for character in hypothesis:
        equal = equality.get(character, 0)
        vertical = equal | negative
        horizontal = (((equal & positive) + positive) ^ positive) | equal
        plus = negative | ~(horizontal | positive)
        minus = positive & horizontal
        if plus & high:
            distance += 1
        elif minus & high:
            distance -= 1
        plus = ((plus << 1) | 1) & mask
        minus = (minus << 1) & mask
        positive = (minus | ~(vertical | plus)) & mask
        negative = plus & vertical
    return distance


def score(reference, text, terms=()):
    expected, actual = words(reference), words(text)
    edits = edit_counts(expected, actual)
    compact_ref, compact_actual = ' '.join(expected), ' '.join(actual)
    expected_punctuation = Counter(c for c in reference if unicodedata.category(c).startswith('P'))
    actual_punctuation = Counter(c for c in text if unicodedata.category(c).startswith('P'))
    punctuation_overlap = sum((expected_punctuation & actual_punctuation).values())
    punctuation_total = sum(expected_punctuation.values()) + sum(actual_punctuation.values())
    result = dict(edits, strict_cer=character_distance(reference, text) / len(reference) if reference else None,
                  punctuation_count_f1=2 * punctuation_overlap / punctuation_total if punctuation_total else None,
                  reference_words=len(expected), output_words=len(actual),
                  output_characters=len(text),
                  wer=edits['errors'] / len(expected) if expected else None,
                  cer=character_distance(compact_ref, compact_actual) / len(compact_ref) if compact_ref else None,
                  exact_match=reference.strip() == text.strip(),
                  unexpected_words_on_silence=len(actual) if not expected else None)
    normalized = ' ' + compact_actual + ' '
    result['terms'] = {term: (' ' + ' '.join(words(term)) + ' ') in normalized for term in terms}
    return result


def prepare_cases(suite, base, stress):
    cases, metadata = [], {}
    for sample in suite['samples']:
        reference = (base / sample['reference']).resolve().read_text().strip()
        audio = (base / sample['audio']).resolve()
        if not audio.is_file():
            raise ValueError(f'Missing audio: {audio}')
        for language in sample.get('languages', ['auto']):
            case_id = f"{sample['id']}-{language}"
            case = dict(id=case_id, audio=str(audio), language=language, copies=1)
            cases.append(case)
            metadata[case_id] = dict(reference=reference, terms=sample.get('terms', []),
                                     audio_sha256=hashlib.sha256(audio.read_bytes()).hexdigest(), **case)
        if stress:
            for copies in (2, 4):
                case = dict(id=f"{sample['id']}-auto-x{copies}", audio=str(audio), language='auto', copies=copies)
                cases.append(case)
                metadata[case['id']] = dict(reference=' '.join([reference] * copies),
                                            terms=sample.get('terms', []), **case)
    if stress:
        for duration in (5, 30):
            case = dict(id=f'silence-{duration}s', language='auto', copies=1, silenceSeconds=duration)
            cases.append(case)
            metadata[case['id']] = dict(reference='', terms=[], **case)
    return cases, metadata



def run_model(model, cases, args, output):
    if CANCELLED.is_set():
        return dict(model=model['id'], status='cancelled')
    model = dict(model)
    directory = output / model['id']
    directory.mkdir()
    job_path = directory / 'job.json'
    job_payload = dict(model=model, cases=cases, repetitions=args.repetitions)
    if getattr(args, 'resolved_vocabulary', None):
        job_payload['vocabulary'] = args.resolved_vocabulary
    job_path.write_text(json.dumps(job_payload, indent=2))
    started = time.perf_counter()
    status = dict(model=model['id'], status='ok')
    command = [str(args.binary)]
    command += ['--benchmark-job', str(job_path), '--benchmark-output', str(directory / 'raw.jsonl')]
    environment = dict(os.environ, LLVM_PROFILE_FILE=str(directory / 'coverage.profraw'))
    with (directory / 'runtime.log').open('w') as log:
        try:
            worker = subprocess.Popen(command,
                                      stdout=log, stderr=subprocess.STDOUT,
                                      env=environment)
            with WORKER_LOCK:
                ACTIVE_WORKERS.add(worker)
            try:
                if CANCELLED.is_set():
                    worker.terminate()
                try:
                    returncode = worker.wait(timeout=args.timeout)
                except subprocess.TimeoutExpired:
                    worker.kill()
                    worker.wait()
                    raise
            finally:
                with WORKER_LOCK:
                    ACTIVE_WORKERS.discard(worker)
            if returncode:
                status.update(status='failed', error=f'Worker exit {returncode}; see runtime.log')
        except subprocess.TimeoutExpired:
            status.update(status='timeout', error=f'Worker exceeded {args.timeout}s')
        except OSError as error:
            status.update(status='failed', error=str(error))
    if status['status'] == 'ok':
        raw = directory / 'raw.jsonl'
        try:
            records = [json.loads(line) for line in raw.read_text().splitlines()]
            completed_count = sum(r['type'] == 'result' for r in records)
            if completed_count != len(cases) * args.repetitions or any(r['type'] == 'case_error' for r in records):
                status.update(status='partial', error='Some inferences failed or did not produce results')
            if not any(r['type'] == 'prepared' for r in records):
                status.update(status='failed', error='No successful model preparation record')
        except (OSError, ValueError, KeyError) as error:
            status.update(status='failed', error=f'Invalid worker output: {error}')
    status['worker_wall_seconds'] = time.perf_counter() - started
    print(f"{model['id']}: {status['status']} ({status['worker_wall_seconds']:.1f}s)", flush=True)
    return status


def make_report(output, metadata, statuses, args):
    records = []
    for status in statuses:
        raw = output / status['model'] / 'raw.jsonl'
        if raw.exists():
            for line in raw.read_text().splitlines():
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue  # A native crash may leave a partial final line.
                if record['type'] == 'result':
                    case = metadata[record['case']]
                    record.update(score(case['reference'], record['text'], case['terms']))
                    record['rtf'] = record['transcribe_seconds'] / record['audio_seconds']
                    record['decode_to_text_seconds'] = record['conversion_seconds'] + record['transcribe_seconds']
                    record['paste_seconds'] = None
                records.append(record)
    summaries = []
    groups = {}
    for record in records:
        if record['type'] == 'result':
            groups.setdefault((record['model'], record['case']), []).append(record)
    for (model, case_id), rows in groups.items():
        warm = rows[1:] or rows
        summaries.append(dict(model=model, case=case_id, repetitions=len(rows),
                              distinct_transcripts=len({r['text'] for r in rows}),
                              warm_median_seconds=statistics.median(r['transcribe_seconds'] for r in warm),
                              minimum_seconds=min(r['transcribe_seconds'] for r in rows),
                              maximum_seconds=max(r['transcribe_seconds'] for r in rows),
                              minimum_wer=min(r['wer'] for r in rows) if rows[0]['wer'] is not None else None,
                              maximum_wer=max(r['wer'] for r in rows) if rows[0]['wer'] is not None else None,
                              minimum_output_words=min(r['output_words'] for r in rows),
                              maximum_output_words=max(r['output_words'] for r in rows)))
    (output / 'results.json').write_text(json.dumps(dict(statuses=statuses, summaries=summaries, records=records), ensure_ascii=False, indent=2))
    lines = ['# Comparación de modelos de dictado', '',
             f'Ejecución: {output.name}. Procesos simultáneos: {args.jobs}. Repeticiones: {args.repetitions}.', '',
             'WER/CER menores son mejores. WER conserva acentos y números, e ignora mayúsculas y puntuación. '
             'No equipara números escritos con cifras; revise las transcripciones para distinguir formato de errores. '
             'WER puede superar 100%. Las referencias proporcionadas se consideran correctas; no se han auditado contra el audio.', '',
             'RTF = tiempo de inferencia / duración del audio; <1 procesa más rápido que tiempo real. '
             'Preparación incluye descarga si hacía falta y carga; no equivale a arranque con caché fría. '
             'La primera repetición de cada caso se muestra aparte; solo el primer caso es la primera inferencia del modelo. Las medianas usan las siguientes repeticiones cuando existen.', '',
             'RSS es el máximo acumulado del proceso, no memoria exclusiva del modelo ni toda la memoria GPU/ANE. '
             'El tiempo hasta texto incluye conversión e inferencia, excluye carga, grabación y pegado. '
             'El pegado se mide por separado si se adjunta paste.json; no se estima a partir de inferencia.', '',
             'Las pruebas x2/x4 concatenan la misma grabación y referencia: evalúan duración y omisiones, '
             'no prueban un límite máximo universal. El silencio mide palabras inventadas. '
             'Con procesos simultáneos, la contención cambia las latencias; no compare esos tiempos con ejecuciones aisladas.', '']
    auto_only = sorted({r['model'] for r in records
                        if r.get('effective_language') == 'auto' and r.get('requested_language') in ('en', 'es')})
    if auto_only:
        lines.extend([f"{', '.join(auto_only)} siempre detectan el idioma automáticamente: los casos en/es no fuerzan el idioma.", ''])
    lines.extend(['| Modelo | Caso | Audio s | Primera s | Mediana s | RTF | WER % | CER % | Palabras salida/ref | RSS MiB |',
                  '|---|---|---:|---:|---:|---:|---:|---:|---:|---:|'])
    for status in statuses:
        model_records = [r for r in records if r.get('model') == status['model']]
        for case_id in metadata:
            rows = [r for r in model_records if r.get('case') == case_id and r['type'] == 'result']
            if not rows:
                continue
            warm = rows[1:] or rows
            row = rows[-1]
            median = statistics.median(r['transcribe_seconds'] for r in warm)
            fmt = lambda value: '—' if value is None else f'{value * 100:.2f}'
            lines.append(f"| {status['model']} | {case_id} | {row['audio_seconds']:.1f} | "
                         f"{rows[0]['transcribe_seconds']:.2f} | {median:.2f} | {median / row['audio_seconds']:.3f} | "
                         f"{fmt(statistics.median(r['wer'] for r in rows) if row['wer'] is not None else None)} | "
                         f"{fmt(statistics.median(r['cer'] for r in rows) if row['cer'] is not None else None)} | "
                         f"{row['output_words']}/{row['reference_words']} | {row['peak_rss_bytes'] / 2**20:.0f} |")
        prepared = next((r for r in model_records if r['type'] == 'prepared'), None)
        lines.extend(['', f"{status['model']}: {status['status']}. " +
                      (f"Preparación: {prepared['prepare_seconds']:.2f}s. " if prepared else '') + status.get('error', '')])
        for record in model_records:
            if record['type'] == 'case_error':
                lines.append(f"- {record['case']}: {record['error']}")
        completed = {r['case'] for r in model_records if r['type'] == 'result'}
        missing = set(metadata) - completed
        if missing:
            lines.append('Casos sin resultado: ' + ', '.join(sorted(missing)))
    paste_path = output / 'paste.json'
    if paste_path.exists():
        paste = json.loads(paste_path.read_text())
        lines.extend(['', '## Pegado verificado en un campo AppKit', '',
                      'Medido aparte de inferencia, con el insertador de producción. Resolución aproximada: 5 ms. '
                      'Una muestra por tamaño, en orden ascendente; no representa todas las aplicaciones.', '',
                      '| Caracteres | Entrega completa | Tiempo ms |', '|---:|---|---:|'])
        for row in paste.get('records', []):
            elapsed = row.get('paste_seconds')
            lines.append(f"| {row['characters']} | {row['delivered']} | " + (f"{elapsed * 1000:.1f}" if elapsed is not None else '—') + ' |')
        if paste.get('error'):
            lines.append('Error de pegado: ' + paste['error'])
    else:
        lines.extend(['', 'Pegado: no medido; requiere el probe de UI por separado.'])
    lines.extend(['', 'Transcripciones, errores por repetición y términos: results.json. '
                  'Salida original y registros nativos: carpetas de cada modelo.', ''])
    (output / 'report.md').write_text('\n'.join(lines))
    return records


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--suite', type=Path, default=ROOT / 'Benchmarks/suite.json')
    parser.add_argument('--binary', type=Path, default=ROOT / '.build/release/ModelLab')
    parser.add_argument('--output', type=Path, help='New output directory (default: /tmp/bunuvi-bench-TIMESTAMP)')
    parser.add_argument('--models', nargs='+', help='Select model IDs from the suite')
    parser.add_argument('--repetitions', type=int, default=3)
    parser.add_argument('--jobs', type=int, default=1, help='Concurrent model workers; 1 for fair latency')
    parser.add_argument('--timeout', type=float, default=1800, help='Seconds per model worker, including downloads')
    parser.add_argument('--stress', action='store_true', help='Add x2/x4 recordings and 5s/30s silence')
    parser.add_argument('--paste-results', type=Path, help='Attach JSON from a separate controlled paste probe')
    parser.add_argument('--prepare-only', action='store_true', help='Download/load selected models without inference')
    parser.add_argument('--vocabulary', help='Comma-separated custom vocabulary terms (or @path to newline-separated file)')
    parser.add_argument('--vocabulary-from-suite', action='store_true', help='Use target terms from the suite as custom vocabulary')
    args = parser.parse_args()
    if args.jobs < 1 or args.repetitions < 1 or args.timeout <= 0:
        parser.error('jobs, repetitions and timeout must be positive')
    args.suite = args.suite.resolve()
    args.binary = args.binary.resolve()
    suite = json.loads(args.suite.read_text())
    models = suite['models']
    supported_engines = (
        'cohereTranscribe2', 'cohereTranscribe2Nano',
        'parakeetUltra', 'qwen', 'phonon25', 'tinyASR',
    )
    for model in models:
        if model['engine'] not in supported_engines:
            parser.error(f"Unsupported engine: {model['engine']}")
        if any(key in model for key in ('modelID', 'modelPath', 'vocabularyPath', 'downloadURL')):
            parser.error('Benchmarks use the pinned application models; custom model overrides are unsupported')
    ids = [m['id'] for m in models]
    if len(set(ids)) != len(ids) or any(not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]*', mid) for mid in ids):
        parser.error('Model IDs must be unique safe directory names')
    if args.models:
        if set(args.models) - set(ids):
            parser.error('Unknown model ID')
        models = [m for m in models if m['id'] in args.models]
    if not models:
        parser.error('No models selected')
    if not args.binary.is_file():
        parser.error('Missing native binary; run make model-lab first')
    cases, metadata = ([], {}) if args.prepare_only else prepare_cases(suite, args.suite.parent, args.stress)
    vocab_terms = []
    if args.vocabulary_from_suite:
        for sample in suite['samples']:
            for term in sample.get('terms', []):
                if term not in vocab_terms:
                    vocab_terms.append(term)
    if args.vocabulary:
        if args.vocabulary.startswith('@'):
            raw_terms = Path(args.vocabulary[1:]).read_text().splitlines()
        else:
            raw_terms = args.vocabulary.split(',')
        for raw in raw_terms:
            term = raw.strip()
            if term and term not in vocab_terms:
                vocab_terms.append(term)
    args.resolved_vocabulary = vocab_terms
    if len({c['id'] for c in cases}) != len(cases):
        parser.error('Duplicate case IDs')
    output = (args.output or Path('/tmp') / ('bunuvi-bench-' + datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S%fZ'))).resolve()
    output.mkdir(parents=True, exist_ok=False)
    # Freeze executable/resources so rebuilding the app cannot change a running suite.
    if args.paste_results:
        shutil.copy2(args.paste_results, output / 'paste.json')
    runtime = output / 'runtime'
    runtime.mkdir()
    shutil.copy2(args.binary, runtime / args.binary.name)
    for bundle in args.binary.parent.glob('*.bundle'):
        shutil.copytree(bundle, runtime / bundle.name)
    args.binary = runtime / args.binary.name
    binary_hash = hashlib.sha256(args.binary.read_bytes()).hexdigest()
    (output / 'manifest.json').write_text(json.dumps(dict(
        suite=suite, cases=metadata, platform=platform.platform(), machine=platform.machine(),
        hardware=hardware_info(), jobs=args.jobs, repetitions=args.repetitions,
        binary=str(args.binary), binary_sha256=binary_hash), ensure_ascii=False, indent=2))
    print(f'Results: {output}', flush=True)
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        try:
            statuses = list(pool.map(lambda m: run_model(m, cases, args, output), models))
        except KeyboardInterrupt:
            CANCELLED.set()
            with WORKER_LOCK:
                for worker in ACTIVE_WORKERS:
                    try:
                        worker.terminate()
                    except ProcessLookupError:
                        pass
            statuses = [dict(model=m['id'], status='cancelled') for m in models]
            print('Cancelled; preserving completed results.', flush=True)
    records = make_report(output, metadata, statuses, args)
    print(f"Report: {output / 'report.md'}", flush=True)
    results = [r for r in records if r['type'] == 'result']
    expected = len(models) * len(cases) * args.repetitions
    if CANCELLED.is_set():
        return 130
    return 1 if any(s['status'] != 'ok' for s in statuses) or len(results) != expected else 0


if __name__ == '__main__':
    raise SystemExit(main())
