import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

spec = importlib.util.spec_from_file_location(
    'cohere_server', Path(__file__).resolve().parents[1] / 'Sources/SpeechCore/Resources/cohere_server.py'
)
cohere_server = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cohere_server)


class FakeArray:
    """Minimal numpy/mlx-compatible 1D/2D array fake for pure-Python unit tests."""

    def __init__(self, data, dtype='float32'):
        self.data = [list(row) for row in data] if (data and isinstance(data[0], list)) else list(data)
        self.dtype = dtype

    @property
    def size(self):
        if self.data and isinstance(self.data[0], list):
            return sum(len(row) for row in self.data)
        return len(self.data)

    def __len__(self):
        return len(self.data)

    def copy(self):
        return FakeArray(self.data, dtype=self.dtype)

    def astype(self, dtype):
        return FakeArray(self.data, dtype=dtype)

    def __getitem__(self, key):
        if isinstance(key, tuple):
            r, c = key
            if c is None:
                return FakeArray([[x] for x in self.data[r]], dtype=self.dtype)
            if isinstance(c, slice):
                return FakeArray(self.data[r][c], dtype=self.dtype)
            if isinstance(r, slice):
                return FakeArray([[row[c]] for row in self.data[r]], dtype=self.dtype)
            return self.data[r][c]
        if isinstance(key, slice):
            return FakeArray(self.data[key], dtype=self.dtype)
        return self.data[key]

    def __setitem__(self, key, value):
        r, c = key
        self.data[r][c] = value

    def __add__(self, other):
        if isinstance(self.data[0], list):
            return FakeArray(
                [[a + b for a, b in zip(r1, r2)] for r1, r2 in zip(self.data, other.data)],
                dtype=self.dtype,
            )
        return FakeArray([a + b for a, b in zip(self.data, other.data)], dtype=self.dtype)

    def __pow__(self, power):
        return FakeArray([x ** power for x in self.data], dtype=self.dtype)

    def item(self):
        if isinstance(self.data[0], list):
            return self.data[0][0]
        return self.data[0]


class FakeNP:
    float32 = 'float32'

    @staticmethod
    def zeros(shape, dtype='float32'):
        rows, cols = shape
        return FakeArray([[0.0] * cols for _ in range(rows)], dtype=dtype)


class FakeMX:
    float32 = 'float32'

    @staticmethod
    def array(obj, dtype=None):
        if isinstance(obj, FakeArray):
            return FakeArray(obj.data, dtype=dtype or obj.dtype)
        return FakeArray(obj, dtype=dtype or 'float32')

    @staticmethod
    def eval(*args):
        return None

    @staticmethod
    def mean(arr):
        val = sum(arr.data) / max(1, len(arr.data))
        return FakeArray([val], dtype=arr.dtype)

    @staticmethod
    def argmax(arr, axis=-1):
        row = arr.data[0]
        best_idx = max(range(len(row)), key=lambda i: row[i])
        return FakeArray([best_idx], dtype='int32')


class FakeTokenizer:
    def __init__(self, mapping, vocab_size=16, unk_id=0):
        self._mapping = mapping
        self._vocab_size = vocab_size
        self.unk_token_id = unk_id
        self._id_to_piece = {}
        for _, (ids, pieces) in mapping.items():
            for tid, piece in zip(ids, pieces):
                self._id_to_piece[tid] = piece

    def get_vocab_size(self):
        return self._vocab_size

    def encode(self, text, add_special_tokens=False):
        ids, pieces = self._mapping.get(text, ([], []))
        return SimpleNamespace(ids=ids, tokens=pieces)

    def decode(self, tokens, skip_special_tokens=True):
        return ''.join(self._id_to_piece.get(t, '') for t in tokens).replace('\u2581', ' ').strip()


class VocabularyBiaserTests(unittest.TestCase):
    def test_dedupes_filters_short_unk_and_oob_and_applies_tiered_boosts(self):
        tok = FakeTokenizer({
            'Bunuvi': ([2, 3], ['\u2581Bu', 'nuvi']),
            'XCode': ([4, 5], ['\u2581X', 'Code']),  # single-char first piece -> reduced root boost (1.0)
            'BadUnk': ([0, 6], ['<unk>', 'ok']),
            'OutOfBounds': ([99], ['oob']),
            'SingleTok': ([7], ['\u2581Y']),  # single-token term -> full root boost (3.5)
        })
        biaser = cohere_server.VocabularyBiaser(tok, FakeMX, FakeNP, root_boost=3.5, continuation_boost=5.0)

        inserted = biaser.set_vocabulary(['a', '  ', 'Bunuvi', 'bunuvi', 'XCode', 'BadUnk', 'OutOfBounds', 'SingleTok'])
        self.assertEqual(inserted, 3)
        self.assertTrue(biaser.is_active)

        # Calling with identical cleaned terms is a no-op returning existing count.
        self.assertEqual(biaser.set_vocabulary(['Bunuvi', 'XCode', 'SingleTok']), 3)

        root = biaser.bias_for_node(0)
        self.assertEqual(root[0, 2], 3.5)  # multi-char root piece
        self.assertEqual(root[0, 4], 1.0)  # single-char prefix of multi-token word
        self.assertEqual(root[0, 7], 3.5)  # single-token word gets full root boost
        self.assertEqual(root[0, 3], 0.0)  # continuation not boosted at root

        # Advance into "Bunuvi" prefix -> continuation token 3 gets 5.0 while root boosts remain.
        state = biaser.advance(0, 2)
        self.assertNotEqual(state, 0)
        node_bias = biaser.bias_for_node(state)
        self.assertEqual(node_bias[0, 3], 5.0)
        self.assertEqual(node_bias[0, 2], 3.5)

        # Completing "Bunuvi" (token 3 has no children) resets to root state 0.
        self.assertEqual(biaser.advance(state, 3), 0)

        # Mid-trie token that starts another term falls back to root child.
        state_x = biaser.advance(state, 4)
        self.assertNotEqual(state_x, 0)
        self.assertEqual(biaser.bias_for_node(state_x)[0, 5], 5.0)

    def test_ensure_dtype_invalidates_cache_and_empty_vocabulary_deactivates(self):
        tok = FakeTokenizer({'Bunuvi': ([2, 3], ['\u2581Bu', 'nuvi'])})
        biaser = cohere_server.VocabularyBiaser(tok, FakeMX, FakeNP)
        biaser.set_vocabulary(['Bunuvi'])

        state = biaser.advance(0, 2)
        self.assertEqual(biaser.bias_for_node(state).dtype, 'float32')

        biaser.ensure_dtype('float16')
        self.assertEqual(biaser.root_bias.dtype, 'float16')
        self.assertEqual(biaser.bias_for_node(state).dtype, 'float16')

        self.assertEqual(biaser.set_vocabulary([]), 0)
        self.assertFalse(biaser.is_active)


class TranscribeWithBiasTests(unittest.TestCase):
    def test_inactive_biaser_falls_back_to_model_generate(self):
        model = Mock()
        model.generate.return_value = SimpleNamespace(text='  plain output  ')
        tok = FakeTokenizer({})
        biaser = cohere_server.VocabularyBiaser(tok, FakeMX, FakeNP)

        text = cohere_server.transcribe_with_bias(model, [0.1, 0.2], 'es', biaser, FakeMX, FakeNP, max_tokens=256)
        self.assertEqual(text, 'plain output')
        model.generate.assert_called_once_with(
            [0.1, 0.2], language='es', transcript_mode='verbatim', max_tokens=256, sample_rate=16000
        )

    def test_active_biaser_steers_greedy_decoding_and_stops_at_eos(self):
        eos_id = 1
        tok = FakeTokenizer({
            'Bunuvi': ([2, 3], ['\u2581Bu', 'nuvi']),
            'Bonovi': ([4, 5], ['\u2581Bo', 'novi']),
        })
        biaser = cohere_server.VocabularyBiaser(tok, FakeMX, FakeNP, root_boost=3.5, continuation_boost=5.0)
        biaser.set_vocabulary(['Bunuvi'])

        # Without bias, model prefers token 4 then 5 (Bonovi); with bias, 2 (+3.5) and 3 (+5.0) win, then EOS (1).
        step_logits = [
            FakeArray([[0.0, 0.0, 1.0, 0.0, 3.0, 0.0] + [0.0] * 10], dtype='float16'),
            FakeArray([[0.0, 0.0, 0.0, 1.0, 0.0, 4.0] + [0.0] * 10], dtype='float16'),
            FakeArray([[0.0, 10.0] + [0.0] * 14], dtype='float16'),
        ]
        decode_calls = {'i': 0}

        class FakeFrontend:
            def _normalize_waveform(self, w):
                return w

            def __call__(self, xs):
                return xs[0], [len(xs[0])]

        class FakeLogits3D:
            def __init__(self, arr):
                self._arr = arr

            def __getitem__(self, _key):
                return self._arr

        class FakeModel:
            sample_rate = 16000
            config = SimpleNamespace(decoder_config={'max_position_embeddings': 64}, eos_token_id=eos_id)
            _tokenizer = tok

            def __init__(self):
                self._frontend = FakeFrontend()
                self.model = {
                    'encoder': SimpleNamespace(subsampler=SimpleNamespace(layers=[SimpleNamespace(weight=SimpleNamespace(dtype='float16'))])),
                    'decoder': SimpleNamespace(proj=lambda x: x),
                }

            def prompt_tokens(self, language, mode):
                return [10, 11]

            def encode(self, features, lengths, timestamps=False):
                return features, lengths, None

            def make_cache(self):
                return {}

            def decode(self, ids, memory, valid, cache):
                idx = decode_calls['i']
                decode_calls['i'] += 1
                return FakeLogits3D(step_logits[idx])

        text = cohere_server.transcribe_with_bias(FakeModel(), [0.1, 0.2], 'auto', biaser, FakeMX, FakeNP)
        self.assertEqual(text, 'Bunuvi')
        self.assertEqual(decode_calls['i'], 3)

    def test_supported_languages_include_all_14_cohere_languages_and_auto(self):
        expected = {'auto', 'ar', 'de', 'el', 'en', 'es', 'fr', 'it', 'ja', 'ko', 'nl', 'pl', 'pt', 'vi', 'zh'}
        self.assertEqual(cohere_server.SUPPORTED_LANGUAGES, expected)


if __name__ == '__main__':
    unittest.main()
