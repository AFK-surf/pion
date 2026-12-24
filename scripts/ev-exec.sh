# first against second start of a new program
set +e; P="$PWD/out/pionc2"; W=$(mktemp -d); cd "$W"; export PION_CACHE_DIR="$W/cas"
echo 'int main(void){return 0;}' > a.c; cc a.c -o a
cp "$OLDPWD/benchmarks/pion/hello.pion" h.pion; "$P" build h.pion -o h >/dev/null 2>&1; ls -l a h
python3 - "$P" <<'PY'
import subprocess,time,shutil,os,statistics as S,sys
def run(a):
    t=time.time();subprocess.run(a,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL);return (time.time()-t)*1e3
def show(n,f,s): print('[EXEC] %-34s first %.1f ms (max %.1f)  second %.1f ms'%(n,S.median(f),max(f),S.median(s)),flush=True)
for name in ('a','h'):
    if not os.path.exists(name): continue
    f=[];s=[]
    for i in range(12): shutil.copy(name,'x%d'%i);f.append(run(['./x%d'%i]));s.append(run(['./x%d'%i]))
    show('copy of '+name,f,s)
f=[];s=[]
for i in range(12):
    open('n.c','w').write('int main(void){return %d;}'%(i%3)); subprocess.run(['cc','n.c','-o','n%d'%i,'-DN=%d'%i]);f.append(run(['./n%d'%i]));s.append(run(['./n%d'%i]))
show('cc, new program',f,s)
f=[];s=[];b=[]
for i in range(12):
    open('m.pion','w').write(open('h.pion').read()+'\nfn unused_%d() -> Int { %d }\n'%(i,i)); os.environ['PION_CACHE_DIR']=os.getcwd()+'/c%d'%i
    b.append(run([sys.argv[1],'build','m.pion','-o','p%d'%i]))
    if os.path.exists('p%d'%i): f.append(run(['./p%d'%i]));s.append(run(['./p%d'%i]))
print('[EXEC] pionc cold build median %.1f ms'%S.median(b)); 
if f: show('pionc, new program',f,s)
f=[];s=[]
for i in range(12):
    open('s%d.sh'%i,'w').write('#!/bin/sh\nexit 0\n');os.chmod('s%d.sh'%i,0o755);f.append(run(['./s%d.sh'%i]));s.append(run(['./s%d.sh'%i]))
show('new shell script',f,s)
PY
