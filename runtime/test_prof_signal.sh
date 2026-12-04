#!/bin/sh
# Check the machine code linked from libpionrt_prof.a. pthread and TLS
# resolution are allowed during normal stack registration and forbidden in
# the handler and all helpers it uses, including when compiled out of line.
set -eu
case "$(uname -s)" in
    Darwin) asm=$(otool -tvV "$1") ;;
    Linux) asm=$(objdump -d "$1") ;;
    *) exit 0 ;;
esac

printf '%s\n' "$asm" | awk '
    /^_[^[:space:]]+:$/ || /^[[:xdigit:]]+ <.*>:$/ {
        handler = /pion_prof_sigprof_handler/
        if (handler) found = 1
        sampler = /pion_prof_(sigprof_handler|signal_stack|extract_(pc|fp_sp)|record_cpu_stack|strip_pac|mix64)/
        next
    }
    sampler && /pthread_|__tls_get_addr|tlv_bootstrap|___error|__errno_location/ {
        print "Unsafe call in SIGPROF sampling path: " $0 > "/dev/stderr"
        failed = 1
    }
    END {
        if (!found) print "Cannot find pion_prof_sigprof_handler in test binary" > "/dev/stderr"
        exit (!found || failed)
    }
'
echo "test_prof_signal (SIGPROF machine code has no pthread or TLS calls): PASS"
