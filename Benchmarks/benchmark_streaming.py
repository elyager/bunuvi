#!/usr/bin/env python3
"""Paced Spanish file replay: existing Apple live engine versus chunked Ultra."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys

from benchmark import ROOT, hardware_info, score, words

REVISION = '95eaa59a39d4394f047a4dc5cce480388a60d1b6'
ARMS = {
    'apple-es': ['--stream-apple'],
    'ultra-chunks-2s': ['--stream-ultra', '--chunk-seconds', '2', '--strategy', 'chunks'],
    'ultra-chunks-4s': ['--stream-ultra', '--chunk-seconds', '4', '--strategy', 'chunks'],
    'ultra-prefix-2s': ['--stream-ultra', '--chunk-seconds', '2', '--strategy', 'prefix'],
}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def summarize(rows):
    summaries = []
    for arm in ARMS:
        group = [r for r in rows if r['arm'] == arm and r['status'] == 'ok']
        if not group:
            continue
        summary = {'arm': arm, 'completed': len(group),
                   'distinct_transcripts': len({r['text'] for r in group})}
        for metric in ('wer', 'cer', 'first_partial_seconds', 'end_to_final_seconds',
                       'first_correct_opening_seconds',
                       'elapsed_seconds', 'prepare_seconds', 'partial_updates_during_audio',
                       'median_update_gap_seconds', 'max_update_gap_seconds'):
            values = [r[metric] for r in group if r.get(metric) is not None]
            summary[metric] = statistics.median(values) if values else None
        summary['wer_min'] = min(r['wer'] for r in group)
        summary['wer_max'] = max(r['wer'] for r in group)
        summaries.append(summary)
    return summaries


def report(output, rows, manifest):
    summaries = summarize(rows)
    (output / 'results.json').write_text(json.dumps(
        {'manifest': manifest, 'summaries': summaries, 'records': rows}, ensure_ascii=False, indent=2))
    lines = ['# Ultra por fragmentos frente a Apple: español en tiempo real', '',
             'Audio reproducido a velocidad real, paquetes de 100 ms, procesos secuenciales. '
             'Apple usa el mismo SpeechTranscriber es-MX de la aplicación, con resultados '
             'volátiles y rápidos. Ultra usa el snapshot fijado y la misma configuración Core ML de la aplicación.', '',
             'Cada repetición crea un proceso y carga el modelo; preparación y conversión quedan fuera '
             'del reloj de reproducción. Se rota el orden de las variantes en cada repetición. '
             'Las medianas incluyen todas las repeticiones; no son mediciones de caché fría controlada.', '',
             '| Variante | n | Primer texto s | Primeras 3 palabras correctas s | Fin del audio → final s | Actualizaciones durante audio | WER % | CER % |',
             '|---|---:|---:|---:|---:|---:|---:|---:|---:|']
    fmt = lambda value: '—' if value is None else f'{value:.3f}'
    for row in summaries:
        lines.append(f"| {row['arm']} | {row['completed']} | {fmt(row['first_partial_seconds'])} | "
                     f"{fmt(row['first_correct_opening_seconds'])} | "
                     f"{fmt(row['end_to_final_seconds'])} | {row['partial_updates_during_audio']:.0f} | "
                     f"{row['wer'] * 100:.2f} | {row['cer'] * 100:.2f} |")
    if summaries:
        best = min(summaries, key=lambda r: r['wer'])
        lines += ['', f"Menor error final: **{best['arm']}**, WER {best['wer'] * 100:.2f}%."]
        correct = [r for r in summaries if r['first_correct_opening_seconds'] is not None]
        if correct:
            fastest = min(correct, key=lambda r: r['first_correct_opening_seconds'])
            lines += [f"Apertura correcta más rápida: **{fastest['arm']}**, "
                      f"{fastest['first_correct_opening_seconds']:.3f} s (mediana)."]
    if manifest.get('timing_caveat'):
        lines += ['', '**Advertencia de medición:** ' + manifest['timing_caveat']]
    lines += ['', '## Método y límites', '',
              '- `chunks`: fragmentos independientes sin solapamiento; los cortes pueden partir palabras. '
              'Cada resultado se añade al anterior.',
              '- `prefix`: vuelve a transcribir todo el audio recibido cada 2 s, reemplazando la hipótesis. '
              'Conserva contexto y permite correcciones, pero el trabajo aumenta con la duración.',
              '- Primer texto se mide desde el inicio de reproducción. Fin → final resta la duración '
              'real del audio al tiempo total e incluye cola, último fragmento y finalización; '
              'no se limita al tiempo dentro de finish().',
              '- Primeras 3 palabras correctas mide la primera hipótesis que empieza con «Ayer por la» '
              'según la referencia; distingue texto temprano equivocado de una apertura correcta. '
              'No implica que esas palabras permanezcan estables después.',
              '- Las actualizaciones cuentan hipótesis distintas recibidas antes de suministrar el último paquete. '
              'No indican latencia por palabra ni texto estable. Los JSONL conservan todos los eventos.',
              '- WER/CER ignoran mayúsculas y puntuación, conservan acentos y distinguen cifras de números '
              'escritos. La referencia suministrada no se auditó de nuevo contra el audio. '
              'Es una grabación de español; no permite generalizar a otros hablantes, ruido o idiomas.',
              '- No se abre la interfaz, no se usa el micrófono y no se mide inserción o pegado. '
              'Otras aplicaciones y el estado térmico pueden afectar los tiempos.', '',
              '## Referencia', '', manifest['reference'], '']
    for arm in manifest['arms']:
        group = [r for r in rows if r['arm'] == arm]
        lines += [f'## {arm}', '']
        for row in group:
            if row['status'] != 'ok':
                lines += [f"Repetición {row['repetition']}: ERROR {row.get('error')}", '']
                continue
            lines += [f"Repetición {row['repetition']}: primer texto {fmt(row['first_partial_seconds'])} s; "
                      f"fin → final {fmt(row['end_to_final_seconds'])} s; "
                      f"WER {row['wer'] * 100:.2f}% "
                      f"({row['substitutions']} sustituciones, {row['deletions']} omisiones, "
                      f"{row['insertions']} inserciones).", '', row['text'], '']
    (output / 'report.md').write_text('\n'.join(lines))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=ROOT / '.build/release/ModelLab')
    parser.add_argument('--model-path', type=Path, default=ROOT / f'.build/benchmark-models/parakeet-ultra-{REVISION}')
    parser.add_argument('--repetitions', type=int, default=3)
    parser.add_argument('--arms', nargs='+', choices=ARMS, default=list(ARMS))
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error('repetitions must be positive')
    for component in ('Encoder', 'Decoder', 'JointDecisionv3', 'Preprocessor'):
        if not (args.model_path / f'{component}.mlmodelc/coremldata.bin').is_file():
            parser.error(f'Missing local Ultra component: {component}')
    args.output.mkdir(parents=True, exist_ok=False)
    runtime = args.output / 'runtime'
    runtime.mkdir()
    binary = runtime / 'ModelLab'
    shutil.copy2(args.binary, binary)
    for bundle in args.binary.parent.glob('*.bundle'):
        shutil.copytree(bundle, runtime / bundle.name)
    audio = ROOT / 'Benchmarks/Fixtures/spanish.mp3'
    reference_file = ROOT / 'Benchmarks/Fixtures/spanish.md'
    manifest = dict(created_utc=datetime.now(timezone.utc).isoformat(), platform=platform.platform(),
                    hardware=hardware_info(), audio=str(audio), audio_sha256=digest(audio),
                    reference=reference_file.read_text().strip(), reference_sha256=digest(reference_file),
                    binary_sha256=digest(binary), ultra_revision=REVISION,
                    ultra_component_sha256={str(p.relative_to(args.model_path)): digest(p)
                        for p in args.model_path.rglob('*') if p.is_file()
                        and p.name in ('coremldata.bin', 'weight.bin', 'parakeet_v3_vocab.json')},
                    model_path=str(args.model_path.resolve()), repetitions=args.repetitions,
                    arms={arm: ARMS[arm] for arm in args.arms})
    (args.output / 'manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2))
    rows = []
    try:
        for repetition in range(1, args.repetitions + 1):
            order = list(args.arms)
            rotation = (repetition - 1) % len(order)
            for arm in order[rotation:] + order[:rotation]:
                stem = args.output / f'{arm}-{repetition}'
                command = [str(binary.resolve()), *ARMS[arm], '--file', str(audio), '--seconds', '120', '--lang', 'es']
                if arm.startswith('ultra'):
                    command += ['--model-path', str(args.model_path.resolve())]
                print(f'{arm} repetition {repetition}/{args.repetitions}', flush=True)
                row = dict(arm=arm, repetition=repetition, command=command, status='error')
                with stem.with_suffix('.jsonl').open('w') as raw, stem.with_suffix('.log').open('w') as log:
                    process = subprocess.Popen(command, stdout=raw, stderr=log)
                    try:
                        returncode = process.wait(timeout=180)
                    except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
                        process.terminate()
                        try:
                            process.wait(timeout=10)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait()
                        if isinstance(error, KeyboardInterrupt):
                            raise
                        returncode = -1
                events = []
                for line in stem.with_suffix('.jsonl').read_text().splitlines():
                    try:
                        event = json.loads(line)
                    except json.JSONDecodeError:
                        continue
                    if isinstance(event, dict):
                        events.append(event)
                finals = [e for e in events if e.get('type') == 'final']
                if returncode == 0 and len(finals) == 1 and finals[0]['audio_seconds'] > 0:
                    row.update(finals[0])
                    row.update(score(manifest['reference'], row['text']))
                    row['end_to_final_seconds'] = row['elapsed_seconds'] - row['audio_seconds']
                    opening = words(manifest['reference'])[:3]
                    row['first_correct_opening_seconds'] = next((e['elapsed_seconds'] for e in events
                        if e.get('type') in ('partial', 'final') and words(e['text'])[:3] == opening), None)
                    partials = [e['elapsed_seconds'] for e in events if e.get('type') == 'partial' and e['during_audio']]
                    gaps = [b - a for a, b in zip(partials, partials[1:])]
                    row['median_update_gap_seconds'] = statistics.median(gaps) if gaps else None
                    row['max_update_gap_seconds'] = max(gaps) if gaps else None
                    row['status'] = 'ok'
                else:
                    row['error'] = f'worker exit={returncode}; final records={len(finals)}; see {stem.name}.log'
                rows.append(row)
                report(args.output, rows, manifest)
                print(f"  {row['status']}: WER={row.get('wer')} first={row.get('first_partial_seconds')}", flush=True)
    finally:
        report(args.output, rows, manifest)
    return 0 if len(rows) == args.repetitions * len(args.arms) and all(r['status'] == 'ok' for r in rows) else 1


if __name__ == '__main__':
    sys.exit(main())
