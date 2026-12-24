#!/bin/sh
set -eu

ROOT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
case "${1:-}" in
    '') require_genmc=0 ;;
    --require-genmc) require_genmc=1 ;;
    *) echo "usage: $0 [--require-genmc]" >&2; exit 2 ;;
esac
if [ "$#" -gt 1 ]; then exit 2; fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
git -C "$ROOT_DIR" status --porcelain=v1 --untracked-files=all --ignored > "$WORK/before"
ulimit -c 0

GENMC=${GENMC:-genmc}
if genmc_bin=$(command -v "$GENMC") && [ -f "$genmc_bin" ] && [ -x "$genmc_bin" ]; then
    case "$genmc_bin" in
        /*) GENMC=$genmc_bin ;;
        *) GENMC="$PWD/$genmc_bin" ;;
    esac
    engine=genmc
elif [ "$require_genmc" = 1 ]; then
    echo "GenMC is required and unavailable: $GENMC" >&2
    exit 1
else
    engine=tsan
fi
cd "$WORK"
echo "Model-check engine: $engine"

run_timeout() {
    if command -v timeout >/dev/null 2>&1; then
        timeout "$@"
    else
        python3 -c 'import subprocess, sys
try: status = subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode
except subprocess.TimeoutExpired: status = 124
sys.exit(status if status >= 0 else 128 - status)' "$@"
    fi
}

case "$(uname -s)" in
    Darwin) dead_strip=-Wl,-dead_strip ;;
    *) dead_strip=-Wl,--gc-sections ;;
esac

run_case() {
    name=$1
    source=$2
    mutant=$3
    shift 3
    file="$ROOT_DIR/tests/model_check/$source.c"
    set -- -std=c11 -DPION_RT_CORE_ONLY -DPION_TEST_NO_SLAB -DPION_MODEL_CHECK \
        -DMC_MUTANT="$mutant" "$@"
    log="$WORK/$name.log"
    status=0
    if [ "$engine" = genmc ]; then
        # Keep libc calls as calls. GenMC 0.17 cannot promote some of the
        # intrinsics emitted for the runtime's opaque allocations.
        mkdir "$WORK/$name"
        (cd "$WORK/$name" && run_timeout 45 "$GENMC" --rc11 --disable-estimation --check-liveness ${genmc_opts:-} -- "$@" \
            -fno-builtin -D__GENMC__ "$file") > "$log" 2>&1 || status=$?
    else
        "${CC:-cc}" "$@" -DPION_MC_STRESS -O1 -g -fsanitize=thread \
            -ffunction-sections -fdata-sections "$dead_strip" \
            "$file" -pthread -lm -o "$WORK/$name"
        for seed in 1 2 3 4 5 6 7 8 9 10 11 12; do
            status=0
            MC_SEED=$seed TSAN_OPTIONS=halt_on_error=1:exitcode=66 \
                run_timeout 1 "$WORK/$name" > "$log" 2>&1 || status=$?
            if [ "$status" -ne 0 ]; then break; fi
        done
    fi

    if [ "$mutant" = 0 ]; then
        if [ "$status" -ne 0 ]; then
            cat "$log" >&2
            echo "$name: failed with status $status" >&2
            exit 1
        fi
        if [ "$engine" = genmc ]; then
            if ! grep -E 'Number of complete executions explored: [1-9][0-9]*' "$log"; then
                cat "$log" >&2
                echo "$name: no complete execution explored" >&2
                exit 1
            fi
        fi
    elif [ "$engine" = genmc ]; then
        if [ "$status" -eq 0 ] || ! grep -Eiq 'assertion violation|safety violation|liveness violation|data race|non-atomic race|freed memory|deadlock' "$log"; then
            cat "$log" >&2
            echo "$name: expected a model-check violation, got $status" >&2
            exit 1
        fi
    elif [ "$mutant" = 4 ] && [ "$status" -eq 124 ]; then
        : # Both waiters were established before the drain. Join timed out.
    elif [ "$status" -eq 66 ] && grep -q 'WARNING: ThreadSanitizer: data race' "$log"; then
        :
    elif [ "$status" -eq 134 ] && grep -Eq 'Assertion .* failed|mutex reentry' "$log"; then
        :
    else
        cat "$log" >&2
        echo "$name: expected mutant rejection, got $status" >&2
        exit 1
    fi
    printf '%s: %s (status %s)\n' "$name" "$([ "$mutant" = 0 ] && echo pass || echo rejected)" "$status"
    if [ "$mutant" -ne 0 ]; then
        grep -Eim1 'assertion violation|Assertion|safety violation|liveness violation|data race|non-atomic race|freed memory|mutex reentry|deadlock' "$log" || :
    fi
}

check_enter_mt() {
    run_case enter-mt mc_enter_mt 0 -DPION_TP_CACHE=0
    run_case mutant-1 mc_enter_mt 1 -DPION_TP_CACHE=0
    run_case enter-mt-tp-cache mc_enter_mt 0 -DPION_TP_CACHE=1
    run_case enter-mt-st-handoff mc_enter_mt 0 -DPION_TP_CACHE=1 -DMC_ST_HANDOFF
}
check_rc() {
    run_case rc-lifecycle mc_rc_lifecycle 0 -DPION_TP_CACHE=0
    run_case mutant-2 mc_rc_lifecycle 2 -DPION_TP_CACHE=0
}
check_mutex() {
    run_case mutex-reentry mc_mutex 0 -DPION_TP_CACHE=0 -DMC_REENTRY
    run_case mutant-3 mc_mutex 3 -DPION_TP_CACHE=0
    run_case mutex mc_mutex 0 -DPION_TP_CACHE=0
}
check_channel() {
    run_case channel-open mc_channel 0 -DPION_TP_CACHE=0 -DMC_CAPACITY=1 -DMC_OPEN_XFER
    run_case channel-cap-1 mc_channel 0 -DPION_TP_CACHE=0 -DMC_CAPACITY=1
    run_case channel-cap-2 mc_channel 0 -DPION_TP_CACHE=0 -DMC_CAPACITY=2
}
check_drain() {
    run_case channel-drain-cap-1 mc_channel 0 -DPION_TP_CACHE=0 -DMC_DRAIN -DMC_CAPACITY=1
    run_case channel-drain-cap-2 mc_channel 0 -DPION_TP_CACHE=0 -DMC_DRAIN -DMC_CAPACITY=2
    run_case mutant-4 mc_channel 4 -DPION_TP_CACHE=0 -DMC_DRAIN -DMC_CAPACITY=2
}
check_slab() {
    # Inlining the slab paths into one function keeps LLVM busy for minutes
    # before the check starts; it takes under a second without.
    genmc_opts=--disable-function-inliner
    set -- -UPION_TEST_NO_SLAB -DPION_TP_CACHE=0
    run_case slab-bump mc_slab 0 "$@"
    run_case slab-full mc_slab 0 "$@" -DMC_FULL_PAGE
    run_case mutant-5 mc_slab 5 "$@" -DMC_FULL_PAGE
    run_case mutant-6 mc_slab 6 "$@"
}

# Run independent suites concurrently and collect every status before
# cleaning their files. Each GenMC case writes its IR to a private directory.
check_enter_mt > "$WORK/enter-suite" 2>&1 & enter_pid=$!
check_rc > "$WORK/rc-suite" 2>&1 & rc_pid=$!
check_mutex > "$WORK/mutex-suite" 2>&1 & mutex_pid=$!
check_channel > "$WORK/channel-suite" 2>&1 & channel_pid=$!
check_drain > "$WORK/drain-suite" 2>&1 & drain_pid=$!
check_slab > "$WORK/slab-suite" 2>&1 & slab_pid=$!
failed=0
wait "$enter_pid" || failed=1
wait "$rc_pid" || failed=1
wait "$mutex_pid" || failed=1
wait "$channel_pid" || failed=1
wait "$drain_pid" || failed=1
wait "$slab_pid" || failed=1
cat "$WORK/enter-suite" "$WORK/rc-suite" "$WORK/mutex-suite" "$WORK/channel-suite" "$WORK/drain-suite" "$WORK/slab-suite"
[ "$failed" -eq 0 ] || exit 1

git -C "$ROOT_DIR" status --porcelain=v1 --untracked-files=all --ignored > "$WORK/after"
cmp "$WORK/before" "$WORK/after"
echo 'Worktree status unchanged'
