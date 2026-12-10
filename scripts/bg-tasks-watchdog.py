# python3 scripts/bg-tasks-watchdog.py <job_start_epoch> <tmp_dir> <limit_s> [<extra file>...]
#
# Non-terminating CI watchdog for scripts/bg-tasks.sh: sleeps until
# job_start_epoch + limit_s, then prints to stderr the last 40 lines of the
# log of every background step still registered in <tmp_dir>/bg_tasks.tsv
# ("<id>\t<pid>\t<label>", log <tmp_dir>/<id>.log), plus each extra file
# (relative to <tmp_dir>). It never kills anything: a step that is merely slow
# still finishes, and the gate's own exit status stays the only verdict.
# GitHub's cancellation on Windows kills the shell before its traps can dump
# these logs, hence a separate process armed a few seconds before the cap.
import os
import sys
import time


def main():
    try:
        start_epoch = int(sys.argv[1])
        tmp_dir = sys.argv[2]
        limit_s = int(sys.argv[3])
    except (IndexError, ValueError):
        return 0
    rem = (start_epoch + limit_s) - time.time()
    if rem > 0:
        time.sleep(rem)
    sys.stderr.write(
        f"\n=== [CI WATCHDOG {int(time.time() - start_epoch)}s] dumping active logs (non-terminating) ===\n"
    )
    entries = []
    try:
        with open(os.path.join(tmp_dir, "bg_tasks.tsv"), encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.rstrip("\r\n").split("\t")
                if len(parts) == 3 and parts[0]:
                    entries.append((parts[2], parts[0] + ".log"))
    except OSError:
        pass
    entries.extend((name, name) for name in sys.argv[4:])
    for label, fname in entries:
        p = os.path.join(tmp_dir, fname)
        if os.path.isfile(p) and os.path.getsize(p) > 0:
            try:
                with open(p, "r", encoding="utf-8", errors="replace") as f:
                    lines = f.readlines()[-40:]
                sys.stderr.write(f"=== [watchdog tail: {label}] ===\n")
                sys.stderr.writelines(lines)
            except OSError:
                pass
    sys.stderr.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
