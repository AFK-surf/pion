#!/bin/sh
# Isolate the executable from both the installed archive and checkout sources.
set -eu
pionc=${1:?usage: missing.sh <pionc>}
d=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/bin" "$d/src/runtime"
cp "$pionc" "$d/bin/pionc"
cp "$(dirname -- "$pionc")/qbe" "$d/bin/qbe"
touch "$d/src/runtime/pion_rt.c"
(cd "$d" && "$d/bin/pionc" init hello >/dev/null)
if (cd "$d/hello" && env -i PATH=/usr/bin:/bin HOME="$d" PION_CACHE_DIR="$d/cas" \
    PION_SRC="$d/src" "$d/bin/pionc" run --profile=rc .) >"$d/log" 2>&1; then
  echo "expected missing profile runtime" >&2
  exit 1
fi
for part in E_PROFILE_RT_MISSING 'searched:' "$d/lib/libpionrt_prof.a" "$d/bin/libpionrt_prof.a" \
    out/libpionrt_prof.a ../out/libpionrt_prof.a "$d/src/runtime/pion_prof.c"; do
  grep -Fq "$part" "$d/log" || { cat "$d/log" >&2; exit 1; }
done
echo "missing profile runtime search paths: OK"
