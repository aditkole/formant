import json, sys, os, time, psutil
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import monitor
B = os.path.dirname(os.path.abspath(__file__)); PY = f'{B}/.venv/bin/python'
ASR_SOURCE = os.environ.get('ASR_SOURCE', 'apple_speechtranscriber')
# inputs: hand-written gold set + the user's real recordings as transcribed by ASR_SOURCE
gold = json.load(open(f'{B}/cleanup_gold.json'))
man = {m['id']: m for m in json.load(open(f'{B}/manifest.json'))}
asr = {e['id']: e['text'] for e in json.load(open(f'{B}/results/asr_raw.json'))[ASR_SOURCE]['events'] if e.get('id') in man and 'text' in e}
real = [dict(id=i, len='real', input=asr[i], vc_final=m['vc_final']) for i, m in man.items() if m['set'] == 'real' and i in asr]
inputs = gold + real
json.dump(inputs, open(f'{B}/results/llm_inputs.json', 'w'), indent=1)

def ollama_pids():
    return [p.pid for p in psutil.process_iter(['name']) if (p.info['name'] or '').startswith('ollama')]

MODELS = ['apple_fm', 'gemma3:270m', 'qwen3:0.6b', 'qwen3.5:0.8b', 'gemma3:1b', 'llama3.2:1b', 'qwen3:1.7b', 'qwen3.5:2b', 'qwen3.5:4b-mlx']
only = sys.argv[1:] or MODELS
out = f'{B}/results/llm_raw.json'
res = json.load(open(out)) if os.path.exists(out) else {}
for m in only:
    print('running', m, flush=True); t = time.time()
    if m == 'apple_fm':
        ev, _, s = monitor.run([f'{B}/swift/applefm', f'{B}/results/llm_inputs.json', f'{B}/prompt.txt'],
                               daemon_names=('TGOnDeviceInferenceProviderService', '/usr/libexec/aned'))
    else:
        ev, _, s = monitor.run([PY, f'{B}/llm_worker.py', m, f'{B}/results/llm_inputs.json', f'{B}/prompt.txt'], extra_pids=ollama_pids)
    res[m] = dict(events=ev, summary=s)
    json.dump(res, open(out, 'w'), indent=1)
    print(f'  done {time.time()-t:.0f}s peak {s["peak_mem_mb"]:.0f}MB errors {sum(1 for e in ev if "error" in e)}', flush=True)
