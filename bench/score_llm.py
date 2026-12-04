import json, os, re, statistics as st, sys
import jiwer
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from textnorm import norm, fmt_tokens, FILLERS

B = os.path.dirname(os.path.abspath(__file__))
inputs = {x['id']: x for x in json.load(open(f'{B}/results/llm_inputs.json'))}
raw = json.load(open(f'{B}/results/llm_raw.json'))


def likes(t):
    return norm(t, False).split().count('like')


rows = []
for name, d in raw.items():
    ev = d['events']; s = d['summary']
    by = {e['id']: e for e in ev if e.get('id') in inputs}
    gold = [i for i in by if 'gold' in inputs[i]]
    ok = [i for i in gold if 'text' in by[i]]
    refs = [inputs[i]['gold'] for i in ok]; hyps = [by[i]['text'] for i in ok]
    w = jiwer.wer([norm(r, False) for r in refs], [norm(h, False) for h in hyps]) if ok else None
    wf = jiwer.wer([fmt_tokens(r) for r in refs], [fmt_tokens(h) for h in hyps]) if ok else None
    fill_in = sum(sum(1 for x in norm(inputs[i]['input'], False).split() if x in FILLERS) for i in ok)
    fill_out = sum(sum(1 for x in norm(by[i]['text'], False).split() if x in FILLERS) for i in ok)
    like_g = sum(likes(inputs[i]['gold']) for i in ok); like_o = sum(min(likes(by[i]['text']), likes(inputs[i]['gold'])) for i in ok)
    # off-task: output much longer than gold, or reads like an assistant reply
    off = [i for i in ok if len(norm(by[i]['text']).split()) > 1.3 * len(norm(inputs[i]['gold']).split())
           or re.match(r"\s*(sure|here('s| is)|certainly|of course|okay, here)", by[i]['text'], re.I)
           or '\n-' in by[i]['text'] or '**' in by[i]['text']]
    short_cut = [i for i in ok if len(norm(by[i]['text']).split()) < 0.75 * len(norm(inputs[i]['gold']).split())]
    lat = {k: st.mean([by[i]['secs'] for i in ok if inputs[i]['len'] == k]) if any(inputs[i]['len'] == k for i in ok) else None
           for k in ('short', 'medium', 'long')}
    real = [i for i in by if inputs[i].get('len') == 'real' and 'text' in by[i]]
    wreal = jiwer.wer([norm(inputs[i]['vc_final'], False) for i in real], [norm(by[i]['text'], False) for i in real]) if real else None
    cold = next((e for e in ev if e.get('event') == 'cold'), {})
    rows.append(dict(model=name, wer=w, wer_fmt=wf, fillers_removed=1 - fill_out / fill_in if fill_in else None,
                     like_kept=like_o / like_g if like_g else None, off_task=off, truncated=short_cut, lat=lat,
                     wer_vs_voicecursor=wreal, cold_s=cold.get('secs'), load_s=cold.get('load_secs'),
                     peak_mem_mb=s['peak_mem_mb'], cpu_avg=s['cpu_avg_pct'], gpu_avg=s['gpu_avg_pct'],
                     daemon_cpu=s.get('daemon_cpu_pct'), tok_s=st.mean([by[i]['tok_per_s'] for i in ok if by[i].get('tok_per_s')]) if any(by[i].get('tok_per_s') for i in ok) else None,
                     errors=[e['id'] for e in ev if 'error' in e]))
json.dump(rows, open(f'{B}/results/llm_scored.json', 'w'), indent=1)

f = lambda x, p=1: '-' if x is None else f'{x:.{p}f}'
print(f"{'model':16} {'WER':>5} {'WERfmt':>6} {'fill-':>5} {'like':>5} {'offtask':>7} {'trunc':>5} {'short':>5} {'med':>5} {'long':>5} {'cold':>5} {'mem MB':>7} {'CPU%':>5} {'GPU%':>5} {'tok/s':>5} {'vsVC':>5}")
for r in sorted(rows, key=lambda r: r['wer'] if r['wer'] is not None else 9):
    L = r['lat']
    print(f"{r['model']:16} {f(100*r['wer'])+'%':>5} {f(100*r['wer_fmt'])+'%':>6} {f(100*r['fillers_removed'],0)+'%':>5} {f(100*r['like_kept'],0)+'%':>5} "
          f"{len(r['off_task']):>7} {len(r['truncated']):>5} {f(L['short'],2):>5} {f(L['medium'],2):>5} {f(L['long'],2):>5} {f(r['cold_s'],1):>5} "
          f"{f(r['peak_mem_mb'],0):>7} {f(r['cpu_avg'] if r['daemon_cpu'] is None else (r['cpu_avg'] or 0)+r['daemon_cpu'],0):>5} {f(r['gpu_avg'],0):>5} {f(r['tok_s'],0):>5} {f(100*r['wer_vs_voicecursor'])+'%':>5}"
          + (f"  errors={r['errors']}" if r['errors'] else ''))
