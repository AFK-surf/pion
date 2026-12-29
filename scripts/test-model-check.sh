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
        python3 -S -c 'import subprocess, sys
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
        (cd "$WORK/$name" && run_timeout 90 "$GENMC" --rc11 --disable-estimation --check-liveness ${genmc_opts:-} -- "$@" \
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
        if [ "$status" -eq 0 ] || ! grep -Eiq '^error: .*(assertion violation|safety violation|liveness violation|data race|non-atomic race|access freed memory|uninitialized memory|deadlock)' "$log"; then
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
        grep -Eim1 'assertion violation|Assertion|safety violation|liveness violation|data race|non-atomic race|access freed memory|uninitialized memory|mutex reentry|deadlock' "$log" || :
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
    run_case rc-lifecycle-ctx-opt mc_rc_lifecycle 0 -DPION_TP_CACHE=0 -DPION_CTX_OPT=1
    run_case mutant-2 mc_rc_lifecycle 2 -DPION_TP_CACHE=0
}
check_mutex() {
    run_case mutex-reentry mc_mutex 0 -DPION_TP_CACHE=0 -DMC_REENTRY
    run_case mutant-3 mc_mutex 3 -DPION_TP_CACHE=0
    run_case mutex mc_mutex 0 -DPION_TP_CACHE=0
    run_case mutex-try-lock mc_mutex 0 -DPION_TP_CACHE=0 -DMC_TRY_LOCK
}
check_channel() {
    # The three suites can spare one more worker for the two-by-two transfer
    # on machines with at least four CPUs.
    genmc_opts=--disable-function-inliner
    if [ "$cpus" -gt 3 ]; then genmc_opts="$genmc_opts --nthreads=2"; fi
    run_case channel-open mc_channel 0 -DPION_TP_CACHE=0 -DMC_CAPACITY=1 -DMC_OPEN_XFER
    genmc_opts=--disable-function-inliner
    run_case channel-cap-1 mc_channel 0 -DPION_TP_CACHE=0 -DMC_CAPACITY=1
    run_case channel-cap-2 mc_channel 0 -DPION_TP_CACHE=0 -DMC_CAPACITY=2
}
check_channel_edges() {
    genmc_opts=--disable-function-inliner
    run_case channel-spin mc_channel 0 -DPION_TP_CACHE=0 -DMC_SPIN
    run_case channel-handoff mc_channel 0 -DPION_TP_CACHE=0 -DMC_HANDOFF
    run_case channel-repark mc_channel 0 -DPION_TP_CACHE=0 -DMC_REPARK
    run_case channel-look-timeout mc_channel 0 -DPION_TP_CACHE=0 -DMC_LOOK_TIMEOUT
    run_case channel-look-close mc_channel 0 -DPION_TP_CACHE=0 -DMC_LOOK_CLOSE
    run_case channel-timeout-send mc_channel 0 -DPION_TP_CACHE=0 -DMC_EXPIRE=1
    run_case channel-timeout-close mc_channel 0 -DPION_TP_CACHE=0 -DMC_EXPIRE=0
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
    run_case slab-inbox mc_slab_inbox 0 "$@" -DMC_OWNER_LOOKS
    run_case slab-inbox-trim mc_slab_inbox 0 "$@" -DMC_OWNER_LOOKS -DMC_TRIM
    run_case slab-inbox-two-senders mc_slab_inbox 0 "$@" -DMC_OWNER_LOOKS -DMC_SENDERS=2u
    run_case slab-inbox-heir mc_slab_inbox 0 "$@"
    run_case slab-inbox-new-heir mc_slab_inbox 0 "$@" -DMC_NEW_LISTS
    run_case slab-bump-ctx-opt mc_slab 0 "$@" -DPION_CTX_OPT=1
    run_case slab-inbox-ctx-opt mc_slab_inbox 0 "$@" -DMC_OWNER_LOOKS -DPION_CTX_OPT=1
    # Stress runs seldom hit the few instructions these leave open.
    [ "$engine" = genmc ] || return 0
    run_case mutant-7 mc_slab_inbox 7 "$@" -DMC_NEW_LISTS
    run_case mutant-8 mc_slab_inbox 8 "$@" -DMC_OWNER_LOOKS
    run_case mutant-9 mc_slab_inbox 9 "$@" -DMC_OWNER_LOOKS
    run_case mutant-10 mc_slab_inbox 10 "$@"
    run_case mutant-11 mc_slab_inbox 11 "$@" -DMC_OWNER_LOOKS -DMC_SENDERS=2u
}

# Run independent suites with bounded concurrency (at most 3, capped by CPU
# count) so concurrent GenMC/LLVM invocations do not thrash small runners.
# Collect every status before cleaning their files. Each GenMC case writes its
# IR to a private directory.
cpu_count() {
    if command -v nproc >/dev/null 2>&1; then
        nproc
    elif command -v getconf >/dev/null 2>&1; then
        getconf _NPROCESSORS_ONLN
    elif command -v sysctl >/dev/null 2>&1; then
        sysctl -n hw.ncpu
    else
        echo 2
    fi
}

max_jobs=$(cpu_count 2>/dev/null || echo 2)
case "$max_jobs" in
    ''|*[!0-9]*) max_jobs=2 ;;
esac
[ "$max_jobs" -ge 1 ] || max_jobs=1
cpus=$max_jobs
[ "$max_jobs" -le 3 ] || max_jobs=3

# Start heavier suites first for balanced makespan; print in fixed order below.
suites="enter channel rc slab mutex edges"
active_list=""
failed=0
for suite in $suites; do
    while :; do
        next_active=""
        active=0
        for entry in $active_list; do
            s=${entry%%:*}
            p=${entry#*:}
            if [ -f "$WORK/$s.done" ] || ! kill -0 "$p" 2>/dev/null; then
                wait "$p" || failed=1
            else
                next_active="$next_active $entry"
                active=$((active + 1))
            fi
        done
        active_list=$next_active
        [ "$active" -lt "$max_jobs" ] && break
        sleep 0.1 2>/dev/null || sleep 1
    done
    (
        trap 'touch "$WORK/'"$suite"'.done" 2>/dev/null || :' EXIT
        case "$suite" in
            enter)   check_enter_mt ;;
            rc)      check_rc ;;
            mutex)   check_mutex ;;
            channel) check_channel ;;
            edges)   check_channel_edges ;;
            slab)    check_slab ;;
        esac
    ) > "$WORK/$suite-suite" 2>&1 &
    active_list="$active_list $suite:$!"
done
for entry in $active_list; do
    wait "${entry#*:}" || failed=1
done
cat "$WORK/enter-suite" "$WORK/rc-suite" "$WORK/mutex-suite" "$WORK/channel-suite" "$WORK/edges-suite" "$WORK/slab-suite"
[ "$failed" -eq 0 ] || exit 1

git -C "$ROOT_DIR" status --porcelain=v1 --untracked-files=all --ignored > "$WORK/after"
cmp "$WORK/before" "$WORK/after"
echo 'Worktree status unchanged'
