#!/usr/bin/env python3
"""Optional Linux batch checks and disposable builds. See docs/linux-batch.md."""

import json
import os
from pathlib import Path
import pwd
import re
import selectors
import signal
import subprocess
import sys
import tempfile
import time


CLIENT = ["/usr/bin/podman", "--remote=false"]
CPUS, PIDS = 1, 64
MEMORY, SWAP, TMP = 1024**3, 64 * 1024**2, 256 * 1024**2
SECONDS, LOG_BYTES = 60, 1024**2
GUEST = Path(__file__).with_name("pion-batch-guest.py")


class Refused(Exception):
    pass


class Limited(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise Refused(reason)


def client_env():
    uid = os.getuid()
    return {"PATH": "/usr/bin:/bin", "HOME": pwd.getpwuid(uid).pw_dir,
            "XDG_RUNTIME_DIR": f"/run/user/{uid}"}


def podman(*args):
    # Only trusted Podman metadata goes through communicate(). Container output
    # goes through attach() below, with no daemon log file and a hard byte cap.
    try:
        return subprocess.run(
            [*CLIENT, *args], env=client_env(), cwd="/",
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            timeout=10, check=True,
        ).stdout
    except (subprocess.SubprocessError, OSError):
        raise Refused(f"podman {args[0]} failed or timed out") from None


def attach(cid):
    deadline = time.monotonic() + SECONDS

    def remaining():
        left = deadline - time.monotonic()
        if left <= 0:
            raise Limited("wall time")
        return left

    output = bytearray()
    budget = LOG_BYTES
    with selectors.DefaultSelector() as streams, subprocess.Popen(
        [*CLIENT, "start", "--attach", "--sig-proxy=false", cid], cwd="/", env=client_env(),
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ) as proc:
        try:
            for stream in (proc.stdout, proc.stderr):
                streams.register(stream, selectors.EVENT_READ)
            while streams.get_map():
                for key, _ in streams.select(remaining()):
                    chunk = os.read(key.fd, 65536)
                    if not chunk:
                        streams.unregister(key.fileobj)
                    budget -= len(chunk)
                    if budget < 0:
                        raise Limited("output bytes")
                    if key.fileobj is proc.stdout:
                        output.extend(chunk)
            return proc.wait(timeout=remaining()), output
        except subprocess.TimeoutExpired:
            raise Limited("wall time") from None
        finally:
            if proc.poll() is None and proc.pid > 0:
                proc.kill()  # Only the local Podman client. The caller removes cid.


def policy(op, image, src):
    return [
        "--pull=never", "--network=none", "--ipc=none", "--cgroupns=private",
        "--read-only", "--read-only-tmpfs=false", "--image-volume=ignore",
        "--http-proxy=false", "--unsetenv-all", "--no-hosts", "--no-hostname",
        "--sdnotify=ignore", "--systemd=false", "--user=65534:65534", "--cap-drop=ALL",
        "--security-opt=no-new-privileges", "--no-healthcheck", "--init=false",
        "--ulimit=core=0:0", "--log-driver=none", "--workdir=/",
        f"--cpus={CPUS}", f"--memory={MEMORY}", f"--memory-swap={MEMORY + SWAP}",
        f"--pids-limit={PIDS}", f"--tmpfs=/tmp:rw,nosuid,nodev,noexec,size={TMP},mode=1777",
        f"--mount=type=bind,src={src},dst=/src,ro,noexec,nosuid,nodev,bind-nonrecursive",
        "--entrypoint=/usr/bin/python3", image, "-I", "-S", "-c", GUEST.read_text(),
        op, str(SECONDS), str(CPUS), str(MEMORY), str(SWAP), str(PIDS), str(TMP),
    ]


def delegated():
    # Podman info may report the caller's scope. The container gets its own
    # scope under the systemd user service, and checks the actual limits there.
    uid = os.getuid()
    service = Path(f"/sys/fs/cgroup/user.slice/user-{uid}.slice/user@{uid}.service")
    return set((service / "cgroup.controllers").read_text().split())


def run(op, image, src, cidfile):
    info = json.loads(podman("info", "--format", "json"))["host"]
    require(info["security"]["rootless"] is True and info["cgroupVersion"] == "v2"
            and info["cgroupManager"] == "systemd", "need rootless Podman with systemd and cgroup v2")
    require({"cpu", "pids", "memory"} <= delegated(),
            "need delegated cpu, memory and pids controllers")
    meta, = json.loads(podman("image", "inspect", image))
    require(meta["Id"] == image and not meta["Config"].get("Volumes"),
            "need the exact local image without VOLUME declarations")
    cid = None
    try:
        podman("create", "--cidfile", str(cidfile), *policy(op, image, src))
        cid = cidfile.read_text().strip()
        require(re.fullmatch("[a-f0-9]{64}", cid), "invalid container ID")
        config, = json.loads(podman("container", "inspect", cid))
        host = config["HostConfig"]
        require(len(config["Mounts"]) == 1, "unexpected container mounts")
        mount = config["Mounts"][0]
        require(mount["Type"] == "bind" and mount["Source"] == src
                and mount["Destination"] == "/src" and mount["RW"] is False,
                "unexpected container mounts")
        require(config["Image"] == image and host["LogConfig"]["Type"] == "none"
                and not host["Privileged"] and host["Devices"] in (None, [])
                and host["NetworkMode"] == "none",
                "container configuration mismatch")
        code, output = attach(cid)
        state = json.loads(podman("container", "inspect", "--format",
                                  "{{json .State}}", cid))
        require(state["Status"] == "exited" and not state["Error"]
                and state["ExitCode"] == code, "Podman start or attach failed")
        if state["OOMKilled"] or code == 75:
            raise Limited("container resource or time limit")
        require(code in (0, 10), "guest preflight failed" if code == 78
                else "launcher or compiler terminated unexpectedly")
        require(json.loads(output)["ok"] is (code == 0), "invalid compiler response")
        return int(code != 0), output
    finally:
        # create may have written the ID before the client timed out.
        if cid is None and cidfile.exists():
            cid = cidfile.read_text().strip()
        if cid and re.fullmatch("[a-f0-9]{64}", cid):
            try:
                podman("rm", "--force", "--time=0", "--volumes", cid)
            except Refused:
                raise Refused(f"cleanup unconfirmed for {cid}") from None


def main(args):
    require(all(type(n) is int and n > 0 for n in (CPUS, PIDS, MEMORY, SWAP, TMP, SECONDS, LOG_BYTES)),
            "limits must be positive integers")
    require(len(args) == 3 and args[0] in ("check", "build"),
            "usage: pion-batch.py check|build <64 hex> /absolute/source")
    op, image, src = args
    require(re.fullmatch("[a-f0-9]{64}", image), "need a full image ID")
    require(src.startswith("/") and not re.search(r'[,"\x00-\x1f]', src)
            and src == os.path.realpath(src) and src != "/" and Path(src).is_dir(),
            "need a dedicated canonical source directory")
    require(sys.platform == "linux" and os.getuid() == os.geteuid() != 0,
            "need an unprivileged Linux account")
    require(not os.getenv("CONTAINER_HOST") and not os.getenv("CONTAINER_CONNECTION"),
            "Podman remote overrides are unsupported")
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
        return run(op, image, src, Path(tmp) / "cid")


def interrupted(signum, frame):
    raise Refused("interrupted")


def cli(args):
    try:
        status, data = main(args)
    except Limited as exc:
        print(f"pion-batch: limit: {exc}", file=sys.stderr)
        return 75
    except (Refused, OSError, ValueError, TypeError, KeyError, RecursionError, KeyboardInterrupt) as exc:
        print("pion-batch: refused:", exc if isinstance(exc, Refused) else "runner error",
              file=sys.stderr)
        return 78
    sys.stdout.buffer.write(data)
    return status


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    sys.exit(cli(sys.argv[1:]))
