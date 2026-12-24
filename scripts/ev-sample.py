import subprocess,sys,time,re,signal,collections
out=open(sys.argv[1],'w'); stop=[0]
signal.signal(signal.SIGTERM,lambda *a:stop.__setitem__(0,1))
def cls(c):
    if 'sanitize' in c: return 'cc-tsan' if 'sanitize=thread' in c else 'cc-asan' if 'runtime/' in c else 'cc-qbe-san'
    if re.match(r'\S*(clang|ld|cc|dsymutil)\b',c): return 'cc-other'
    for p,n in ((r'test_rt_tsan','tsan-run'),(r'test_rt_asan','asan-run'),(r'test_simd_asan','asan-simd'),(r'test_prof','prof-run'),(r'test_rt|test_alloc|test_bytes|test_simd|test_hello|test_cli|test_single','rt-run'),
      (r'fsanitize=thread','cc-tsan'),(r'qbe-san|vendor/qbe.*fsanitize|fsanitize=address,undefined.*qbe','cc-qbe-san'),(r'fsanitize=address','cc-asan'),
      (r'pionc0 ','pionc0'),(r'pionc1 ','pionc1'),(r'pionc2 |pionc ','pionc2'),(r'/qbe ','qbe'),(r'clang|/ld |/cc |cc1','cc-other'),(r'ev-sample|^ps |^\(ps','sampler'),(r'mds|mdworker|spotlight|mdutil','spotlight'),(r'python','python'),(r'syspolicyd|XProtect|xprotect|trustd|amfid','macos-security'),(r'Runner|provisioner|hosted','runner-agent')):
        if re.search(p,c): return n
    return 'other:'+c.split()[0].split('/')[-1][:20] if c.split() else 'other'
def sec(s):
    d=0
    if '-' in s: a,s=s.split('-');d=int(a)*86400
    return d+sum(float(x)*60**i for i,x in enumerate(reversed(s.split(':'))))
last={};first=True
while not stop[0]:
    t=time.time();acc=collections.Counter()
    for l in subprocess.run(['ps','-Ao','pid=,time=,command='],capture_output=True,text=True,errors='replace').stdout.splitlines():
        a=l.split(None,2)
        if len(a)<3: continue
        try: c=sec(a[1])
        except ValueError: continue
        k=(a[0],a[2][:60]);d=c-last.get(k,c if first else 0);last[k]=c
        if d>0: acc[cls(a[2])]+=d
    first=False
    out.write('%.2f '%t+' '.join('%s=%.2f'%(k.replace(' ','_'),v) for k,v in acc.items())+'\n');out.flush()
    time.sleep(max(0,.5-(time.time()-t)))
