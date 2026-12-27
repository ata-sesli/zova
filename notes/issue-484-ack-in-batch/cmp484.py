import os,re,sys
sys.path.insert(0,os.path.expanduser('~/.cache/zova-lane-t-scratch'))
from an484 import load,q
O=os.path.expanduser('~/.cache/zova-lane-t-scratch/g484/q484/')
C='build_ms hold_max_ms batches w_tps w_ratio w_p99_us lock_amp sched holds_100 commit_p50 lock_ms pause_ms ack_wait_ms ack_work_ms w_dropped starved'.split()
def table(f):
    H=None; R={}
    for l in open(f,errors='replace'):
        p=l.split()
        if p and p[0]=='variant' and 'build_ms' in p and H is None: H=p
        elif H and p and len(p)==len(H) and p[0] not in('spread','variant') and p[0] not in R: R[p[0]]=dict(zip(H,p))
    return R
print('%-10s %-9s %-6s '%('shape/rnd','variant','prog')+' '.join('%10s'%c[:10] for c in C))
T={}
for s in('unique','composite'):
  for n in(1,2):
    for v in('base','ackin'):
        f=f'{O}{n}-{s}-{v}.txt'
        if not os.path.exists(f): continue
        T[s,n,v]=table(f)
    for var in T.get((s,n,'base'),{}):
        for v in('base','ackin'):
            r=T[s,n,v].get(var)
            if r: print('%-10s %-9s %-6s '%(f'{s[:6]}/{n}',var,v)+' '.join('%10s'%r.get(c,'-') for c in C))
print()
for (s,n,v) in T:
    if v!='base' or (s,n,'ackin') not in T: continue
    print(s,n,'build change:',' '.join('%s %+.0f%%'%(k,100*(float(T[s,n,'ackin'][k]['build_ms'])/float(T[s,n,'base'][k]['build_ms'])-1)) for k in T[s,n,v] if k in T[s,n,'ackin']))
print()
for k in T:
    f=f'{O}{k[1]}-{k[0]}-{k[2]}.txt'
    print('==',*k); print(''.join(l for l in open(f) if re.search(r'PASS|FAIL',l)),end='')
