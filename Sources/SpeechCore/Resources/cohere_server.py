"""Persistent local mlx-audio server for Cohere Transcribe 2.0 models."""
import argparse
import json
import os
from pathlib import Path
import sys

MODELS = {
    'cohereTranscribe2': 'mlx-community/cohere-transcribe-2.0-8bit',
    'cohereTranscribe2Nano': 'mlx-community/cohere-transcribe-2.0-nano-8bit',
}


def _encode_tokens(tokenizer, text):
    """Returns (token_ids, token_pieces) for either HuggingFace tokenizers.Tokenizer or SentencePiece wrapper."""
    enc = tokenizer.encode(text, add_special_tokens=False)
    if hasattr(enc, 'ids'):
        ids = [int(i) for i in enc.ids]
        pieces = list(enc.tokens) if hasattr(enc, 'tokens') else [tokenizer.id_to_token(i) or '' for i in ids]
        return ids, pieces
    ids = [int(i) for i in enc]
    pieces = [tokenizer.sp.id_to_piece(i) for i in ids] if hasattr(tokenizer, 'sp') else [''] * len(ids)
    return ids, pieces


def _vocab_size(tokenizer):
    if hasattr(tokenizer, 'get_vocab_size'):
        return int(tokenizer.get_vocab_size())
    return int(tokenizer.vocab_size)


def _unk_token_id(tokenizer):
    if hasattr(tokenizer, 'unk_token_id'):
        return tokenizer.unk_token_id
    if hasattr(tokenizer, 'token_to_id'):
        return tokenizer.token_to_id('<unk>')
    return None


class VocabularyBiaser:
    """Precomputed prefix-trie logit biaser for Cohere Transcribe 2.0 (v2 & v1) decoding."""

    def __init__(self, tokenizer, mx, np, root_boost=3.5, continuation_boost=5.0):
        self._tokenizer = tokenizer
        self._mx = mx
        self._np = np
        self._root_boost = float(root_boost)
        self._continuation_boost = float(continuation_boost)
        self._terms = []
        self._children = [{}]
        self._node_boosts = [{}]
        self._bias_cache = {}
        self._dtype = None
        self._root_np = None
        self.root_bias = None
        self.is_active = False

    def set_vocabulary(self, terms):
        cleaned = []
        seen = set()
        for raw in (terms or []):
            term = str(raw).strip()
            if len(term) < 2:
                continue
            key = term.casefold()
            if key in seen:
                continue
            seen.add(key)
            cleaned.append(term)

        if cleaned == self._terms:
            return len(self._terms)

        self._terms = cleaned
        self._children = [{}]
        self._node_boosts = [{}]
        self._bias_cache = {}
        self._root_np = None
        self.root_bias = None
        self.is_active = False

        if not cleaned or self._tokenizer is None:
            return 0

        unk_id = _unk_token_id(self._tokenizer)
        vocab_size = _vocab_size(self._tokenizer)
        inserted = 0

        for term in cleaned:
            token_ids, pieces = _encode_tokens(self._tokenizer, term)
            if not token_ids:
                continue
            if any(tid < 0 or tid >= vocab_size for tid in token_ids):
                continue
            if unk_id is not None and unk_id in token_ids:
                continue

            node = 0
            for idx, (tid, piece) in enumerate(zip(token_ids, pieces)):
                if idx == 0:
                    stripped = piece.lstrip('\u2581 ')
                    boost = 1.0 if (len(stripped) <= 1 and len(token_ids) > 1) else self._root_boost
                else:
                    boost = self._continuation_boost

                boosts = self._node_boosts[node]
                if boost > boosts.get(tid, 0.0):
                    boosts[tid] = boost

                nxt = self._children[node].get(tid)
                if nxt is None:
                    nxt = len(self._children)
                    self._children[node][tid] = nxt
                    self._children.append({})
                    self._node_boosts.append({})
                node = nxt
            inserted += 1

        if inserted == 0 or not self._node_boosts[0]:
            return 0

        self._root_np = self._np.zeros((1, vocab_size), dtype=self._np.float32)
        for tid, boost in self._node_boosts[0].items():
            self._root_np[0, tid] = boost
        self._dtype = None
        self.root_bias = self._mx.array(self._root_np)
        self._bias_cache = {0: self.root_bias}
        self._mx.eval(self.root_bias)
        self.is_active = True
        return inserted

    def ensure_dtype(self, dtype):
        if self._dtype is not None and self._dtype == dtype:
            return
        self._dtype = dtype
        self.root_bias = self._mx.array(self._root_np).astype(dtype)
        self._mx.eval(self.root_bias)
        self._bias_cache = {0: self.root_bias}

    def advance(self, state, token_id):
        nxt = self._children[state].get(token_id)
        if nxt is not None and self._node_boosts[nxt]:
            return nxt
        nxt = self._children[0].get(token_id)
        if nxt is not None and self._node_boosts[nxt]:
            return nxt
        return 0

    def bias_for_node(self, node):
        cached = self._bias_cache.get(node)
        if cached is not None:
            return cached
        arr = self._root_np.copy()
        for tid, boost in self._node_boosts[node].items():
            if boost > arr[0, tid]:
                arr[0, tid] = boost
        bias = self._mx.array(arr)
        if self._dtype is not None:
            bias = bias.astype(self._dtype)
        self._mx.eval(bias)
        self._bias_cache[node] = bias
        return bias


def transcribe_with_bias(model, samples, language, biaser, mx, np, max_tokens=1024):
    if biaser is None or not biaser.is_active or not hasattr(model, 'prompt_tokens'):
        result = model.generate(
            samples,
            language=language,
            transcript_mode='verbatim',
            max_tokens=max_tokens,
            sample_rate=16000,
        )
        return result.text.strip()

    # Native Cohere Transcribe 2.0 v2 decoding loop with prefix-trie logit biasing.
    waveform = mx.array(samples, dtype=mx.float32)
    waveform = model._frontend._normalize_waveform(waveform)
    if waveform.size == 0:
        return ''

    prompt = model.prompt_tokens(language or 'auto', 'verbatim')
    budget = min(
        max_tokens,
        model.config.decoder_config.get('max_position_embeddings', 4096) - len(prompt),
    )
    chunk_size, search_size, window = 35 * model.sample_rate, 5 * model.sample_rate, 1600
    eos_id = model.config.eos_token_id
    encoder_dtype = model.model['encoder'].subsampler.layers[0].weight.dtype

    texts = []
    position = 0
    while position < len(waveform):
        end = min(position + chunk_size, len(waveform))
        if end < len(waveform):
            start = end - search_size
            candidates = range(start, end - window, window)
            end = min(
                candidates,
                key=lambda i: float(mx.mean(waveform[i : i + window] ** 2).item()),
            )
        features, lengths = model._frontend([waveform[position:end]])
        features = features.astype(encoder_dtype)
        encoded, valid, _ = model.encode(features, lengths, timestamps=False)
        memory = model.model['decoder'].proj(encoded)
        cache, ids, tokens = model.make_cache(), mx.array([prompt]), []
        state = 0
        for _ in range(budget):
            logits = model.decode(ids, memory, valid, cache)
            step_logits = logits[:, -1]
            biaser.ensure_dtype(step_logits.dtype)
            biased = step_logits + biaser.bias_for_node(state)
            next_token = mx.argmax(biased, axis=-1)
            token = int(next_token.item())
            if token == eos_id:
                break
            tokens.append(token)
            state = biaser.advance(state, token)
            ids = next_token[:, None]
        text = model._tokenizer.decode(tokens, skip_special_tokens=True).strip()
        if text:
            texts.append(text)
        position = end

    return ' '.join(texts).strip()


def emit(payload):
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + '\n')
    sys.stdout.flush()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--engine', choices=sorted(MODELS), required=True)
    args = parser.parse_args()

    os.environ.setdefault('HF_HUB_DISABLE_XET', '1')
    import mlx.core as mx
    import numpy as np
    from mlx_audio.stt.utils import load

    model = load(MODELS[args.engine])
    biaser = VocabularyBiaser(model._tokenizer, mx, np)
    emit({'type': 'ready', 'model_id': MODELS[args.engine]})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            req_type = req.get('type')
            if req_type == 'quit':
                break
            if req_type == 'set_vocabulary':
                count = biaser.set_vocabulary(req.get('terms') or [])
                emit({'type': 'vocabulary_updated', 'count': count})
                continue
            if 'vocabulary' in req:
                biaser.set_vocabulary(req.get('vocabulary') or [])
            samples_path = Path(req['samples'])
            language = req.get('language', 'auto')
            if language not in ('auto', 'en', 'es'):
                language = 'auto'
            samples = np.fromfile(samples_path, dtype='<f4')
            if not len(samples):
                emit({'text': ''})
                continue
            text = transcribe_with_bias(model, samples, language, biaser, mx, np, max_tokens=1024)
            if hasattr(mx, 'clear_cache'):
                mx.clear_cache()
            emit({'text': text})
        except Exception as error:
            emit({'error': str(error)})
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except Exception as error:
        emit({'error': str(error)})
        raise SystemExit(1)
