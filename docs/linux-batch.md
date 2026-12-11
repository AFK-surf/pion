# Disposable Linux checks and builds

Use [pion-batch.py](../scripts/pion-batch.py) from a **trusted tools checkout** when a batch job only needs diagnostics or confirmation that a package builds.
Each invocation creates one local rootless Podman container.
The normal Pion CLI, installation and CI require no container engine.

## Prepare the runner

- Use a dedicated non-root Linux account with a standard systemd user service, cgroup v2, delegated `cpu`, `memory` and `pids` controllers, and kernel swap accounting.
  The script checks the delegation in `/sys/fs/cgroup/user.slice/user-UID.slice/user@UID.service/cgroup.controllers`.
  The container independently checks the limits the kernel actually applied.
- Use the system Python 3.10+ and local `/usr/bin/podman` (tested with 5.4.2).
  Use trusted runtime configuration with no extra mounts, hooks, injected secrets or remote connections.
  The wrapper forces local mode, refuses `CONTAINER_HOST` and `CONTAINER_CONNECTION`, and passes only a fixed search path, the account home and runtime directory to Podman.
- Provision a trusted, secret-free, native Linux image **before** accepting jobs.
  Install Python 3.10+ at `/usr/bin/python3`, a shell, native compiler, linker and their prerequisites, and the matching [release toolchain](../scripts/package-release.sh) under `/opt/pion` (`bin/pionc`, `bin/qbe`, `lib/libpionrt.a`, `share/pion/runtime`, `share/pion/std`).
  Make these readable and tools executable by UID/GID 65534.
  Leave `/tmp` empty and omit image volumes.
  Record the approved local image ID from `podman --remote=false image inspect --format '{{.Id}}' <approved-local-image>`.
  Supply all 64 lowercase hex digits. The operator selects this ID from trusted records.
  Pinning identifies bytes and does not establish their provenance.
- Stage an immutable, dedicated, secret-free directory with `pion.toml` at its root and **all** relative path dependencies inside it.
  Use plain directories and single-link regular files, readable by the mapped container user.
  Exclude Git metadata, credentials, caches, special files, links and nested mounts.
  Use a canonical absolute path without commas, double quotes or control characters.
  Keep its parents under operator control and the tree unchanged throughout the job.
  Never run the copy of the wrapper or other scripts from a submission.

## Offline inputs

The standard library comes from the image.
For Git dependencies, supply the matching `pion.lock` with the input.
In a separate trusted preparation environment, populate a fresh `PION_CACHE_DIR` with the matching compiler's `pionc fetch --locked` on the reviewed dependency graph.
Verify the selected revisions and contents, then include only the approved `git/checkouts/` and, if applicable, `git/sparse/` trees **with their sibling `<rev>.ro` seals** at `/opt/pion/git/{checkouts,sparse}/` in the image.
Preserve file modes. Exclude bare mirrors, configuration, pins and credentials.
Pin the resulting image ID.
The launcher copies these trees to a fresh `/tmp/cas/git/` so locks and cache updates are private to one job.
Allow room for this copy within the temporary space budget.
A missing revision requires a new approved snapshot. There is no online retry or host cache mount.

## Run from the trusted checkout

With `IMAGE_ID` and `SOURCE_DIR` set by the operator, choose one invocation per job.

```sh
/usr/bin/python3 -I scripts/pion-batch.py check "$IMAGE_ID" "$SOURCE_DIR"
/usr/bin/python3 -I scripts/pion-batch.py build "$IMAGE_ID" "$SOURCE_DIR"
```

Only `check --locked --offline --json /src` and `build --release -o /tmp/result --locked --offline --json /src` are supported.
The wrapper accepts no extra flags, never runs the resulting program or its tests, and exports no artifacts.
Compilation can invoke native tools such as a C compiler and linker.
The build path in JSON refers to a discarded guest file.
Treat the JSON and all file names, paths, diagnostics and suggested edits in it as untrusted data.

| Exit | Interpretation |
| --- | --- |
| 0 | Compiler success, with JSON on stdout |
| 1 | Compiler failure, with JSON on stdout |
| 75 | Wall time or combined output exceeded, or the guest reported resource exhaustion |
| 78 | Refused configuration, runner failure, inconsistent result, or unconfirmed cleanup |

Classify by exit status. A tool can report an ordinary failure if a transient limit leaves no observable event, for example after temporary files have been removed.
Podman errors never cause local compilation.
The host removes the container by its full ID on success, failure, timeout or interruption.
It requests [immediate forced removal](https://docs.podman.io/en/v5.4.2/markdown/podman-rm.1.html) with `--time=0`.
Unconfirmed cleanup takes precedence over both success and limit reports.
After host loss or a failed removal, the operator should reconcile remaining containers before accepting more jobs.

## Bounds and trust

The [guest launcher](../scripts/pion-batch-guest.py) runs as PID 1.
The host rejects added devices before startup.
Before compilation the launcher checks the non-root identity, empty capability sets, seccomp filter mode, no-new-privileges, network interfaces, private cgroup, mounts, staged files and toolchain.
The image and source are read-only. The non-recursive source bind must also have `noexec,nosuid,nodev`.
The only workspace for temporary files, CAS and outputs is a 256 MiB `noexec,nosuid,nodev` tmpfs.
The guest has no external network, host credentials, control socket, host environment or writable host directory.

The fixed example budgets are 1 CPU, 1 GiB memory, 64 MiB swap, 64 tasks, 60 seconds from start/attach and 1 MiB of combined stdout and stderr.
[Podman](https://docs.podman.io/en/v5.4.2/markdown/podman-run.1.html) takes memory plus swap for `--memory-swap`.
The launcher checks [cgroup v2](https://docs.kernel.org/admin-guide/cgroup-v2.html) `memory.max` and `memory.swap.max` separately, as well as `cpu.max` and `pids.max`.
Podman container logging is disabled. The host counts both streams, retains only stdout, and limits individual administrative commands to 10 seconds each outside the compile budget.
Limit concurrent jobs and staged input size at the scheduler.

[`--locked` and `--offline`](../SPEC.md) constrain Git resolution.
Native inputs such as `c_sources` and link options still involve external tools.
Treat the entire compilation as untrusted work.
Rootless containers share the host kernel. Use a separate disposable VM for strong multi-tenant isolation.

## Verification

```sh
/usr/bin/python3 -I -B scripts/test-pion-batch.py
/usr/bin/python3 -I scripts/test-pion-batch.py "$IMAGE_ID"
/usr/bin/python3 -I scripts/test-pion-batch.py "$IMAGE_ID" "$SNAPSHOT_ID" "$LOCKED_FIXTURE"
```

The Linux gate runs only the first command, which uses test doubles and simulates timeouts and output limits without Podman.
The second requires a real runner, checks and builds a small package, checks a normal type error, and verifies that source files are unchanged.

The third command exercises offline dependency resolution with a **trusted local test fixture**.
Prepare a small app that imports a library from a separate local Git repository via `file://` and pins its full revision.
In an empty cache use the matching trusted compiler's `pionc fetch` to create the app's lock, then verify it with `pionc fetch --locked --offline`.
Set `LOCKED_FIXTURE` to the app directory including `pion.lock`, keeping the repository and cache outside it.
Use a clean toolchain image for `IMAGE_ID` and a second image with the same toolchain plus the reviewed checkout and its `.ro` seal for `SNAPSHOT_ID`.
Both check and build must succeed with the snapshot and report an offline error without it.
The smoke tests read the fixtures on the host to compare their contents before and after each invocation.
Use them only on your own small, plain test files.
