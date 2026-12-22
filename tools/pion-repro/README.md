# pion-repro

Treat every provenance manifest as **untrusted until verified**.
Reproducing bytes does not authenticate the author or make the source safe to build.
Use a trusted toolchain and a disposable, unprivileged worker for untrusted projects.
The host mode isolates Git settings, working files and caches. It does not sandbox native build tools.

Run on a POSIX host with Python 3, Git and a matching `pionc` supporting `pion-prov-v1`, `provenance`, `tree-hash` and `--no-wasm-opt`.
No Python packages are required.

```sh
cd tools/pion-repro
./pion_repro.py --allow-host example.org --json -- ./program
./pion_repro.py --map-local text_stats=../../examples/text_stats \
    --map-local analyzer=../../examples/text_stats/deps/analyzer --mode l2 -- ./program
./pion_repro.py --manifest manifest.json --allow-host example.org --mode l1
./pion_repro.py --manifest manifest.json --allow-host example.org \
    --mode l2 --expected-sha256 "$ARTIFACT_SHA256" --env-image "$TRUSTED_IMAGE"
```

- Select the trusted host compiler with `--pionc PATH`. Supply one `--allow-host HOST[:PORT]` per Git authority. Only explicit HTTPS origins, pinned commits and no redirects are allowed.
- Map **each** local package with `--map-local NAME=DIR`. Supply the original package layout and lockfile. Nested local packages retain their relative paths. External packages are staged as siblings by package name. Local copies exclude Git metadata and reject symlinks.
- The verifier checks each package with `pionc tree-hash` before `build --locked --offline`. It uses the selected compiler's standard library and a fresh cache. It never runs the produced program.
  `tree-hash` covers production `c_sources` and `rc_sources` across all targets, and includes local `.h`, `.hpp`, `.hh`, `.hxx` and `.inc` headers when either list is nonempty.
  As specified in §6.2, the compiler frames external file links as `external-link` with an empty value. Their target bytes are outside the tree digest. The local snapshot rejects symlinks before copying.
- Wasm L1 covers the raw module before optimization and provenance. Replay passes `--no-wasm-opt` for `disabled` and leaves compiler discovery enabled for `absent` and `applied`. For L2 match the original availability and version of Binaryen.
- `--env-image REF` requires Docker and a **trusted, preloaded** image with `pionc` on its PATH. Supply the full `@sha256:` reference from an independent trusted source. It must match `link.env_image` exactly. Input extraction uses the host compiler. Tree checks and rebuilding run in the image with no network, a read-only root and a writable temporary workspace. No image is pulled.
- `--mode l2` checks the entire binary. A detached manifest needs an independent `--expected-sha256` and must also match the rebuilt provenance. `--mode l1` checks the direct objects or pre-optimization Wasm digest and package trees. L1 excludes the final link.
- The default `auto` mode requires L2 byte identity. A mismatch returns `mismatch` and exits 1 even when the embedded L1 digest matches. With a detached manifest, provide `--expected-sha256` or explicitly select `--mode l1`. Only that explicit mode can return `verified_l1`. Missing compiler identities produce warnings.

`--json` emits one report. Only `verified_l2` and `verified_l1` exit zero.
Other statuses are `rejected_invalid_manifest` (including missing permissions or mappings), `unsupported_l1` (amd64_apple, rv64 or no direct object) and `mismatch` (including failed replay).

From the repository root run `python3 -m unittest discover -s tools/pion-repro -v` for offline tests.
Run `sh tools/pion-repro/ci-repro-check.sh` once in the existing Linux x86_64 E2E job after extracting `out/`.
The host checks compare native L1 and L2 and cross-directory Wasm L2 with fresh caches. Run just these checks with `--host-only`.
The full check uses Docker for the second distribution (digest-pinned `ubuntu:26.04` or `ubuntu:26.10` on 26.04, override with `PION_REPRO_DISTRO`), and compares one direct object without another bootstrap.

## Native L2 with a pinned toolchain image

Run from the repository root on Linux with a local Docker daemon.
Use a clean checkout and a fresh `out/` for the same architecture as the image.
Stage only the release tools and standard library so the Docker build context contains no checkout metadata, credentials or compiler cache.
Set `repo` to a registry repository you control (the example assumes a disposable registry already listening on loopback).

```sh
set -eu
PION_EMBED_GIT_REV=1 sh scripts/build-release.sh
context=$(mktemp -d)
trap 'rm -rf "$context"' EXIT
cp out/pionc_release "$context/pionc"
cp out/qbe out/libpionrt*.a runtime/pion_wasm_rt.mjs "$context/"
sh scripts/stage-std.sh std "$context/std"
chmod -R a+rX "$context"

repo=127.0.0.1:5000/pion-repro
docker build -f tools/pion-repro/Dockerfile -t "$repo:local" "$context"
docker push "$repo:local"
image=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$repo:local" |
    grep -F "$repo@sha256:")
docker pull "$image"
printf '%s\n' "$image"
```

Keep the resulting full reference with your trusted build records.
The base image is pinned, but distribution packages can change between builds.
Preload that exact toolchain digest on each replay host.
Never select an image solely from the artifact's manifest.

Build the HTTP example with `std/http` and `std/json` and write the binary outside the source mount.
The verifier uses the host compiler to extract the manifest, then a separate workspace and empty cache inside the same image for replay.

```sh
mkdir -p out/repro
docker run --rm --pull=never --network=none --read-only --tmpfs /tmp \
    --cap-drop=ALL --security-opt=no-new-privileges \
    --user "$(id -u):$(id -g)" --env HOME=/tmp --env PION_CACHE_DIR=/tmp/cache \
    --env PION_TOOLCHAIN_IMAGE="$image" --workdir /app \
    --mount "type=bind,src=$PWD/examples/http_loopback,dst=/app,readonly" \
    --mount "type=bind,src=$PWD/out/repro,dst=/output" \
    "$image" pionc build --locked --offline --release -o /output/http_loopback

python3 tools/pion-repro/pion_repro.py --pionc out/pionc_release \
    --map-local http_loopback=examples/http_loopback \
    --env-image "$image" --mode l2 --json -- out/repro/http_loopback
```

Success exits zero with `status` equal to `verified_l2` and identical `l2.expected` and `l2.actual` SHA-256 digests.
Omitting `--env-image` selects host replay and emits a warning when the manifest declares an image.
