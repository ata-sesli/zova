import sys,collections
N='shape var pas budget batch target entries changes wait recon constr state commit hold ack pause popped merged bound append pop miss hit ackwait ackwork ackckpt ckpt'.split()
def load(f):
    out=[]
    for l in open(f,errors='replace'):
        if l.startswith('T,'):
            p=l.strip().split(',')[1:]; r=dict(zip(N,p))
            for k in N[2:]: r[k]=int(r[k])
            out.append(r)
    return out
def q(v,p): v=sorted(v); return v[min(len(v)-1,int(p*len(v)))] if v else 0
if __name__=='__main__':
    for f in sys.argv[1:]:
        g=collections.defaultdict(list)
        for r in load(f): g[r['var']].append(r)
        print('==',f)
        print('%-9s %5s %7s | %s'%('var','n','ent/b','mean ms: '+' '.join('%7s'%x for x in('wait','recon','bound','append','pop','state','commit','hold','ackwait','ackwork','ackckpt','pause'))))
        for v,rs in g.items():
            m=lambda k:sum(r[k] for r in rs)/len(rs)/1e6
            print('%-9s %5d %7.0f |          '%(v,len(rs),sum(r['entries'] for r in rs)/len(rs))+' '.join('%7.2f'%m(k) for k in('wait','recon','bound','append','pop','state','commit','hold','ackwait','ackwork','ackckpt','pause')))
            print('          us/entry append %.2f  hold p50 %.1f p90 %.1f p99 %.1f max %.1f  commit p50 %.1f p90 %.1f p99 %.1f max %.1f  body max %.1f'%(sum(r['append'] for r in rs)/max(1,sum(r['entries'] for r in rs))/1e3,*[q([r['hold'] for r in rs],p)/1e6 for p in(.5,.9,.99,1)],*[q([r['commit'] for r in rs],p)/1e6 for p in(.5,.9,.99,1)],max(r['hold']-r['commit'] for r in rs)/1e6))
