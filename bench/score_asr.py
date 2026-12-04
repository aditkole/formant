import json, os, statistics as st, sys
import jiwer
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from textnorm import norm

B = os.path.dirname(os.path.abspath(__file__))
man = {m['id']: m for m in json.load(open(f'{B}/manifest.json'))}
raw = json.load(open(f'{B}/results/asr_raw.json'))


def wer(pairs):
    refs = [norm(r) for r, h in pairs]; hyps = [norm(h) for r, h in pairs]
    keep = [(r, h) for r, h in zip(refs, hyps) if r]
    return jiwer.wer([r for r, _ in keep], [h for _, h in keep]) if keep else None


rows = []
for name, d in raw.items():
    ev = d['events']; s = d['summary']
    items = [e for e in ev if e.get('id') in man and 'text' in e]
    by = {e['id']: e for e in items}
    libri = [(man[i]['ref'], e['text']) for i, e in by.items() if man[i]['set'].startswith('libri')]
    real = [(man[i]['ref'], e['text']) for i, e in by.items() if man[i]['set'] == 'real']
    audio = sum(man[i]['dur'] for i in by); comp = sum(e['secs'] for e in by.values())
    lat = {}
    for k in ('10s', '30s', '60s', '120s'):
        v = [e['secs'] for i, e in by.items() if man[i]['set'] == f'libri_{k}']
        lat[k] = st.mean(v) if v else None
    load = next((e['secs'] for e in ev if e.get('event') in ('load', 'setup')), None)
    warm = next((e['secs'] for e in ev if e.get('event') == 'warmup' or e.get('id') == '__warmup'), None)
    rows.append(dict(engine=name, wer_libri=wer(libri), wer_real=wer(real), x_realtime=audio / comp if comp else None,
                     lat=lat, load_s=load, first_s=warm, peak_mem_mb=s['peak_mem_mb'], cpu_avg=s['cpu_avg_pct'],
                     gpu_avg=s['gpu_avg_pct'], n=len(by), errors=sum(1 for e in ev if 'error' in e)))
json.dump(rows, open(f'{B}/results/asr_scored.json', 'w'), indent=1)

f = lambda x, p=1: '-' if x is None else f'{x:.{p}f}'
print(f"{'engine':28} {'WER libri':>9} {'WER real':>8} {'x RT':>6} {'10s':>5} {'30s':>5} {'60s':>5} {'120s':>5} {'load':>5} {'1st':>5} {'mem MB':>7} {'CPU%':>5} {'GPU%':>5}")
for r in sorted(rows, key=lambda r: r['wer_libri'] or 9):
    L = r['lat']
    print(f"{r['engine']:28} {f(100*r['wer_libri'])+'%':>9} {f(100*r['wer_real'])+'%':>8} {f(r['x_realtime'],0):>6} "
          f"{f(L['10s'],2):>5} {f(L['30s'],2):>5} {f(L['60s'],2):>5} {f(L['120s'],2):>5} {f(r['load_s'],1):>5} {f(r['first_s'],2):>5} "
          f"{f(r['peak_mem_mb'],0):>7} {f(r['cpu_avg'],0):>5} {f(r['gpu_avg'],0):>5}" + (f"  errors={r['errors']}" if r['errors'] else ''))
