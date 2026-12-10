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
    emit({'type': 'ready', 'model_id': MODELS[args.engine]})

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
            if req.get('type') == 'quit':
                break
            samples_path = Path(req['samples'])
            language = req.get('language', 'auto')
            if language not in ('auto', 'en', 'es'):
                language = 'auto'
            samples = np.fromfile(samples_path, dtype='<f4')
            if not len(samples):
                emit({'text': ''})
                continue
            result = model.generate(
                samples,
                language=language,
                transcript_mode='verbatim',
                max_tokens=1024,
                sample_rate=16000,
            )
            if hasattr(mx, 'clear_cache'):
                mx.clear_cache()
            emit({'text': result.text.strip()})
        except Exception as error:
            emit({'error': str(error)})
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except Exception as error:
        emit({'error': str(error)})
        raise SystemExit(1)
