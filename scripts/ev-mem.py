import subprocess,sys,time,signal,re
stop=[0];signal.signal(signal.SIGTERM,lambda *a:stop.__setitem__(0,1))
pk=dict(tsan=0,n=0,one=0,all=0,swap=0,rc=0);minfree=1e9
def sh(*a): return subprocess.run(a,capture_output=True,text=True,errors='replace').stdout
k=0
while not stop[0]:
    t=time.time();tot=n=al=rc=0
    for l in sh('ps','-Ao','rss=,command=').splitlines():
        a=l.split(None,1)
        if len(a)<2: continue
        r=int(a[0])/1024;al+=r
        if 'test_rt_tsan' in a[1] and 'fsanitize' not in a[1]: tot+=r;n+=1;pk['one']=max(pk['one'],r)
        if 'ReportCrash' in a[1]: rc+=1
    pk['tsan']=max(pk['tsan'],tot);pk['n']=max(pk['n'],n);pk['all']=max(pk['all'],al);pk['rc']=max(pk['rc'],rc)
    if k%4==0:
        v=sh('vm_stat');g=lambda s:int(re.search(s+r':\s+(\d+)',v)[1]);ps=int(re.search(r'page size of (\d+)',v)[1])
        minfree=min(minfree,(g('Pages free')+g('Pages inactive')+g('Pages speculative'))*ps/1048576)
        m=re.search(r'used = ([\d.]+)M',sh('sysctl','vm.swapusage'));pk['swap']=max(pk['swap'],float(m[1]) if m else 0)
    k+=1;time.sleep(max(0,.4-(time.time()-t)))
print('[MEM]',sys.argv[1],' '.join('%s=%.0f'%x for x in pk.items()),'minavail=%.0f'%minfree,flush=True)
