#!/bin/sh
# Check the machine code of a program, or on macOS of libpionrt_prof.a, whose calls
# test_prof does not show: it defines thread_info itself. pthread and TLS
# resolution are allowed during normal stack registration and forbidden in
# the SIGPROF handler (macOS: in what runs while a sampled thread is stopped)
# and all helpers it uses, including when compiled out of line.
set -eu
bin="$1"
case "$bin" in
    *.a)
        tmp=$(mktemp -d)
        trap 'rm -rf "$tmp"' EXIT
        bin="$tmp/prof.dylib"
        cc -dynamiclib -Wl,-force_load,"$1" -Wl,-undefined,dynamic_lookup -o "$bin" ;;
esac
case "$(uname -s)" in
    # otool can join the padding before an x86-64 function to its first
    # instruction and lose the label.
    Darwin)
        asm=$(xcrun llvm-objdump --macho --disassemble --no-show-raw-insn "$bin" 2>/dev/null) || asm=$(otool -tvV "$bin")
        entry=pion_prof_sample_thread ;;
    Linux) asm=$(objdump -d "$bin"); entry=pion_prof_sigprof_handler ;;
    *) exit 0 ;;
esac

printf '%s\n' "$asm" | awk -v entry="$entry" '
    /^_[^[:space:]]+:$/ || /^[[:xdigit:]]+ <.*>:$/ {
        handler = $0 ~ entry "(:|>|\\.)"
        if (handler) found = 1
        sampler = handler || /pion_prof_(signal_stack|find_stack|walk|count_walk|extract_(pc|fp_sp)|record_cpu(_stack)?|strip_pac|mix64)/
        # what runs while the thread is stopped, and what binds its imports
        stopped = handler || /pion_prof_(signal_stack|find_stack|walk|thread_runs)/
        binder = /pion_prof_sample_bind/
        next
    }
    /symbol stub for: / {
        stub = $0
        sub(/.*symbol stub for: /, "", stub)
        if (binder) bound[stub] = 1
        # (___stack_chk_fail only ends the process)
        if (stopped && stub != "___stack_chk_fail") used[stub] = 1
    }
    sampler && /pthread_|__tls_get_addr|tlv_bootstrap|___error|__errno_location/ {
        print "Unsafe call in CPU sampling path: " $0 > "/dev/stderr"
        failed = 1
    }
    END {
        if (!found) print "Cannot find " entry " in test binary" > "/dev/stderr"
        for (stub in used) if (!(stub in bound)) {
            print entry " calls " stub " while a thread is stopped, and pion_prof_sample_bind does not" > "/dev/stderr"
            failed = 1
        }
        exit (!found || failed)
    }
'
echo "test_prof_signal (CPU sampling machine code has no pthread or TLS calls): PASS"
