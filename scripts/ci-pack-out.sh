#!/bin/sh
# Pack only the prebuilt out/ files that downstream --e2e-only CI jobs read.
# Excludes bootstrap-only intermediates (stage*.ssa, linux_stage.ssa, pionc0/1/3,
# pionc_linux.o, standalone pion_*.o, test_* binaries, *.dSYM, libpionrt_hooks_*.a)
# to keep cross-job artifact upload/download fast while keeping 100% E2E coverage.
#
# Usage:
#   sh scripts/ci-pack-out.sh <macos|linux|windows> <archive.tar> [out_dir]
#   sh scripts/ci-pack-out.sh --self-test
set -eu

usage() {
  echo "usage: sh scripts/ci-pack-out.sh <macos|linux|windows> <archive.tar> [out_dir]" >&2
  echo "       sh scripts/ci-pack-out.sh --self-test" >&2
  exit 2
}

format_mib() {
  awk -v b="$1" 'BEGIN { printf "%.2f MiB", b / 1048576.0 }'
}

pack_out() {
  platform="$1"
  archive="$2"
  out_dir="${3:-out}"

  case "$platform" in
    macos)
      required="pionc2 qbe qbe-build libpionrt.a libpionrt_cli.a libpionrt_simd.a std-c-obj"
      optional="libpionrt_asan.a libpionrt_asan.a.cc libpionrt_tsan.a libpionrt_tsan.a.cc libpionrt_prof.a libpionrt_cli_prof.a qbe-san no-crash-report ccver"
      ;;
    linux)
      required="pionc_linux qbe qbe-build libpionrt.a libpionrt_cli.a libpionrt_simd.a std-c-obj bench_load bench_measure"
      optional="libpionrt_asan.a libpionrt_asan.a.cc libpionrt_tsan.a libpionrt_tsan.a.cc libpionrt_prof.a libpionrt_cli_prof.a qbe-san"
      ;;
    windows)
      required="pionc_win.exe qbe.exe libpionrt.a libpionrt_cli.a libpionrt_simd.a std-c-obj"
      optional="libpionrt_prof.a libpionrt_cli_prof.a"
      ;;
    *)
      echo "FAIL (ci-pack-out): unknown platform '$platform' (expected macos, linux, or windows)" >&2
      return 2
      ;;
  esac

  if [ ! -d "$out_dir" ]; then
    echo "FAIL (ci-pack-out): out directory not found: $out_dir" >&2
    return 1
  fi

  missing=""
  for item in $required; do
    if [ ! -e "$out_dir/$item" ] || { [ -f "$out_dir/$item" ] && [ ! -s "$out_dir/$item" ]; }; then
      missing="${missing:+$missing, }$item"
    fi
  done
  if [ -n "$missing" ]; then
    echo "FAIL (ci-pack-out): missing required $platform E2E artifact(s) in $out_dir: $missing" >&2
    return 1
  fi

  parent_dir="$(dirname -- "$out_dir")"
  base_name="$(basename -- "$out_dir")"
  case "$archive" in
    /*) archive_abs="$archive" ;;
    *)  archive_abs="$(pwd)/$archive" ;;
  esac

  set --
  count=0
  for item in $required; do
    set -- "$@" "$base_name/$item"
    count=$((count + 1))
  done
  for item in $optional; do
    if [ -e "$out_dir/$item" ]; then
      set -- "$@" "$base_name/$item"
      count=$((count + 1))
    fi
  done

  out_kib="$(du -sk "$out_dir" | awk '{print $1}')"
  out_bytes=$((out_kib * 1024))

  rm -f "$archive_abs"
  tar -C "$parent_dir" -cf "$archive_abs" "$@"

  tar_bytes="$(wc -c < "$archive_abs" | tr -d ' ')"
  echo "Packed $archive ($platform): $(format_mib "$tar_bytes") tar from $(format_mib "$out_bytes") $out_dir/ ($count top-level entries)"
}

self_test() {
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT

  check_platform() {
    plat="$1"
    req_list="$2"
    opt_list="$3"
    junk_list="$4"
    d="$tmp/$plat/out"
    mkdir -p "$d/qbe-san/obj" "$d/qbe-build/arm64" "$d/test_rt_asan.dSYM"
    for f in $req_list $opt_list; do
      if [ "$f" = "qbe-san" ]; then
        printf 'qbe-san-bin\n' > "$d/qbe-san/qbe"
        printf 'clang\n' > "$d/qbe-san/qbe.cc"
        printf '#define Deftgt T_arm64\n' > "$d/qbe-san/config.h"
        printf 'obj\n' > "$d/qbe-san/obj/main.c.o"
      elif [ "$f" = "qbe-build" ]; then
        printf 'isel-obj\n' > "$d/qbe-build/arm64/isel.o"
      elif [ "$f" = "std-c-obj" ]; then
        mkdir -p "$d/std-c-obj/arm64"
        printf 'v1\n' > "$d/std-c-obj/arm64/manifest.tsv"
      elif [ "$f" = "ccver" ]; then
        mkdir -p "$d/ccver"
        printf 'v2\n' > "$d/ccver/probe.txt"
      else
        printf 'data-%s\n' "$f" > "$d/$f"
      fi
    done
    for j in $junk_list; do
      mkdir -p "$(dirname -- "$d/$j")"
      printf 'junk-%s\n' "$j" > "$d/$j"
    done

    arc="$tmp/$plat.tar"
    pack_out "$plat" "$arc" "$d" >/dev/null
    listing="$(tar -tf "$arc")"
    for f in $req_list $opt_list; do
      if [ "$f" = "qbe-san" ]; then
        printf '%s\n' "$listing" | grep -qx 'out/qbe-san/qbe' || { echo "FAIL (self-test $plat): missing out/qbe-san/qbe" >&2; exit 1; }
        printf '%s\n' "$listing" | grep -qx 'out/qbe-san/obj/main.c.o' || { echo "FAIL (self-test $plat): missing out/qbe-san/obj/main.c.o" >&2; exit 1; }
      elif [ "$f" = "qbe-build" ]; then
        printf '%s\n' "$listing" | grep -qx 'out/qbe-build/arm64/isel.o' || { echo "FAIL (self-test $plat): missing out/qbe-build/arm64/isel.o" >&2; exit 1; }
      elif [ "$f" = "std-c-obj" ]; then
        printf '%s\n' "$listing" | grep -qx 'out/std-c-obj/arm64/manifest.tsv' || { echo "FAIL (self-test $plat): missing out/std-c-obj/arm64/manifest.tsv" >&2; exit 1; }
      elif [ "$f" = "ccver" ]; then
        printf '%s\n' "$listing" | grep -qx 'out/ccver/probe.txt' || { echo "FAIL (self-test $plat): missing out/ccver/probe.txt" >&2; exit 1; }
      else
        printf '%s\n' "$listing" | grep -qx "out/$f" || { echo "FAIL (self-test $plat): missing out/$f" >&2; exit 1; }
      fi
    done
    for j in $junk_list; do
      if printf '%s\n' "$listing" | grep -q "$j"; then
        echo "FAIL (self-test $plat): junk file leaked into tar: $j" >&2
        exit 1
      fi
    done

    # Required-only directory (no optional files) must still succeed.
    d_min="$tmp/${plat}_min/out"
    mkdir -p "$d_min"
    for f in $req_list; do
      if [ "$f" = "qbe-build" ]; then
        mkdir -p "$d_min/qbe-build/arm64"
        printf 'isel-obj\n' > "$d_min/qbe-build/arm64/isel.o"
      elif [ "$f" = "std-c-obj" ]; then
        mkdir -p "$d_min/std-c-obj/arm64"
        printf 'v1\n' > "$d_min/std-c-obj/arm64/manifest.tsv"
      else
        printf 'data-%s\n' "$f" > "$d_min/$f"
      fi
    done
    pack_out "$plat" "$tmp/${plat}_min.tar" "$d_min" >/dev/null

    # Fail-closed when any required file is missing.
    first_req="$(printf '%s\n' $req_list | head -n 1)"
    rm -rf "$d_min/$first_req"
    if pack_out "$plat" "$tmp/${plat}_fail.tar" "$d_min" >/dev/null 2>&1; then
      echo "FAIL (self-test $plat): expected failure when $first_req is missing" >&2
      exit 1
    fi
    if [ -e "$tmp/${plat}_fail.tar" ]; then
      echo "FAIL (self-test $plat): archive created despite missing $first_req" >&2
      exit 1
    fi
  }

  check_platform macos \
    "pionc2 qbe qbe-build libpionrt.a libpionrt_cli.a libpionrt_simd.a std-c-obj" \
    "libpionrt_asan.a libpionrt_asan.a.cc libpionrt_tsan.a libpionrt_tsan.a.cc libpionrt_prof.a libpionrt_cli_prof.a qbe-san no-crash-report ccver" \
    "stage1.ssa stage2.ssa stage3.ssa pionc0 pionc1 pionc3 test_rt_asan test_rt_asan.dSYM/dwarf"

  check_platform linux \
    "pionc_linux qbe qbe-build libpionrt.a libpionrt_cli.a libpionrt_simd.a std-c-obj bench_load bench_measure" \
    "libpionrt_asan.a libpionrt_asan.a.cc libpionrt_tsan.a libpionrt_tsan.a.cc libpionrt_prof.a libpionrt_cli_prof.a qbe-san" \
    "linux_stage.ssa pionc_linux.o pion_rt.o pion_io.o test_rt_linux libpionrt_hooks_linux.a"

  check_platform windows \
    "pionc_win.exe qbe.exe libpionrt.a libpionrt_cli.a libpionrt_simd.a std-c-obj" \
    "libpionrt_prof.a libpionrt_cli_prof.a" \
    "pion_rt.o pion_io.o pion_cli.o qbe-build/main.o"

  if pack_out unknown "$tmp/unknown.tar" "$tmp/macos/out" >/dev/null 2>&1; then
    echo "FAIL (self-test): expected failure for unknown platform" >&2
    exit 1
  fi

  echo "[PASS] ci-pack-out self-test"
}

case "${1:-}" in
  --self-test)
    [ "$#" -eq 1 ] || usage
    self_test
    ;;
  -h|--help|"")
    usage
    ;;
  *)
    [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || usage
    pack_out "$1" "$2" "${3:-out}"
    ;;
esac
