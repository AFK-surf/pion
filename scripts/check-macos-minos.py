#!/usr/bin/env python3
"""Check the deployment version of each Mach-O executable and archive member."""
from itertools import zip_longest
import re
import subprocess
import sys


def version(s):
    if not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", s):
        raise ValueError(f"invalid version {s!r}")
    major, minor, patch = (list(map(int, s.split("."))) + [0])[:3]
    if not (0 < major <= 65535 and minor <= 255 and patch <= 255):
        raise ValueError(f"invalid version {s!r}")
    return major, minor, patch


def check_object(name, commands, limit):
    builds = [cmd for cmd in commands.split("Load command ")
              if re.search(r"(?m)^[ \t]*cmd LC_BUILD_VERSION$", cmd)]
    if len(builds) != 1:
        raise ValueError(f"{name}: expected one LC_BUILD_VERSION, found {len(builds)} (minos unknown)")
    platforms = re.findall(r"(?m)^[ \t]*platform[ \t]+(\S+)$", builds[0])
    values = re.findall(r"(?m)^[ \t]*minos[ \t]+(\S+)$", builds[0])
    if len(values) != 1:
        raise ValueError(f"{name}: expected one minos, found {values}")
    label = f"{name}: minos {values[0]}"
    if platforms not in (["1"], ["MACOS"]):
        raise ValueError(f"{label}, expected macOS platform, found {platforms}")
    try:
        actual = version(values[0])
    except ValueError as e:
        raise ValueError(f"{label}: {e}") from e
    if actual > version(limit):
        raise ValueError(f"{label} exceeds {limit}")
    print(f"{label} <= {limit}")


def check(path, limit):
    # ar is the independent inventory: otool may omit a malformed member.
    # Keep order and duplicates; two objects can have the same basename.
    names = [path]
    if path.endswith(".a"):
        members = subprocess.check_output(["ar", "-t", path], text=True).splitlines()
        names = [f"{path}({m})" for m in members if not re.fullmatch(r"__\.SYMDEF(_64)?( SORTED)?", m)]
        if not names:
            raise ValueError(f"{path}: empty archive")
    output = subprocess.check_output(["otool", "-l", path], text=True)
    parts = re.split(r"(?m)^(\S.*):$", output)[1:]
    for name, header, commands in zip_longest(names, parts[::2], parts[1::2]):
        if name != header:
            raise ValueError(f"{path}: expected {name}, got {header} (minos unknown)")
        check_object(name, commands, limit)


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit("usage: check-macos-minos.py MAX FILE ...")
    try:
        for path in sys.argv[2:]:
            check(path, sys.argv[1])
    except (ValueError, OSError, subprocess.CalledProcessError) as e:
        sys.exit(f"FAIL: {e}")
