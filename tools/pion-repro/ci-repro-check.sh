#!/bin/sh
# Run once in the existing Linux x86_64 E2E job with its staged toolchain.
set -eu
cd "$(dirname "$0")/../.."
out=$PWD/out
cc=$out/pionc_linux
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/app/src"
printf '%s\n' '[package]' 'name = "app"' 'version = "0.1.0"' > "$tmp/app/pion.toml"
cp tests/e2e/hello.pion "$tmp/app/src/main.pion"
unset PION_NO_DIRECT_OBJ PION_NO_WASM_OPT PION_TOOLCHAIN_IMAGE PION_NO_PROVENANCE
build() (
    cd "$tmp/app"
    "$cc" build --locked --offline "$@"
)
verify() {
    python3 tools/pion-repro/pion_repro.py --pionc "$cc" --mode "$1" --json \
        --map-local "app=$tmp/app" -- "$2"
}

# The verifier copies the package to another absolute path, changes the
# output name and uses a fresh cache. Require equality of the complete Wasm.
PION_CACHE_DIR="$tmp/wasm-cache" build --release --target wasm32 --no-wasm-opt \
    -D FMT=json -o "$tmp/original.wasm"
verify l2 "$tmp/original.wasm"

PION_CACHE_DIR="$tmp/native-cache" build --dev --target amd64_sysv \
    --sign-id org.example.app -o "$tmp/native"
verify l1 "$tmp/native"
verify l2 "$tmp/native"
python3 tools/pion-repro/check_git.py "$cc"
if [ "${1:-}" = --host-only ]; then exit 0; fi

# One package, one direct QBE object. Comparing all bytes needs no linker,
# headers, extra bootstrap or package installation in the second distribution.
PION_CACHE_DIR="$tmp/obj-cache" build --release \
    --target amd64_sysv --emit-obj "$tmp/host.o"
mkdir "$tmp/other"
image=${PION_REPRO_DISTRO:-ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd}
if [ -z "${PION_REPRO_DISTRO:-}" ] && grep -q '^VERSION_ID="26.04"$' /etc/os-release; then
    image=ubuntu:26.10@sha256:29ac5e68db830ab61b7d77c1ffdb78c73f0631de88a5d77bf4399868f64f38dd
fi
start=$(date +%s)
timeout 45s docker pull "$image"
echo "[TIME] pull $image $(( $(date +%s) - start ))s"
start=$(date +%s)
docker run --rm --pull=never --network=none --read-only --user "$(id -u):$(id -g)" \
    --mount "type=bind,src=$out,dst=/out,readonly" \
    --mount "type=bind,src=$tmp/app,dst=/app,readonly" \
    --mount "type=bind,src=$tmp/other,dst=/check" --workdir /app \
    --tmpfs /tmp --env HOME=/tmp --env PION_CACHE_DIR=/tmp/cache \
    "$image" sh -ec '
        cp /etc/os-release /check/distro
        exec /out/pionc_linux build --locked --offline --release \
            --target amd64_sysv --emit-obj /check/other.o
    '
echo "[TIME] build in $image $(( $(date +%s) - start ))s"
grep -E '^(ID|VERSION_ID)=' /etc/os-release > "$tmp/host-id"
grep -E '^(ID|VERSION_ID)=' "$tmp/other/distro" > "$tmp/other-id"
if cmp -s "$tmp/host-id" "$tmp/other-id"; then
    echo 'Set PION_REPRO_DISTRO to another Linux distribution or version' >&2
    exit 1
fi
test -s "$tmp/host.o"
cmp "$tmp/host.o" "$tmp/other/other.o"
echo "L1 direct object identical across host and $image"
