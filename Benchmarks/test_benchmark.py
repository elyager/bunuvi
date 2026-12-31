import unittest
from benchmark import character_distance, edit_counts, score, run_model, main
import itertools
import array
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
from unittest.mock import patch, Mock

spec = importlib.util.spec_from_file_location(
    'phonon_worker', Path(__file__).resolve().parents[1] / 'Sources/ModelLab/Resources/phonon_worker.py')
phonon_worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(phonon_worker)

mlx_spec = importlib.util.spec_from_file_location(
    'mlx_audio_worker', Path(__file__).resolve().parents[1] / 'Sources/ModelLab/Resources/mlx_audio_worker.py')
mlx_audio_worker = importlib.util.module_from_spec(mlx_spec)
mlx_spec.loader.exec_module(mlx_audio_worker)

tinyasr_spec = importlib.util.spec_from_file_location(
    'tinyasr_worker', Path(__file__).resolve().parents[1] / 'Sources/ModelLab/Resources/tinyasr_worker.py')
tinyasr_worker = importlib.util.module_from_spec(tinyasr_spec)
tinyasr_spec.loader.exec_module(tinyasr_worker)


class MetricsTests(unittest.TestCase):
    def test_character_distance_matches_dynamic_programming(self):
        strings = [''.join(chars) for size in range(4) for chars in itertools.product('ab', repeat=size)]
        for a in strings:
            for b in strings:
                self.assertEqual(character_distance(a, b), edit_counts(a, b)['errors'], (a, b))

    def test_independent_edit_types(self):
        self.assertEqual(edit_counts(['a', 'b'], ['a', 'c']),
                         dict(errors=1, substitutions=1, deletions=0, insertions=0))
        self.assertEqual(edit_counts(['a', 'b'], ['a'])['deletions'], 1)
        self.assertEqual(edit_counts(['a'], ['a', 'b'])['insertions'], 1)

    def test_case_punctuation_unicode_and_accents(self):
        self.assertEqual(score('¿Qué tal, GitHub?', 'QUÉ TAL github')['wer'], 0)
        self.assertEqual(score('café', 'cafe\u0301')['wer'], 0)
        self.assertEqual(score('sí', 'si')['wer'], 1)

    def test_silence_and_unbounded_wer(self):
        self.assertIsNone(score('', 'invented text')['wer'])
        self.assertEqual(score('', 'invented text')['unexpected_words_on_silence'], 2)
        self.assertEqual(score('a', 'a b c')['wer'], 2)

    def test_terms_match_whole_token_sequences(self):
        result = score('GitHub', 'github machine learning swiftly', ['GitHub', 'machine learning', 'Swift'])
        self.assertEqual(result['terms'], {'GitHub': True, 'machine learning': True, 'Swift': False})


class WorkerFailureTests(unittest.TestCase):
    def test_prepare_only_completes_report_with_supported_models(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            suite = root / 'suite.json'
            suite.write_text(json.dumps({'models': [
                {'id': 'cohere2', 'engine': 'cohereTranscribe2'},
                {'id': 'cohere2-nano', 'engine': 'cohereTranscribe2Nano'},
                {'id': 'ultra', 'engine': 'parakeetUltra'},
                {'id': 'qwen', 'engine': 'qwen'},
                {'id': 'phonon', 'engine': 'phonon25'},
                {'id': 'tinyasr', 'engine': 'tinyASR'},
            ], 'samples': []}))
            worker = root / 'worker'
            worker.write_text('#!/bin/sh\nprintf \'%s\\n\' \'{"type":"prepared","prepare_seconds":0}\' > "$4"\n')
            worker.chmod(0o755)
            output = root / 'results'
            arguments = ['benchmark.py', '--suite', str(suite), '--binary', str(worker),
                         '--output', str(output), '--prepare-only']
            with patch('sys.argv', arguments):
                self.assertEqual(main(), 0)
            self.assertTrue((output / 'report.md').is_file())

    def test_native_case_failure_is_partial_even_with_zero_exit(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            args = SimpleNamespace(suite=output / 'suite.json', binary=output / 'Bunuvi', repetitions=3, timeout=1)
            def worker(command, **kwargs):
                Path(command[-1]).write_text(json.dumps({'type': 'prepared'}) + '\n' +
                                             json.dumps({'type': 'case_error', 'error': 'output limit'}) + '\n')
                return Mock(wait=Mock(return_value=0))
            with patch('benchmark.subprocess.Popen', side_effect=worker):
                result = run_model({'id': 'test', 'engine': 'parakeetUltra'}, [{'id': 'long'}], args, output)
            self.assertEqual(result['status'], 'partial')

    def test_timeout_stays_explicit(self):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary)
            args = SimpleNamespace(suite=output / 'suite.json', binary=output / 'Bunuvi', repetitions=1, timeout=1)
            worker = Mock(wait=Mock(side_effect=[subprocess.TimeoutExpired('Bunuvi', 1), -9]))
            with patch('benchmark.subprocess.Popen', return_value=worker):
                result = run_model({'id': 'test', 'engine': 'qwen'}, [], args, output)
            self.assertEqual(result['status'], 'timeout')
            worker.kill.assert_called_once()
            self.assertEqual(worker.wait.call_count, 2)


class PhononWorkerTests(unittest.TestCase):
    def test_repetitions_share_loaded_model_samples_and_start_barriers(self):
        samples = array.array('f', [0.25, -0.25] * 800)
        np = SimpleNamespace(fromfile=Mock(return_value=samples))
        speech = Mock()
        speech.transcribe_array_detailed.return_value = SimpleNamespace(text=' Hola hello ', truncated=False)
        job = dict(model=dict(id='phonon', engine='phonon25'), repetitions=2, startSignal='/tmp/start',
                   cases=[dict(id='mixed-es', language='es', samples='input.f32', conversion_seconds=0.1)])
        waited = []
        with tempfile.TemporaryFile(mode='w+') as output:
            def wait(path):
                output.seek(0)
                records = [json.loads(line) for line in output]
                self.assertEqual(records[-1]['type'], 'prepared' if path == '/tmp/start' else 'iteration_ready')
                waited.append(path)
            with patch.object(phonon_worker, 'wait_for_signal', side_effect=wait):
                phonon_worker.run(job, output, speech, np, 0.2, {})
            output.seek(0)
            records = [json.loads(line) for line in output]
        self.assertEqual(waited, ['/tmp/start', '/tmp/start-0', '/tmp/start-1'])
        self.assertEqual(speech.transcribe_array_detailed.call_count, 2)
        self.assertTrue(all(call.args[0] is samples for call in speech.transcribe_array_detailed.call_args_list))
        results = [r for r in records if r['type'] == 'result']
        self.assertEqual([r['iteration'] for r in results], [0, 1])
        self.assertTrue(all(r['requested_language'] == 'es' and r['effective_language'] == 'auto' for r in results))
        self.assertEqual(results[0]['samples_sha256'], hashlib.sha256(samples.tobytes()).hexdigest())
        self.assertEqual(results[0]['audio_seconds'], 0.1)
        self.assertEqual(results[0]['text'], 'Hola hello')

    def test_conversion_and_truncation_failures_preserve_other_cases(self):
        samples = array.array('f', [0.0] * 1600)
        np = SimpleNamespace(fromfile=Mock(return_value=samples))
        speech = Mock()
        speech.transcribe_array_detailed.side_effect = [
            SimpleNamespace(text='partial', truncated=True),
            SimpleNamespace(text='complete', truncated=False),
        ]
        job = dict(model=dict(id='phonon'), repetitions=1, cases=[
            dict(id='bad-audio', error='Empty audio'),
            dict(id='truncated', language='auto', samples='a.f32', conversion_seconds=0),
            dict(id='good', language='auto', samples='b.f32', conversion_seconds=0),
        ])
        with tempfile.TemporaryFile(mode='w+') as output:
            phonon_worker.run(job, output, speech, np, 0, {})
            output.seek(0)
            records = [json.loads(line) for line in output]
        self.assertEqual([r['case'] for r in records if r['type'] == 'case_error'], ['bad-audio', 'truncated'])
        self.assertEqual([r['text'] for r in records if r['type'] == 'result'], ['complete'])


class MLXAudioWorkerTests(unittest.TestCase):
    def test_cohere_language_handling_and_barriers(self):
        samples = array.array('f', [0.25, -0.25] * 800)
        np = SimpleNamespace(fromfile=Mock(return_value=samples))
        mx = SimpleNamespace(array=Mock(return_value=samples), float32='f32', clear_cache=Mock())
        model = Mock()
        model.generate.return_value = SimpleNamespace(text=' Hola world ')
        job = dict(model=dict(id='cohere2', engine='cohereTranscribe2'), repetitions=2, startSignal='/tmp/start',
                   cases=[dict(id='mixed-es', language='es', samples='input.f32', conversion_seconds=0.1)])
        waited = []
        with tempfile.TemporaryFile(mode='w+') as output:
            def wait(path):
                output.seek(0)
                records = [json.loads(line) for line in output]
                self.assertEqual(records[-1]['type'], 'prepared' if path == '/tmp/start' else 'iteration_ready')
                waited.append(path)
            with patch.object(mlx_audio_worker, 'wait_for_signal', side_effect=wait):
                mlx_audio_worker.run(job, output, model, np, mx, 0.2, {})
            output.seek(0)
            records = [json.loads(line) for line in output]
        self.assertEqual(waited, ['/tmp/start', '/tmp/start-0', '/tmp/start-1'])
        results = [r for r in records if r['type'] == 'result']
        self.assertEqual(len(results), 2)
        self.assertEqual(results[0]['requested_language'], 'es')
        self.assertEqual(results[0]['effective_language'], 'es')
        self.assertEqual(results[0]['text'], 'Hola world')

        nano_text, nano_lang = mlx_audio_worker.transcribe_samples('cohereTranscribe2Nano', model, samples, 'auto', mx)
        self.assertEqual((nano_text, nano_lang), ('Hola world', 'auto'))


class TinyASRWorkerTests(unittest.TestCase):
    def test_join_words_respects_join_flag(self):
        words = [
            {'text': 'Hello,'},
            {'text': 'world'},
            {'text': '\n\n', 'join': True},
            {'text': 'Next'},
        ]
        self.assertEqual(tinyasr_worker.join_words(words), 'Hello, world\n\n Next')

    def test_repetitions_and_barriers(self):
        samples = array.array('f', [0.25, -0.25] * 800).tobytes()
        runtime = Mock()
        runtime.transcribe.return_value = ('Hola mundo', 'es')
        with tempfile.TemporaryDirectory() as temporary:
            sample_path = Path(temporary) / 'input.f32'
            sample_path.write_bytes(samples)
            job = dict(model=dict(id='tinyasr-en-es-it-pt', engine='tinyASR'), repetitions=2,
                       startSignal='/tmp/start', vocabulary=['GitHub'],
                       cases=[dict(id='spanish-auto', language='auto', samples=str(sample_path), conversion_seconds=0.05)])
            waited = []
            with tempfile.TemporaryFile(mode='w+') as output:
                def wait(path):
                    output.seek(0)
                    records = [json.loads(line) for line in output]
                    self.assertEqual(records[-1]['type'], 'prepared' if path == '/tmp/start' else 'iteration_ready')
                    waited.append(path)
                with patch.object(tinyasr_worker, 'wait_for_signal', side_effect=wait):
                    tinyasr_worker.run(job, output, runtime, 0.1, {'backend': 'tinyasr-cpu'})
                output.seek(0)
                records = [json.loads(line) for line in output]
        self.assertEqual(waited, ['/tmp/start', '/tmp/start-0', '/tmp/start-1'])
        results = [r for r in records if r['type'] == 'result']
        self.assertEqual(len(results), 2)
        self.assertEqual(results[0]['requested_language'], 'auto')
        self.assertEqual(results[0]['effective_language'], 'es')
        self.assertEqual(results[0]['text'], 'Hola mundo')
        runtime.transcribe.assert_called_with(samples, 1600, 'auto', vocabulary=['GitHub'])


if __name__ == '__main__':
    unittest.main()
