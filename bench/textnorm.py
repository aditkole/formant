import re
from num2words import num2words
FILLERS = {'um','uh','er','hmm','mm','umm','uhh','ah'}
def _num(m):
    s = m.group(0).replace(',', '')
    try:
        if s.endswith('%'): return num2words(float(s[:-1])) + ' percent'
        return num2words(int(s)) if '.' not in s else num2words(float(s))
    except Exception: return s
def norm(t, drop_fillers=True):
    t = t.lower().replace('’', "'").replace('-', ' ').replace('—', ' ')
    t = re.sub(r'\d[\d,]*(\.\d+)?%?', _num, t)
    t = t.replace('-', ' ')
    t = re.sub(r"[^a-z' ]", ' ', t)
    w = [x.strip("'") for x in t.split()]
    return ' '.join(x for x in w if x and not (drop_fillers and x in FILLERS))
def fmt_tokens(t):
    """Case- and punctuation-sensitive tokens: words keep case, punctuation is its own token."""
    return ' '.join(re.findall(r"[A-Za-z0-9']+|[.,?!;:]", t.replace('’', "'")))
