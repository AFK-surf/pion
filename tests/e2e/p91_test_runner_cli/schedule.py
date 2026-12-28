"""Exercise cold and learned dispatch through the native runner."""
import json
import os
from pathlib import Path
import subprocess
import sys

compiler, package, temp = sys.argv[1:]
package = Path(package)
temp = Path(temp)
events = temp / "schedule.events"


def run(jobs, expected_status):
    result = subprocess.run(
        [compiler, "test", "--no-test-cache", "--jobs", str(jobs), "--json", "--events", str(events), str(package)],
        capture_output=True,
        timeout=60,
    )
    assert result.returncode == expected_status, (result.returncode, result.stdout, result.stderr)
    rows = [json.loads(line) for line in events.read_bytes().splitlines()]
    starts = [r["indices"] for r in rows if r["event"] == "unit_start" and r["phase"] == "run"]
    assert sorted(starts) == [list(range(i, 1100, 64)) for i in range(64)]
    return result.stdout, starts[0][0], rows[-1]


profile, = (Path(os.environ["PION_CACHE_DIR"]) / "test-schedule").iterdir()
profile.unlink()
cold, first, _ = run(4, 0)
assert first < 4
key, values = profile.read_bytes().split(b"\n")
assert len(values.split(b",")) == 64

# No sleep or wall-clock assertion. All of the first four queued units
# have a high weight, so one must publish the first unit_start.
forced = key + b"\n" + b",".join([b"1"] * 60 + [b"1000"] * 4)
profile.write_bytes(forced)
warm, first, _ = run(4, 0)
assert first >= 60
assert cold == warm == (temp / "bcap_j1.json").read_bytes()

# Change only bodies. Batch 63's second test sees its predecessor and
# recovers in isolation; batch 62's second test always fails.
lib = package / "src" / "lib.pion"
lib.write_text(lib.read_text() + "\npub let shared : Array[Int] = [0]\n")
tests = package / "src" / "cap_test.pion"
source = tests.read_text()
for i, body in [(63, "shared[0] = 1"), (127, 'debug_assert(shared[0] == 0, "dirty")'),
                (126, 'panic("always fails")')]:
    old = f'debug_assert(id({i}) == {i}, "ok")'
    assert source.count(old) == 1
    source = source.replace(old, body)
tests.write_text(source)
serial, _, _ = run(1, 1)
profile.write_bytes(forced)
parallel, first, summary = run(4, 1)
assert first >= 60 and serial == parallel
assert summary["failed"] == 1 and summary["isolated_reruns"] == 2, summary
report = json.loads(parallel)
assert [t["name"] for t in report["tests"] if not t["ok"]] == ["sel_0126"]
recovered = report["tests"][127]
assert recovered["isolated_rerun"] and recovered["batch_prior"] == ["sel_0063"], recovered

# A package of a few batches learns its order too: 70 tests, 5 batches.
small = temp / "schedule_small"
(small / "src").mkdir(parents=True)
(small / "pion.toml").write_text('[package]\nname = "schedule_small"\nversion = "0.1.0"\n')
(small / "src" / "lib.pion").write_text("pub fn id(x : Int) -> Int { x }\n")
(small / "src" / "lib_test.pion").write_text(
    "".join(f'test "s{i}" {{ debug_assert(id({i}) == {i}) }}\n' for i in range(70)))
before = set(profile.parent.iterdir())


def run_small():
    result = subprocess.run(
        [compiler, "test", "--no-test-cache", "--jobs", "2", "--json", "--events", str(events), str(small)],
        capture_output=True, timeout=60)
    assert result.returncode == 0, (result.stdout, result.stderr)
    rows = [json.loads(line) for line in events.read_bytes().splitlines()]
    starts = [r["indices"] for r in rows if r["event"] == "unit_start" and r["phase"] == "run"]
    assert sorted(starts) == [list(range(i, 70, 5)) for i in range(5)], starts
    return result.stdout, starts[0][0]


cold, first = run_small()
assert first < 2, first
small_profile, = set(profile.parent.iterdir()) - before
key, values = small_profile.read_bytes().split(b"\n")
assert len(values.split(b",")) == 5
small_profile.write_bytes(key + b"\n1,1,1,1000,1000")
warm, first = run_small()
assert first >= 3, first
assert cold == warm

# Units of a whole workspace share one order: with two workers, one of the two
# heavy units starts first, though their packages are the smallest. Each is the
# only unit of its package, so it proves that such a package keeps history too.
ws = temp / "schedule_ws"
counts = {"a_big": 40, "y_slow": 2, "z_slow": 2}
for name, count in counts.items():
    (ws / name / "src").mkdir(parents=True)
    (ws / name / "pion.toml").write_text(f'[package]\nname = "{name}"\nversion = "0.1.0"\n')
    (ws / name / "src" / "lib.pion").write_text("pub fn id(x : Int) -> Int { x }\n")
    (ws / name / "src" / "lib_test.pion").write_text(
        "".join(f'test "w{i}" {{ debug_assert(id({i}) == {i}) }}\n' for i in range(count)))
(ws / "pion.toml").write_text('[workspace]\nmembers = ["a_big", "y_slow", "z_slow"]\n')
before = set(profile.parent.iterdir())


def run_ws():
    result = subprocess.run(
        [compiler, "test", "--no-test-cache", "--jobs", "2", "--json", "--events", str(events), str(ws)],
        capture_output=True, timeout=60)
    assert result.returncode == 0, (result.stdout, result.stderr)
    rows = [json.loads(line) for line in events.read_bytes().splitlines()]
    starts = [r["pkg"] for r in rows if r["event"] == "unit_start" and r["phase"] == "run"]
    assert len(starts) == 5, starts
    return result.stdout, starts


cold, _ = run_ws()
profiles = set(profile.parent.iterdir()) - before
assert len(profiles) == 3, profiles
for path in profiles:
    key, values = path.read_bytes().split(b"\n")
    path.write_bytes(key + b"\n" + (b"1,1,1" if values.count(b",") == 2 else b"1000"))
warm, starts = run_ws()
assert "slow" in starts[0], starts
assert cold == warm
# A damaged history counts as none.
for path in profiles:
    path.write_bytes(path.read_bytes().split(b"\n")[0] + b"\nx")
assert run_ws()[0] == cold
