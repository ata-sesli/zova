import sys; sys.path.insert(0,'~/.cache/zova-lane-t-scratch')
from an484 import load,q
for f in ('unique-after.txt','composite-after.txt'):
    rs=load(f)
    for grp in('online0','paced'):
        g=[r for r in rs if r['var'].startswith(grp)]
        for name,s in(('run-only',[r for r in g if not r['merged']]),('merged',[r for r in g if r['merged']])):
            if s: e=sum(r['entries'] for r in s); print(f[:9],grp,name,len(s),'entries/b %.0f popped/b %.1f append us/entry %.2f body ms %.1f miss/b %.1f hit/b %.0f'%(e/len(s),sum(r['popped'] for r in s)/len(s),sum(r['append'] for r in s)/e/1e3,sum(r['hold']-r['commit'] for r in s)/len(s)/1e6,sum(r['miss'] for r in s)/len(s),sum(r['hit'] for r in s)/len(s)))
    # estimator: ratio of the hold to the one aimed at
    for grp in('paced25','paced50','paced75'):
        g=[r for r in rs if r['var']==grp]; est=[]; body=[]
        for a,b in zip(g,g[1:]):
            exp=a['hold']*b['target']/max(1,a['target']); est.append(b['hold']/exp); body.append((b['hold']-b['commit'])/max(1,exp-a['commit']))
        print(f[:9],grp,'hold/estimate p50 %.2f p90 %.2f p99 %.2f'%(q(est,.5),q(est,.9),q(est,.99)),'over 40 ms:',sum(r['hold']>40e6 for r in g),'of which body>30:',sum(r['hold']>40e6 and r['hold']-r['commit']>30e6 for r in g),'n',len(g))
        cyc=[r['wait']+r['hold']+r['ack']+r['pause'] for r in g]; T=sum(cyc)
        print('    share of cycle: '+' '.join('%s %.0f%%'%(k,100*sum(r[k] for r in g)/T) for k in('wait','hold','ackwait','ackwork','ackckpt','pause')),'cycle %.1f ms'%(T/len(g)/1e6))
    # cancel: stall vs idle time before
    for grp in('cancel0','cancel50'):
        g=[r for r in rs if r['var']==grp]
        n=[(a['hold'],b['commit']) for a,b in zip(g,g[1:])]
        lo=[c for h,c in n if h<50e6]; hi=[c for h,c in n if h>=50e6]
        print(f[:9],grp,'batches',len(g),'pause<50ms: stalls',sum(c>30e6 for c in lo),'of',len(lo),'| pause>=50ms: stalls',sum(c>30e6 for c in hi),'of',len(hi),'pause field sum',sum(r['pause'] for r in g)/1e6, 'hold sum %.0f commit sum %.0f'%(sum(r['hold'] for r in g)/1e6,sum(r['commit'] for r in g)/1e6),'waits>1ms',sum(r['wait']>1e6 for r in g))
