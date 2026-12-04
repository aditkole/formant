"""Ollama cleanup worker: llm_worker.py <model> <inputs.json> <prompt.txt>
Unloads every model first, so the first request measures a true cold load."""
import json, subprocess, sys, time, urllib.request

model, inputs, prompt = sys.argv[1], json.load(open(sys.argv[2])), open(sys.argv[3]).read()
URL = 'http://127.0.0.1:11434/api/'


def post(ep, body):
    req = urllib.request.Request(URL + ep, json.dumps(body).encode(), {'Content-Type': 'application/json'})
    return json.load(urllib.request.urlopen(req, timeout=600))


def emit(**d):
    print(json.dumps(d), flush=True)


for line in subprocess.run(['ollama', 'ps'], capture_output=True, text=True).stdout.splitlines()[1:]:
    if line.split():
        post('generate', {'model': line.split()[0], 'keep_alive': 0})
time.sleep(1.5)


def clean(text):
    body = {'model': model, 'stream': False, 'keep_alive': '10m',
            'messages': [{'role': 'system', 'content': prompt}, {'role': 'user', 'content': text}],
            'options': {'temperature': 0, 'seed': 1, 'num_predict': 700, 'num_ctx': 4096}}
    if model.startswith('qwen3'):
        body['think'] = False
    return post('chat', body)


s = time.time(); r = clean(inputs[0]['input']); e = time.time()
emit(event='cold', secs=e - s, load_secs=r.get('load_duration', 0) / 1e9)
for it in inputs:
    s = time.time(); r = clean(it['input']); e = time.time()
    emit(id=it['id'], secs=e - s, start=s, end=e, text=r['message']['content'].strip(),
         out_tokens=r.get('eval_count'), tok_per_s=r.get('eval_count', 0) / (r.get('eval_duration', 1) / 1e9),
         prefill_secs=r.get('prompt_eval_duration', 0) / 1e9)
