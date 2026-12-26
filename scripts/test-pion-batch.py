"""No arguments runs only doubles. For local image smoke tests see docs/linux-batch.md."""

import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


def load(name):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


batch = load("pion-batch")
guest = load("pion-batch-guest")


IMAGE, CID = "a" * 64, "b" * 64
REMOVE = ("rm", "--force", "--time=0", "--volumes", CID)


class Runner(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.cidfile = self.root / "cid"
        self.host = {"security": {"rootless": True}, "cgroupVersion": "v2",
                     "cgroupManager": "systemd"}
        self.state = {"Status": "exited", "ExitCode": 0, "Error": "", "OOMKilled": False}
        self.mount = {"Type": "bind", "Source": str(self.root), "Destination": "/src", "RW": False}
        self.devices = []
        self.calls = []
        self.controllers = {"cpu", "memory", "pids"}
        for name, value in [("podman", self.podman), ("delegated", lambda: self.controllers)]:
            mock = patch.object(batch, name, value)
            mock.start()
            self.addCleanup(mock.stop)

    def podman(self, *args):
        self.calls.append(args)
        if args[0] == "info":
            return json.dumps({"host": self.host})
        if args[:2] == ("image", "inspect"):
            return json.dumps([{"Id": IMAGE, "Config": {}}])
        if args[0] == "create":
            Path(args[2]).write_text(CID)
            return CID
        if args == ("container", "inspect", CID):
            return json.dumps([{"Image": IMAGE, "Mounts": [self.mount], "HostConfig": {
                "LogConfig": {"Type": "none"}, "Devices": self.devices,
                "Privileged": False, "NetworkMode": "none"}}])
        if args[:3] == ("container", "inspect", "--format"):
            return json.dumps(self.state)
        self.assertEqual(args, REMOVE)

    def invoke(self):
        return batch.run("check", IMAGE, str(self.root), self.cidfile)

    def check_exit(self, expected, message):
        with patch.object(batch, "main", lambda args: self.invoke()), \
                patch.object(sys, "stderr", io.StringIO()) as errors:
            self.assertEqual(batch.cli([]), expected)
            self.assertIn(message, errors.getvalue())
        self.assertEqual(self.calls[-1], REMOVE)

    def test_fixed_policy(self):
        with patch.object(batch, "attach", return_value=(0, b'{"ok":true}')) as start:
            self.assertEqual(self.invoke()[0], 0)
            start.assert_called_once_with(CID)
        create = self.calls[2]
        self.assertEqual(batch.CLIENT, ["/usr/bin/podman", "--remote=false"])
        self.assertEqual(set(batch.client_env()), {"HOME", "PATH", "XDG_RUNTIME_DIR"})
        for option in ("--pull=never", "--network=none", "--read-only", "--read-only-tmpfs=false",
                       "--cap-drop=ALL", "--security-opt=no-new-privileges", "--user=65534:65534",
                       "--unsetenv-all", "--http-proxy=false", "--log-driver=none", "--cpus=1",
                       "--memory=1073741824", "--memory-swap=1140850688", "--pids-limit=64",
                       f"--mount=type=bind,src={self.root},dst=/src,ro,noexec,nosuid,nodev,bind-nonrecursive"):
            self.assertIn(option, create)
        self.assertEqual(create[create.index(IMAGE) + 1:][:3], ("-I", "-S", "-c"))
        self.assertEqual(self.calls[-1], REMOVE)

    def test_input_and_remote_rejected(self):
        for args in (["run", IMAGE], ["test", IMAGE], ["check", "latest"], ["build", IMAGE, "-o"]):
            with self.assertRaises(batch.Refused):
                batch.main([*args, str(self.root)])
        with patch.object(sys, "platform", "linux"), patch("os.getuid", return_value=1000), \
                patch("os.geteuid", return_value=1000), \
                patch.dict(os.environ, CONTAINER_HOST="remote"):
            with self.assertRaisesRegex(batch.Refused, "remote"):
                batch.main(["build", IMAGE, str(self.root)])
        self.assertFalse(self.calls)

    def test_missing_prerequisites(self):
        self.host["security"]["rootless"] = False
        with self.assertRaises(batch.Refused):
            self.invoke()
        self.host["security"]["rootless"] = True
        self.controllers.remove("cpu")
        with self.assertRaises(batch.Refused):
            self.invoke()
        self.assertEqual([c[0] for c in self.calls], ["info", "info"])

    def test_reject_writable_mount_or_devices_before_start(self):
        for writable, devices in [(True, []), (False, [{}])]:
            self.mount["RW"], self.devices = writable, devices
            with patch.object(batch, "attach") as start, self.assertRaises(batch.Refused):
                self.invoke()
            start.assert_not_called()
            self.assertEqual(self.calls[-1], REMOVE)

    def test_timeout_cleanup(self):
        with patch.object(subprocess, "Popen") as popen, patch("time.monotonic", side_effect=[0, 61]):
            proc = popen.return_value.__enter__.return_value
            proc.poll.return_value = None
            proc.pid = 123
            with open_pipe() as proc.stdout, open_pipe() as proc.stderr:
                self.check_exit(75, "wall time")
            proc.kill.assert_called_once()

    def test_output_cap(self):
        with patch.object(subprocess, "Popen") as popen, patch.object(batch, "LOG_BYTES", 3):
            proc = popen.return_value.__enter__.return_value
            with open_pipe(b"ab") as proc.stdout, open_pipe(b"cd") as proc.stderr:
                self.check_exit(75, "output bytes")

    def test_diagnostics_and_limits_use_process_state(self):
        for code, outcome in [(10, 1), (75, batch.Limited), (78, batch.Refused), (125, batch.Refused)]:
            self.state["ExitCode"] = code
            with patch.object(batch, "attach", return_value=(code, b'{"ok":false}')):
                if code == 10:
                    self.assertEqual(self.invoke()[0], outcome)
                else:
                    with self.assertRaises(outcome):
                        self.invoke()

    def test_refuse_json_status_mismatch(self):
        for code, output in [(0, b'{"ok":false}'), (10, b'{"ok":true}')]:
            self.state["ExitCode"] = code
            with patch.object(batch, "attach", return_value=(code, output)), \
                    self.assertRaisesRegex(batch.Refused, "invalid compiler response"):
                self.invoke()
            self.assertEqual(self.calls[-1], REMOVE)

    def test_cleanup_failure_overrides_success(self):
        def fail_remove(*args):
            result = self.podman(*args)
            if args[0] == "rm":
                raise batch.Refused("podman rm failed")
            return result

        for failure in (None, batch.Limited("wall time")):
            with patch.object(batch, "podman", fail_remove), \
                    patch.object(batch, "attach", return_value=(0, b'{"ok":true}'), side_effect=failure) as start:
                self.check_exit(78, "cleanup unconfirmed for " + CID)
            start.assert_called_once_with(CID)

    def test_effective_limits(self):
        files = {"cpu.max": "100000 100000", "memory.max": str(batch.MEMORY),
                 "memory.swap.max": str(batch.SWAP), "pids.max": str(batch.PIDS)}
        with patch.object(guest, "CGROUP", self.root):
            for name, value in files.items():
                (self.root / name).write_text(value)
            limits = (batch.CPUS, batch.MEMORY, batch.SWAP, batch.PIDS)
            guest.limits(*limits)
            for name, value in files.items():
                (self.root / name).write_text("max")
                with self.assertRaises(ValueError):
                    guest.limits(*limits)
                (self.root / name).write_text(value)
            (self.root / "cpu.max").write_text("200000 100000")
            with self.assertRaises(SystemExit):
                guest.limits(*limits)

    def test_compiler_argv_and_environment(self):
        for op, extra in [("check", []), ("build", ["--release", "-o", "/tmp/result"])]:
            args = batch.policy(op, IMAGE, str(self.root))
            with patch.object(guest, "preflight"), patch.object(guest, "exhausted", return_value=False), \
                    patch.object(guest, "PION", self.root), patch("os.getpid", return_value=1), \
                    patch("signal.signal"), patch("signal.alarm"), patch.object(subprocess, "run") as run:
                run.return_value.returncode = 0
                self.assertEqual(guest.main(args[args.index("-c") + 2:]), 0)
                run.assert_called_once_with(
                    ["/opt/pion/bin/pionc", op, *extra, "--locked", "--offline", "--json", "/src"],
                    env=guest.ENV, cwd="/tmp", stdin=subprocess.DEVNULL)
                self.assertEqual(guest.ENV["PION_CACHE_DIR"], "/tmp/cas")


def open_pipe(data=b""):
    reader, writer = os.pipe()
    with os.fdopen(writer, "wb") as out:
        out.write(data)
    return os.fdopen(reader, "rb")


def smoke_case(image, src, op, expected):
    def contents():
        return {p: p.read_bytes() for p in src.rglob("*") if p.is_file()}

    before = contents()
    proc = subprocess.run([sys.executable, "-I", batch.__file__, op, image, src],
                          stdout=subprocess.PIPE)
    print(op, "exit", proc.returncode, proc.stdout.decode(), flush=True)
    if proc.returncode != expected or json.loads(proc.stdout)["ok"] is not (expected == 0):
        raise SystemExit("unexpected batch result")
    if before != contents():
        raise SystemExit("source changed")
    return json.loads(proc.stdout)


def smoke(image):
    with tempfile.TemporaryDirectory() as outer:
        src = Path(outer).resolve() / "hello"
        (src / "src").mkdir(parents=True)
        (src / "pion.toml").write_text('[package]\nname = "hello"\nversion = "0.1.0"\n')
        code = src / "src/main.pion"
        code.write_text('pub fn main(world : World) -> Int {\n  io_println(world, "hello")\n  0\n}\n')
        for item in [src, *src.rglob("*")]:
            item.chmod(0o755 if item.is_dir() else 0o644)
        smoke_case(image, src, "check", 0)
        smoke_case(image, src, "build", 0)
        code.write_text('pub fn main(world : World) -> Int { "hello" }\n')
        result = smoke_case(image, src, "check", 1)
        if not any(d["code"] == "E_TYPE_MISMATCH" for d in result["diagnostics"]):
            raise SystemExit("missing type diagnostic")


def locked_smoke(plain, snapshot, fixture):
    # Only a trusted local test fixture. Its file:// repository stays outside
    # the bind mount and the two images differ only in their dependency snapshot.
    src = Path(fixture).resolve()
    if not (src / "pion.lock").is_file() or "file://" not in (src / "pion.toml").read_text():
        raise SystemExit("expected a locally locked Git dependency")
    for op in ("check", "build"):
        smoke_case(snapshot, src, op, 0)
        missing = smoke_case(plain, src, op, 1)
        if "--offline" not in json.dumps(missing):
            raise SystemExit("missing offline diagnostic")


if __name__ == "__main__":
    if len(sys.argv) == 4:
        locked_smoke(*sys.argv[1:])
    elif len(sys.argv) == 2:
        smoke(sys.argv[1])
    else:
        unittest.main(verbosity=2)
