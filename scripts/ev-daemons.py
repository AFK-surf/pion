# CPU seconds per program between start and SIGTERM (system services too), 2 Hz
import subprocess,sys,time,signal,collections
stop=[0];signal.signal(signal.SIGTERM,lambda *a:stop.__setitem__(0,1))
def sec(s):
    d=0
    if '-' in s: a,s=s.split('-');d=int(a)*86400
    return d+sum(float(x)*60**i for i,x in enumerate(reversed(s.split(':'))))
last={};acc=collections.Counter();first=True;T=time.time()
while not stop[0]:
    for l in subprocess.run(['sudo','-n','ps','-Ao','pid=,time=,comm='],capture_output=True,text=True,errors='replace').stdout.splitlines():
        a=l.split(None,2)
        if len(a)<3: continue
        c=sec(a[1]);k=(a[0],a[2]);d=c-last.get(k,c if first else 0);last[k]=c
        if d>0: acc[a[2].split('/')[-1][:28]]+=d
    first=False;time.sleep(.5)
print('[DAEMON]',sys.argv[1],'%.1fs'%(time.time()-T),' '.join('%s=%.1f'%(k.replace(' ','_'),v) for k,v in acc.most_common(22)),flush=True)
