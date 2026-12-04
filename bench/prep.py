import io, json, os, sqlite3, glob, sys
import numpy as np, pandas as pd, soundfile as sf
B=sys.argv[1]; A=f'{B}/audio'; os.makedirs(A,exist_ok=True)
df=pd.read_parquet(f'{B}/dl/libri/clean/validation-00000-of-00001.parquet')
clips=[]
for _,r in df.iterrows():
    a,sr=sf.read(io.BytesIO(r['audio']['bytes']),dtype='float32'); assert sr==16000
    clips.append((a,r['text'].lower()))
manifest=[]
# individual clips 4-16 s
rng=np.random.default_rng(0)
idx=[i for i,(a,_) in enumerate(clips) if 4<=len(a)/16000<=16]
for i in rng.choice(idx,15,replace=False):
    p=f'{A}/libri_single_{i:02d}.wav'; sf.write(p,clips[i][0],16000)
    manifest.append(dict(id=f'libri_single_{i:02d}',path=p,set='libri_single',dur=len(clips[i][0])/16000,ref=clips[i][1]))
# concatenated long clips
gap=np.zeros(int(0.35*16000),dtype='float32')
for target in (10,30,60,120):
    for k in range(2):
        start=(k*37+target)%len(clips); parts=[];txt=[];t=0;j=start
        while t<target:
            a,s=clips[j%len(clips)]; parts+= [a,gap]; txt.append(s); t+= len(a)/16000+0.35; j+=1
        w=np.concatenate(parts); p=f'{A}/libri_{target}s_{k}.wav'; sf.write(p,w,16000)
        manifest.append(dict(id=f'libri_{target}s_{k}',path=p,set=f'libri_{target}s',dur=len(w)/16000,ref=' '.join(txt)))
# Optional: your own past dictations (audio + transcript) from a local Voice Cursor install, read-only.
# Skipped when it isn't installed. These stay on your machine; results/ and audio/ are git-ignored.
VC=os.path.expanduser('~/Library/Application Support/VoiceCursor')
dbs=glob.glob(f'{VC}/voicecursor_user_*.sqlite')
db=sqlite3.connect('file:'+dbs[0]+'?mode=ro',uri=True) if dbs else None
for path,text,meta in (db.execute("select audio_local_path,text,metadata_json from history_entry where audio_local_path!='' and text!=''") if db else []):
    f=f'{VC}/Recordings/'+os.path.basename(path)
    if not os.path.exists(f): continue
    a,sr=sf.read(f,dtype='float32'); d=len(a)/sr
    if d<5: continue
    m=json.loads(meta or '{}'); rid='real_'+os.path.basename(f)[:8]
    p=f'{A}/{rid}.wav'; sf.write(p,a,sr)
    manifest.append(dict(id=rid,path=p,set='real',dur=d,ref=m.get('raw_transcription') or text,vc_final=text,
        vc_latency_ms=float(m['client_audio_end_to_processed_ms']) if 'client_audio_end_to_processed_ms' in m else None))
json.dump(manifest,open(f'{B}/manifest.json','w'),indent=1)
import collections
c=collections.Counter(m['set'] for m in manifest); print(c)
for m in manifest:
    if m['set']=='real': print(m['id'],round(m['dur'],1),'s','vc_latency',m['vc_latency_ms'],'| raw==final:',m['ref']==m['vc_final'])
