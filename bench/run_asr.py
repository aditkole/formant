import json, sys, os, time
sys.path.insert(0, os.path.dirname(__file__))
import monitor
B = os.path.dirname(os.path.abspath(__file__)); PY = f'{B}/.venv/bin/python'
open(f'{B}/paths_apple.tsv','w').write(f"__warmup\t{B}/audio/warm3s.wav\n" + open(f'{B}/paths_all.tsv').read())
ENGINES = {
 'apple_speechtranscriber': [f'{B}/swift/appleasr','speech',f'{B}/paths_apple.tsv'],
 'apple_dictationtranscriber': [f'{B}/swift/appleasr','dictation',f'{B}/paths_apple.tsv'],
 'parakeet_tdt_0.6b_v2': [PY,f'{B}/asr_worker.py','parakeet','mlx-community/parakeet-tdt-0.6b-v2',f'{B}/paths_all.tsv'],
 'parakeet_tdt_0.6b_v3': [PY,f'{B}/asr_worker.py','parakeet','mlx-community/parakeet-tdt-0.6b-v3',f'{B}/paths_all.tsv'],
 'whisper_tiny': [PY,f'{B}/asr_worker.py','whisper','mlx-community/whisper-tiny',f'{B}/paths_all.tsv'],
 'whisper_base': [PY,f'{B}/asr_worker.py','whisper','mlx-community/whisper-base-mlx',f'{B}/paths_all.tsv'],
 'whisper_small': [PY,f'{B}/asr_worker.py','whisper','mlx-community/whisper-small-mlx',f'{B}/paths_all.tsv'],
 'whisper_medium': [PY,f'{B}/asr_worker.py','whisper','mlx-community/whisper-medium-mlx',f'{B}/paths_all.tsv'],
 'distil_whisper_large_v3': [PY,f'{B}/asr_worker.py','whisper','mlx-community/distil-whisper-large-v3',f'{B}/paths_all.tsv'],
 'whisper_large_v3_turbo': [PY,f'{B}/asr_worker.py','whisper','mlx-community/whisper-large-v3-turbo',f'{B}/paths_all.tsv'],
 'whisper_large_v3': [PY,f'{B}/asr_worker.py','whisper','mlx-community/whisper-large-v3-mlx',f'{B}/paths_all.tsv'],
}
import copy
for k in ['whisper_large_v3_turbo','whisper_large_v3','whisper_medium','distil_whisper_large_v3','whisper_small']:
    ENGINES[k+'_nocond'] = (['env','WHISPER_COND=0'] + ENGINES[k])
for k in ['parakeet_tdt_0.6b_v2','parakeet_tdt_0.6b_v3']:
    ENGINES[k+'_chunk40s'] = (['env','PARAKEET_CHUNK=40'] + ENGINES[k])
only = sys.argv[1:] or list(ENGINES)
out = f'{B}/results/asr_raw.json'
res = json.load(open(out)) if os.path.exists(out) else {}
for name in only:
    print('running', name, flush=True); t = time.time()
    ev, _, summ = monitor.run(ENGINES[name])
    res[name] = dict(events=ev, summary=summ)
    json.dump(res, open(out, 'w'), indent=1)
    errs = [e for e in ev if 'error' in e]
    print(f'  done {time.time()-t:.0f}s  peak {summ["peak_mem_mb"]:.0f}MB  items {sum(1 for e in ev if "id" in e)} errors {len(errs)}', flush=True)
