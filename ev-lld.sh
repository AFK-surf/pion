set +e; ulimit -c 0
E="$RUNNER_TEMP/ev"; mkdir -p "$E"; ORIG="$PATH"; W="$RUNNER_TEMP/v"; mkdir -p $W/rust $W/mold $W/base
sudo apt-get install -y -qq mold > /dev/null 2>&1; M=$(command -v mold)
RL=$(find / -name rust-lld -type f 2>/dev/null | head -1); echo "[EV] rust-lld=$RL mold=$M rustc=$(rustc --version 2>/dev/null)"
[ -n "$RL" ] && { ldd "$RL"; ls -la "$RL"; ln -sf "$RL" $W/rust/ld.lld; "$W/rust/ld.lld" --version; }
sudo rm -f /usr/bin/ld.mold; [ -n "$M" ] && { cp "$M" $W/mold/ld.mold; sudo mv "$M" /usr/bin/zz-mold; "$W/mold/ld.mold" --version; }
b() { python3 - "$@" <<'PY'
import sys,subprocess,resource
a=sys.argv[1:];n=60;g=lambda:(lambda r:r.ru_utime+r.ru_stime)(resource.getrusage(resource.RUSAGE_CHILDREN))
x=g();rc=0
for _ in range(n): rc|=subprocess.run(a,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL).returncode
print("[MICRO] %.2f ms cpu rc=%d %s"%((g()-x)/n*1e3,rc," ".join(a)[:120]))
PY
}
cd $W; echo 'int main(void){return 0;}' > a.c; cc -c a.c -o a.o
b ld.lld --version; b $W/rust/ld.lld --version; b $W/mold/ld.mold --version
b cc a.o -o a1; b cc -fuse-ld=lld a.o -o a1
PATH="$W/rust:$ORIG" b cc -fuse-ld=lld a.o -o a1; PATH="$W/mold:$ORIG" b cc -fuse-ld=mold a.o -o a1
cd "$GITHUB_WORKSPACE"
P="$PWD/out"; mkdir -p $W/hp/src; printf '[package]\nname = "hp"\nversion = "0.1.0"\n' > $W/hp/pion.toml; cp benchmarks/pion/hello.pion $W/hp/src/main.pion
export PION_QBE="$P/qbe" PION_RT_LIB="$P/libpionrt.a"
(cd $W; PION_CACHE_DIR=$W/c "$P/pionc_linux" build benchhello 2>/dev/null; PION_CACHE_DIR=$W/c "$P/pionc_linux" build "$GITHUB_WORKSPACE/benchmarks/pion/hello.pion" -o $W/h; echo "[EV] build rc=$?"; ls -la $W/h)
H="$GITHUB_WORKSPACE/benchmarks/pion/hello.pion"
PION_CACHE_DIR=$W/c b "$P/pionc_linux" build "$H" -o $W/h
PION_CACHE_DIR=$W/c b "$P/pionc_linux" check "$H"
b sh -c 'rm -rf '$W'/c2; PION_CACHE_DIR='$W'/c2 exec "$0" build "$1" -o '$W'/h' "$P/pionc_linux" "$H"
unset PION_QBE PION_RT_LIB
V="base"; "$W/rust/ld.lld" --version >/dev/null 2>&1 && V="base rust"; "$W/mold/ld.mold" --version > /dev/null 2>&1 && V="$V mold"
R=$(echo $V | awk '{for(i=NF;i;i--)printf $i" "}')
k=0
for v in $V $R; do k=$((k+1)); cd "$GITHUB_WORKSPACE"
  PATH="$W/$v:$ORIG" sh scripts/test-linux.sh --e2e-only > "$E/$k-$v.log" 2>&1; echo "[EV] $k $v rc=$? $(grep 'run-e2e-parallel: .*wall' $E/$k-$v.log)"; grep -a '^\[FAIL\]' "$E/$k-$v.log" | cut -c1-140
done
exit 0
