import unittest
from benchmark import character_distance, edit_counts, score, run_model, main
import itertools
import json
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
from unittest.mock import patch, Mock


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
                {'id': 'ultra', 'engine': 'parakeetUltra'},
                {'id': 'qwen', 'engine': 'qwen'},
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


if __name__ == '__main__':
    unittest.main()
