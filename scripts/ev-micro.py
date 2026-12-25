import resource,subprocess,os,sys,shutil,statistics as S,time
P=sys.argv[1];os.makedirs('mw',exist_ok=True);os.chdir('mw');D=os.getcwd()
open('t.c','w').write('int main(void){return 0;}\n');src=open(sys.argv[2]).read()
E=dict(os.environ,PION_CACHE_DIR=D+'/warm')
def m(name,argv,n=15,pre=None,env=None):
    c=[];w=[];rc=0
    for i in range(n):
        if pre: pre(i)
        a=[x.replace('@',str(i)) for x in argv]
        u=resource.getrusage(resource.RUSAGE_CHILDREN);t=time.time()
        rc=subprocess.run(a,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,env=env or E).returncode
        v=resource.getrusage(resource.RUSAGE_CHILDREN);w.append((time.time()-t)*1e3);c.append((v.ru_utime+v.ru_stime-u.ru_utime-u.ru_stime)*1e3)
    print('[MICRO] %-28s cpu %.2f ms wall %.2f ms rc=%s'%(name,S.median(c),S.median(w),rc),flush=True)
def new(i): open('n%d.pion'%i,'w').write(src+'\nfn unused_%d_%d() -> Int { %d }\n'%(i,os.getpid(),i))
def fresh(i): new(i);shutil.rmtree('cold%d'%i,ignore_errors=True)
m('true',['/usr/bin/true']);m('sh -c :',['/bin/sh','-c',':']);m('sed',['sed','s/a/b/','t.c']);m('grep',['grep','x','t.c']);m('rm',['rm','-f','zz']);m('cp',['cp','t.c','t2.c']);m('mktemp',['sh','-c','rm -rf "$(mktemp -d)"'])
m('python3 (PATH) -c 0',['python3','-c','0']);m('python3 -S -c 0',['python3','-S','-c','0']);m('brew python3',['/opt/homebrew/bin/python3','-c','0']);m('python3 json subprocess',['python3','-c','import json,subprocess'])
m('cc --version',['cc','--version']);m('/usr/bin/cc --version',['/usr/bin/cc','--version']);m('ld -v',['ld','-v']);m('cc -c',['cc','-c','t.c','-o','t.o']);m('cc link',['cc','t.o','-o','t']);m('cc link+c',['cc','t.c','-o','t']);m('codesign -d',['codesign','-d','t'])
m('shasum',['shasum','-a','256','t.c']);m('sha256sum',['sh','-c','command -v sha256sum && sha256sum t.c']);m('awk',['awk','{print}','t.c']);m('openssl',['openssl','version']);m('git --version',['git','--version']);m('node -e 0',['node','-e','0'],5)
m('pionc --version',[P,'--version']);m('pionc check',[P,'check','n@.pion'],pre=new);m('pionc build new',[P,'build','n@.pion','-o','o@'],pre=new);m('pionc build same',[P,'build','n@.pion','-o','o@'])
m('pionc emit-obj new',[P,'build','--emit-obj','n@.pion','-o','o@.o'],pre=new);c=[]
print(subprocess.run('which python3 cc ld git; python3 --version; sysctl -n machdep.cpu.brand_string',shell=True,capture_output=True,text=True).stdout.replace('\n',' | '),flush=True)
for i in range(12):
    fresh(i);u=resource.getrusage(resource.RUSAGE_CHILDREN);t=time.time();subprocess.run([P,'build','n%d.pion'%i,'-o','o'],env=dict(E,PION_CACHE_DIR=D+'/cold%d'%i));v=resource.getrusage(resource.RUSAGE_CHILDREN);c.append(((v.ru_utime-u.ru_utime+v.ru_stime-u.ru_stime)*1e3,(time.time()-t)*1e3))
print('[MICRO] pionc build, empty cache     cpu %.1f wall %.1f'%tuple(S.median(x) for x in zip(*c)))
