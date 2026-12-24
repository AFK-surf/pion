set +e
P="$PWD/out"; T=$(mktemp -d); cd "$T"
b() { n=$1; shift; python3 - "$n" "$@" <<'PY'
import sys,subprocess,resource,time
n=int(sys.argv[1]);a=sys.argv[2:]
r0=resource.getrusage(resource.RUSAGE_CHILDREN);t=time.time()
for _ in range(n): subprocess.run(a,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
r=resource.getrusage(resource.RUSAGE_CHILDREN)
print("[MICRO] %.2f ms cpu %.2f ms wall  %s"%((r.ru_utime+r.ru_stime-r0.ru_utime-r0.ru_stime)/n*1e3,(time.time()-t)/n*1e3," ".join(a)[:110]))
PY
}
printf 'int main(void){return 0;}\n' > a.c; cc -c a.c -o a.o
b 100 true; b 100 cc --version; b 100 ld.lld --version
b 60 cc a.o -o a1; b 60 cc -fuse-ld=lld a.o -o a2; b 60 cc -fuse-ld=lld -fno-lto -fno-use-linker-plugin a.o -o a3
R="$P/libpionrt.a"; mkdir hp; printf '[package]\nname = "hp"\nversion = "0.1.0"\n' > hp/pion.toml; mkdir hp/src; printf 'fn main(w : World) -> Unit {\n  println(w, "hi")\n}\n' > hp/src/main.pion
export PION_QBE="$P/qbe" PION_RT_LIB="$R" PION_CACHE_DIR="$T/cas"
"$P/pionc_linux" build hp -o hp/x; "$P/pionc_linux" build --help | head -5
b 60 "$P/pionc_linux" check hp; b 60 "$P/pionc_linux" build hp -o hp/x; b 60 "$P/pionc_linux" --version
b 20 sh -c 'rm -rf cas2; PION_CACHE_DIR=$PWD/cas2 exec "$0" check hp' "$P/pionc_linux"
b 20 sh -c 'rm -rf cas2; PION_CACHE_DIR=$PWD/cas2 exec "$0" build hp -o hp/y' "$P/pionc_linux"
b 20 sh -c 'rm -rf cas2; PION_NO_FAST_LD=1 PION_CACHE_DIR=$PWD/cas2 exec "$0" build hp -o hp/y' "$P/pionc_linux"
ldd "$(readlink -f "$(command -v ld.lld)")" | grep -i llvm
cat > s.c <<'C'
#define _GNU_SOURCE
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>
static double now(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1e3+t.tv_nsec/1e6;}
int main(int c,char**v){static const char tag[]="\nPION-QBE-SRC-ID:";size_t tl=sizeof tag-1;FILE*f=fopen(v[1],"rb");char*b=malloc(1<<26);size_t n=fread(b,1,1<<26,f);volatile int k=0;
double t=now();for(int r=0;r<200;r++)for(size_t i=0;i+tl+65<=n;i++){if(b[i]!='\n'||memcmp(b+i,tag,tl))continue;k++;}double a=now()-t;
int k1=k;t=now();for(int r=0;r<200;r++){char*p=b,*e=b+n;while((p=memmem(p,e-p,tag,tl))){k++;p++;}}printf("[MICRO] qbe %zu bytes: loop %.3f ms, memmem %.3f ms (%d %d)\n",n,a/200,(now()-t)/200,k1,k-k1);}
C
cc -Os s.c -o s && ./s "$P/qbe"
rm -rf "$T"
