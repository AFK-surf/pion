#!/bin/sh
# End-to-end verification of a zero-JS-glue Pion Wasm32 plugin running identically
# on both a zero-glue Node.js host (standard WebAssembly.Instance API, no pion_wasm_rt*.mjs)
# and a native non-JIT Rust `wasmi` interpreter host (iOS/W^X-compatible).
#
# Usage:
#   sh examples/wasm_plugin/run_e2e.sh [--require-wasmi | --js-only] <pionc>
set -eu

REQUIRE_WASMI=0
JS_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --require-wasmi)
      REQUIRE_WASMI=1
      shift
      ;;
    --js-only)
      JS_ONLY=1
      shift
      ;;
    --*)
      echo "FAIL [wasm_plugin]: unknown option: $1" >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

if [ "$REQUIRE_WASMI" = "1" ] && [ "$JS_ONLY" = "1" ]; then
  echo "FAIL [wasm_plugin]: --require-wasmi and --js-only are mutually exclusive" >&2
  exit 2
fi

if [ $# -ne 1 ]; then
  echo "FAIL [wasm_plugin]: expected exactly one <pionc> path (usage: sh examples/wasm_plugin/run_e2e.sh [--require-wasmi | --js-only] <pionc>)" >&2
  exit 2
fi

PIONC="$1"
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PLUGIN_DIR="$SCRIPT_DIR/plugin"
JS_HOST="$SCRIPT_DIR/hosts/js/run.mjs"
WASMI_DIR="$SCRIPT_DIR/hosts/rust_wasmi"

TMP_DIR="$(mktemp -d)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

"$PIONC" fmt --check "$PLUGIN_DIR/src/lib.pion"

WASM_OUT="$TMP_DIR/plugin.wasm"
PION_CACHE_DIR="${PION_CACHE_DIR:-$TMP_DIR/cas}" \
  "$PIONC" build --release --target wasm32 --wasm-plugin "$PLUGIN_DIR" -o "$WASM_OUT"

WASM_BYTES="$(wc -c < "$WASM_OUT" | tr -d ' ')"

if ! command -v node >/dev/null 2>&1; then
  echo "FAIL [wasm_plugin]: node is required for zero-glue JS host verification" >&2
  exit 1
fi

JS_OUT="$(node "$JS_HOST" "$WASM_OUT")"
echo "  wasm_plugin js_host (size=${WASM_BYTES}B): $JS_OUT"

if [ "$JS_ONLY" = "1" ]; then
  echo "wasm_plugin E2E (JS zero-glue host, ${WASM_BYTES}B, 0 pion_rt imports): OK"
  exit 0
fi

export PATH="${HOME:-}/.cargo/bin:$PATH"
if command -v cargo >/dev/null 2>&1; then
  CARGO_TGT="${PION_WASMI_TARGET_DIR:-$TMP_DIR/cargo_target}"
  CARGO_TARGET_DIR="$CARGO_TGT" cargo test --locked --quiet --release --manifest-path "$WASMI_DIR/Cargo.toml"
  WASMI_OUT="$(CARGO_TARGET_DIR="$CARGO_TGT" cargo run --locked --quiet --release --manifest-path "$WASMI_DIR/Cargo.toml" -- "$WASM_OUT")"
  echo "  wasm_plugin rust_wasmi (non-JIT): $WASMI_OUT"
  if [ "$JS_OUT" != "$WASMI_OUT" ]; then
    echo "FAIL [wasm_plugin]: JS host and Rust wasmi host outputs diverged!" >&2
    echo "  JS   : $JS_OUT" >&2
    echo "  WASMI: $WASMI_OUT" >&2
    exit 1
  fi
  echo "wasm_plugin E2E (JS == Rust wasmi non-JIT, ${WASM_BYTES}B, 0 pion_rt imports): OK"
else
  if [ "$REQUIRE_WASMI" = "1" ]; then
    echo "FAIL [wasm_plugin]: --require-wasmi set but cargo was not found on PATH" >&2
    exit 1
  fi
  echo "wasm_plugin E2E (JS host only; cargo unavailable for rust_wasmi, ${WASM_BYTES}B): OK"
fi
