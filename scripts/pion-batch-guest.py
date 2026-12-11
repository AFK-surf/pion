"""Trusted PID 1, passed as code by pion-batch.py. No host-side compilation."""

import errno
import os
from pathlib import Path
import shutil
import signal
import stat
import subprocess
import sys


CGROUP = Path("/sys/fs/cgroup")
PION = Path("/opt/pion")
ENV = {
    "PATH": "/opt/pion/bin:/usr/bin:/bin", "HOME": "/tmp", "TMPDIR": "/tmp",
    "PION_CACHE_DIR": "/tmp/cas", "PION_QBE": "/opt/pion/bin/qbe",
    "PION_RT_LIB": "/opt/pion/lib/libpionrt.a", "PION_JOBS": "1",
}


def require(condition):
    if not condition:
        raise SystemExit(78)


def limits(cpus, memory, swap, pids):
    # Read the kernel's limits in this private cgroup namespace. Podman can
    # accept the corresponding options even when a controller isn't delegated.
    quota, period = map(int, (CGROUP / "cpu.max").read_text().split())
    require(period > 0 and quota == cpus * period)
    for name, expected in (("memory.max", memory), ("memory.swap.max", swap),
                           ("pids.max", pids)):
        require(int((CGROUP / name).read_text()) == expected)


def preflight(cpus, memory, swap, pids, tmp):
    require(os.getuid() == os.getgid() == 65534)
    status = dict(line.split(":", 1) for line in Path("/proc/self/status").read_text().splitlines())
    require(int(status["Seccomp"]) == 2 and int(status["NoNewPrivs"]) == 1
            and int(status["CapBnd"], 16) == 0
            and int(status["CapEff"], 16) == 0)
    require(Path("/proc/self/cgroup").read_text().strip() == "0::/")
    require(all(line.split(":")[0].strip() == "lo"
                for line in Path("/proc/net/dev").read_text().splitlines()[2:]))
    mounts = {}
    for line in Path("/proc/self/mountinfo").read_text().splitlines():
        fields = line.split()
        mounts[fields[4]] = (fields[fields.index("-") + 1], set(fields[5].split(",")))
    require(mounts["/sys/fs/cgroup"][0] == "cgroup2")
    limits(cpus, memory, swap, pids)
    for path in ("/", "/dev", "/sys/fs/cgroup"):
        require("ro" in mounts[path][1])
    require({"ro", "noexec", "nosuid", "nodev"} <= mounts["/src"][1])
    require("/dev/shm" not in mounts and not any(p.startswith("/src/") for p in mounts))
    require(mounts["/tmp"][0] == "tmpfs" and
            {"rw", "noexec", "nodev", "nosuid"} <= mounts["/tmp"][1])
    fs = os.statvfs("/tmp")
    require(fs.f_blocks * fs.f_frsize == tmp)
    for tool in ("bin/pionc", "bin/qbe"):
        require(os.access(PION / tool, os.X_OK))
    require((PION / "lib/libpionrt.a").is_file() and (PION / "share/pion/std").is_dir())
    # The operator stages a plain tree. Check in the bounded guest before
    # handing it to any compiler, including native tools.
    for root, dirs, files in os.walk("/src", onerror=lambda error: sys.exit(78)):
        for name in dirs + files:
            entry = os.lstat(os.path.join(root, name))
            require(stat.S_ISDIR(entry.st_mode) or
                    (stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1))
    require(Path("/src/pion.toml").is_file())


def exhausted():
    for name, event in (("memory.events", "oom"), ("pids.events", "max")):
        counts = dict(row.split() for row in (CGROUP / name).read_text().splitlines())
        if int(counts[event]):
            return True
    fs = os.statvfs("/tmp")
    return fs.f_bavail == 0 or fs.f_favail == 0


def main(args):
    op, seconds, *values = args
    require(op in ("check", "build"))
    require(os.getpid() == 1 and int(seconds) > 0)
    # Backstop the host deadline if its client disconnects.
    signal.signal(signal.SIGALRM, lambda *_: os._exit(75))
    signal.alarm(int(seconds))
    preflight(*map(int, values))
    require(not exhausted())
    # Snapshot trees and their sibling .ro seals come from the trusted image.
    # Pin locks and any further cache writes belong to this invocation only.
    snapshot = PION / "git"
    for bucket in ("checkouts", "sparse"):
        if (snapshot / bucket).is_dir():
            shutil.copytree(snapshot / bucket, "/tmp/cas/git/" + bucket, symlinks=True)
    cmd = ["/opt/pion/bin/pionc", op]
    if op == "build":
        cmd.extend(["--release", "-o", "/tmp/result"])
    cmd.extend(["--locked", "--offline", "--json", "/src"])
    result = subprocess.run(cmd, env=ENV, cwd="/tmp", stdin=subprocess.DEVNULL)
    if exhausted():
        return 75
    if result.returncode in (0, 1):
        return 10 * result.returncode
    return 70


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except OSError as exc:
        sys.exit(75 if exc.errno in (errno.ENOSPC, errno.EAGAIN, errno.ENOMEM) else 78)
    except (ValueError, KeyError, IndexError):
        sys.exit(78)
