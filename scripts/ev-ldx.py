import subprocess,resource,time,statistics as S,os,re,sys
os.makedirs('ldw',exist_ok=True);os.chdir('ldw');R=os.environ['BASE']
sh=lambda c:subprocess.run(c,shell=True,capture_output=True,text=True)
E=dict(os.environ,PION_RT_LIB=os.path.abspath(R+'/out/libpionrt.a'),PION_CACHE_DIR=os.getcwd()+'/cas')
P=os.path.abspath(R+'/out/pionc2')
print(sh(P+' build --help | grep -i obj').stdout[:600])
r=subprocess.run([P,'build','--emit-obj','h.o',R+'/benchmarks/pion/hello.pion'],env=E,capture_output=True,text=True);print(r.returncode,r.stderr[:300],r.stdout[:200])
sdk=sh('xcrun --show-sdk-path').stdout.strip();ld=sh('xcrun -f ld').stdout.strip();cl=sh('ls -d $(dirname %s)/../lib/clang/*/lib/darwin/libclang_rt.osx.a'%ld).stdout.split()[0]
print(sh(ld+' -v 2>&1 | head -2').stdout,sdk,cl)
tbd=sdk+'/usr/lib/libSystem.tbd';print(sh('ls -laL %s; head -c 700 %s; grep -c "^--- " %s'%(tbd,tbd,tbd)).stdout)
def m(name,extra,sys_,n=15,env=None,pre=[]):
    c=[];w=[]
    a=pre+[ld,'-arch','arm64','-platform_version','macos','15.0','15.0','-syslibroot',sdk,'-dead_strip','-o','out','-reproducible']+extra+['h.o',E['PION_RT_LIB']]+sys_
    for i in range(n):
        u=resource.getrusage(resource.RUSAGE_CHILDREN);t=time.time();r=subprocess.run(a,capture_output=True,text=True,env=env);v=resource.getrusage(resource.RUSAGE_CHILDREN)
        w.append((time.time()-t)*1e3);c.append((v.ru_utime+v.ru_stime-u.ru_utime-u.ru_stime)*1e3)
    h=sh('shasum out | cut -c1-12; ./out | head -c 40').stdout.replace('\n',' ')
    print('%-26s cpu %.1f wall %.1f rc=%d %s %s'%(name,S.median(c),S.median(w),r.returncode,h,r.stderr[:160].replace('\n',' ')),flush=True)
# arm64-macos-only text stub, everything libSystem re-exports attributed to libSystem itself
t=open(tbd).read()
base=[('-lSystem',['-lSystem',cl])]
for k in range(2):
    m('base',[],['-lSystem',cl]);m('no clang_rt',[],['-lSystem']);m('no libSystem',['-undefined','dynamic_lookup'],[])
    m('no adhoc sign',['-no_adhoc_codesign'],['-lSystem',cl]);m('no uuid',['-no_uuid'],['-lSystem',cl]);m('threads env',[],['-lSystem',cl],env=dict(os.environ,LD_THREADS='1'))
    m('classic',['-ld_classic'],['-lSystem',cl]);m('no dedup',['-no_deduplicate'],['-lSystem',cl]);m('-v only',['-v'],['-lSystem',cl])
    if t[:3]=='---':
        docs=t.split('\n--- ');K={}
        for d in docs:
            a=d.find('\nexports:')
            if a<0: continue
            for b in re.split(r'\n  - targets:',d[a:])[1:]:
                if 'arm64' not in b.split(']')[0] or '-macos' not in b.split(']')[0]: continue
                for kind,body in re.findall(r'\n    ([a-z-]+): +\[(.*?)\]',b,re.S): K.setdefault(kind,set()).update(x.strip().strip("'") for x in body.replace('\n',' ').split(',') if x.strip())
        print({k4:len(v4) for k4,v4 in K.items()},len([x for x in K.get('symbols',()) if '$ld$' in x]))
        def wr(p,f):
            o="--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos ]\ninstall-name: '/usr/lib/libSystem.B.dylib'\ncurrent-version: 1359.40.3\nexports:\n  - targets: [ arm64-macos ]\n"
            for k4,v4 in K.items():
                q=sorted(x for x in v4 if f(x))
                if q: o+='    %s: [ %s ]\n'%(k4,', '.join("'%s'"%x for x in q))
            open(p,'w').write(o+'...\n')
        wr('libS.tbd',lambda x:True);m('flat tbd',[],['libS.tbd',cl])
        nm=set(x for x in sh('nm -u h.o %s | sort -u'%E['PION_RT_LIB']).stdout.split() if x.startswith('_'))|{'dyld_stub_binder'}
        wr('libT.tbd',lambda x:x in nm);print(os.path.getsize('libS.tbd'),os.path.getsize('libT.tbd'));m('tiny tbd',[],['libT.tbd',cl]);m('tiny, no clang_rt',[],['libT.tbd'])
    if t[0]=='{':
        import json
        j=json.loads(t);L=[j['main_library']]+j.get('libraries',[]);syms=set();kinds={}
        for l in L:
            for e in l.get('exported_symbols',[]):
                if any('arm64' in x and 'macos' in x for x in e.get('targets',['arm64-macos'])):
                    for sec in('data','text'):
                        for k2,v2 in e.get(sec,{}).items(): kinds.setdefault((sec,k2),set()).update(v2)
        o={'main_library':{**{k3:v3 for k3,v3 in j['main_library'].items() if k3 not in('reexported_libraries','exported_symbols','target_info')},'target_info':[{'target':'arm64-macos','min_deployment':'11'}],'exported_symbols':[{sec:{k2:sorted(v2) for (s2,k2),v2 in kinds.items() if s2==sec} for sec in ('data','text') if any(s==sec for s,_ in kinds)}]},'tapi_tbd_version':5}
        json.dump(o,open('libS.tbd','w'));print('flat',os.path.getsize('libS.tbd'),{k4:len(v4) for k4,v4 in kinds.items()})
        m('flat tbd',[],['libS.tbd',cl])
        nm=set(x for x in sh('nm -u h.o %s | sort -u'%E['PION_RT_LIB']).stdout.split() if x.startswith('_'))
        for s3 in o['main_library']['exported_symbols']:
            for sec in s3:
                for k5 in s3[sec]: s3[sec][k5]=[x for x in s3[sec][k5] if x in nm]
        json.dump(o,open('libT.tbd','w'));print('tiny',os.path.getsize('libT.tbd'));m('tiny tbd',[],['libT.tbd',cl])
print(sh('which ld64.lld lld; sysctl -n hw.ncpu').stdout)
