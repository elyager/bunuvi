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

SUPPORTED_LANGUAGES = frozenset({
    'auto', 'ar', 'de', 'el', 'en', 'es', 'fr', 'it', 'ja', 'ko', 'nl', 'pl', 'pt', 'vi', 'zh',
})


def _encode_tokens(tokenizer, text):
    enc = tokenizer.encode(text, add_special_tokens=False)
    if hasattr(enc, 'ids'):
        ids = [int(i) for i in enc.ids]
        pieces = list(enc.tokens) if hasattr(enc, 'tokens') else [tokenizer.id_to_token(i) or '' for i in ids]
        return ids, pieces
    ids = [int(i) for i in enc]
    pieces = [tokenizer.sp.id_to_piece(i) for i in ids] if hasattr(tokenizer, 'sp') else [''] * len(ids)
    return ids, pieces


class VocabularyBiaser:
    """Precomputed prefix-trie logit biaser for Cohere Transcribe 2.0 decoding."""

    def __init__(self, tokenizer, mx, np, root_boost=3.5, continuation_boost=5.0):
        self._tokenizer, self._mx, self._np = tokenizer, mx, np
        self._root_boost = float(root_boost)
        self._continuation_boost = float(continuation_boost)
        self._terms, self._children, self._node_boosts = [], [{}], [{}]
        self._bias_cache, self._dtype, self._root_np = {}, None, None
        self.root_bias = None
        self.is_active = False

    def set_vocabulary(self, terms):
        cleaned, seen = [], set()
        for raw in (terms or []):
            term = str(raw).strip()
            key = term.casefold()
            if len(term) >= 2 and key not in seen:
                seen.add(key)
                cleaned.append(term)
        if cleaned == self._terms:
            return len(self._terms)

        self._terms, self._children, self._node_boosts = cleaned, [{}], [{}]
        self._bias_cache, self._root_np, self.root_bias, self.is_active = {}, None, None, False
        if not cleaned or self._tokenizer is None:
            return 0

        tok = self._tokenizer
        unk_id = getattr(tok, 'unk_token_id', None)
        if unk_id is None and hasattr(tok, 'token_to_id'):
            unk_id = tok.token_to_id('<unk>')
        vocab_size = int(tok.get_vocab_size() if hasattr(tok, 'get_vocab_size') else tok.vocab_size)
        inserted = 0

        for term in cleaned:
            token_ids, pieces = _encode_tokens(tok, term)
            if not token_ids or any(tid < 0 or tid >= vocab_size for tid in token_ids) or (unk_id is not None and unk_id in token_ids):
                continue
            node = 0
            for idx, (tid, piece) in enumerate(zip(token_ids, pieces)):
                boost = (1.0 if (len(piece.lstrip('\u2581 ')) <= 1 and len(token_ids) > 1) else self._root_boost) if idx == 0 else self._continuation_boost
                if boost > self._node_boosts[node].get(tid, 0.0):
                    self._node_boosts[node][tid] = boost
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
        for parent in (state, 0):
            nxt = self._children[parent].get(token_id)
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
        return model.generate(
            samples, language=language, transcript_mode='verbatim', max_tokens=max_tokens, sample_rate=16000
        ).text.strip()

    waveform = model._frontend._normalize_waveform(mx.array(samples, dtype=mx.float32))
    if waveform.size == 0:
        return ''

    prompt = model.prompt_tokens(language or 'auto', 'verbatim')
    budget = min(max_tokens, model.config.decoder_config.get('max_position_embeddings', 4096) - len(prompt))
    chunk_size, search_size, window = 35 * model.sample_rate, 5 * model.sample_rate, 1600
    eos_id = model.config.eos_token_id
    encoder_dtype = model.model['encoder'].subsampler.layers[0].weight.dtype

    texts, position = [], 0
    while position < len(waveform):
        end = min(position + chunk_size, len(waveform))
        if end < len(waveform):
            end = min(
                range(end - search_size, end - window, window),
                key=lambda i: float(mx.mean(waveform[i : i + window] ** 2).item()),
            )
        features, lengths = model._frontend([waveform[position:end]])
        encoded, valid, _ = model.encode(features.astype(encoder_dtype), lengths, timestamps=False)
        memory = model.model['decoder'].proj(encoded)
        cache, ids, tokens, state = model.make_cache(), mx.array([prompt]), [], 0
        for _ in range(budget):
            step_logits = model.decode(ids, memory, valid, cache)[:, -1]
            biaser.ensure_dtype(step_logits.dtype)
            next_token = mx.argmax(step_logits + biaser.bias_for_node(state), axis=-1)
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

    separator = '' if language in ('ja', 'zh') else ' '
    return separator.join(texts).strip()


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
                emit({'type': 'vocabulary_updated', 'count': biaser.set_vocabulary(req.get('terms') or [])})
                continue
            if 'vocabulary' in req:
                biaser.set_vocabulary(req.get('vocabulary') or [])
            language = req.get('language', 'auto')
            if language not in SUPPORTED_LANGUAGES:
                language = 'auto'
            samples = np.fromfile(Path(req['samples']), dtype='<f4')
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
