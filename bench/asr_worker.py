"""ASR worker: asr_worker.py <engine> <hf_repo> <paths.tsv>
Prints JSON lines: load event, warmup event, then one line per file."""
import json, sys, time
import numpy as np, soundfile as sf
import mlx.core as mx

engine, repo, paths = sys.argv[1], sys.argv[2], sys.argv[3]
items = [l.split('\t') for l in open(paths).read().splitlines() if l]


def emit(**d):
    print(json.dumps(d), flush=True)


def load_audio(p):
    a, sr = sf.read(p, dtype='float32')
    assert sr == 16000, sr
    return a if a.ndim == 1 else a.mean(1)


import os
COND = os.environ.get('WHISPER_COND', '1') == '1'
CHUNK = float(os.environ.get('PARAKEET_CHUNK', '0'))
t = time.time()
if engine == 'whisper':
    import mlx_whisper
    from mlx_whisper.transcribe import ModelHolder
    ModelHolder.get_model(repo, mx.float16)

    def transcribe(a):
        return mlx_whisper.transcribe(a, path_or_hf_repo=repo, language='en', verbose=None,
                                      condition_on_previous_text=COND)['text'].strip()
elif engine == 'parakeet':
    from parakeet_mlx import from_pretrained
    from parakeet_mlx.audio import get_logmel
    model = from_pretrained(repo)

    import parakeet_mlx.parakeet as _pp

    def transcribe(a):
        if CHUNK:
            _pp.load_audio = lambda *_a, **_k: mx.array(a)  # hand the array to the chunked path
            return model.transcribe('in-memory', chunk_duration=CHUNK, overlap_duration=8.0).text.strip()
        mel = get_logmel(mx.array(a), model.preprocessor_config)
        return model.generate(mel)[0].text.strip()
else:
    raise SystemExit('unknown engine')
mx.eval(mx.zeros(1))
if os.environ.get('MLX_CACHE_MB'): mx.set_cache_limit(int(os.environ['MLX_CACHE_MB']) * 2**20)
emit(event='load', secs=time.time() - t)

# first inference (includes kernel compilation / graph warmup)
w = load_audio(items[0][1])[:16000 * 3]
s = time.time(); transcribe(w); e = time.time()
emit(event='warmup', secs=e - s)

for rid, path in items:
    a = load_audio(path)
    s = time.time()
    text = transcribe(a)
    e = time.time()
    emit(id=rid, secs=e - s, text=text, start=s, end=e, audio_secs=len(a) / 16000)
emit(event='peak_mlx_mb', mb=mx.get_peak_memory() / 2**20)
