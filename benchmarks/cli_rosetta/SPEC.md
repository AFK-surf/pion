# `relman-min`: the program every implementation writes

A small system CLI with the parts such tools need: subcommands and typed
options with an environment fallback, `--json`, a config file written
atomically, a child process whose exit status is passed on, an HTTP(S) API
call with a bearer token, a streamed download, and cleanup on `INT` / `TERM`.

```
relman-min [--json] api <URL> [--token <TOKEN>]   GET URL; TOKEN falls back to $RELMAN_TOKEN
relman-min [--json] download <URL> -o <FILE>      stream the body of URL into FILE
relman-min [--json] config <KEY> [<VALUE>]        print or set KEY in the config file
relman-min [--json] run -- <COMMAND>...           run COMMAND, exit as it did
relman-min -V | --version | -h | --help
```

`--json` is a global flag: accepted before or after the subcommand name (and
before `--`).

## Compared byte for byte (`check.py`)

stdout, the exit code and the files a command writes must be exactly as
below. stderr is only checked to be non-empty where an error is reported:
help, usage and error *texts* differ between argument parsers and are not
compared. `--help` / `-h` must exit 0 with a non-empty stdout.

| Case | Expected |
|---|---|
| `-V`, `--version` | stdout `relman-min 0.1.0\n`, exit 0 |
| usage errors: no arguments; `frob`; `api` without URL; `config` without KEY; `config a b c`; `run` with no command; `--nope` | exit 2, stdout empty, stderr non-empty |
| `api <base>/hello` | stdout is the body (`hello "world"\n`), exit 0 |
| `api <base>/auth --token abc` | `auth=Bearer abc\n` (the server echoes the header) |
| `RELMAN_TOKEN=xyz api <base>/auth` | `auth=Bearer xyz\n`; with `--token abc` too: `auth=Bearer abc\n` |
| `--json api <base>/hello`, `api <base>/hello --json` | `{"status":200,"body":"hello \"world\"\n"}\n`, exit 0 |
| `api <base>/missing` | stdout `not found\n` (the body), exit 1; with `--json`: `{"status":404,"body":"not found\n"}\n`, exit 1 |
| `api http://127.0.0.1:1/` | stdout empty, stderr non-empty, exit 1 |
| `download <base>/blob -o F` | exit 0, stdout empty, `F` holds the 1 MiB body exactly |
| `download <base>/missing -o G` | exit 1, `G` does not exist |
| config, with `RELMAN_MIN_CONFIG=<dir>/sub/config.json` (the directory does not exist yet): `config a 1`, `config b 2`, `config a 3` | each exit 0 with empty stdout; then the file is exactly `{"b":"2","a":"3"}` (no newline): setting a key removes it and appends it |
| `config a` / `--json config a` | `"3"\n`, exit 0 |
| `config zz` | stdout empty, stderr non-empty, exit 1 |
| `config q 'x"y\z'` then `config q` | file ends `,"q":"x\"y\\z"}`; prints `"x\"y\\z"\n` |
| `run -- sh -c 'exit 7'` | exit 7 |
| `run -- sh -c 'echo out; echo err >&2'` | stdout `out\n`, exit 0 (stdio inherited) |
| `run -- /nonexistent/program` | exit 1, stderr non-empty |
| `run -- sh -c 'echo $$ > P; exec sleep 30'`, then `TERM` to relman-min | exit 143 and the child is gone; `INT` instead: exit 130 |
| config file that exists but cannot be read (mode `0200`, not as root) | non-zero exit, stderr non-empty, the file unchanged |
| files beside the targets named `f.bin.part`, `f.bin.tmp`, `.f.bin.part`, `f.bin.0.part`, `.config.json.tmp`, `config.json.tmp`, `config.json.part`, `config.json.0.tmp`, then a `download` and a `config` write | each still holds what it held; nothing else is left beside the targets |
| a config of 300 keys written with whitespace (`"k" : "v"` on separate lines): read a key, then set a new one | the value printed; the file then holds the 300 keys in order plus the new one |
| two `config` writes at once (3 rounds) | both exit 0; the file is one valid object with every earlier key and at least one of the two new ones |
| a config that is not a JSON object of strings (`{"a": `, `["a", "b"]`, `{"a":"1"} trailing`), then a write | non-zero exit, stderr non-empty, the file unchanged |
| a config with a value that is not a string (`18446744073709551615`, `9007199254740993.0`, `0.123456789012345678901`), then setting another key | either that value is kept byte for byte, or a non-zero exit with the file unchanged |
| `download` whose last step fails (the target is a non-empty directory) | non-zero exit, the directory as it was, nothing left beside it |

`check.py` is the definition of "the same program": the implementations are claimed to be equivalent in what it checks and in nothing else.
The four Pion implementations differ only in argument parsing and, in `pion_small`, the fetch configuration: `pion_same.py` checks that every other function is the same text in all four (run by `tests/e2e/cli_examples`).
Behaviour outside it (a config larger than a megabyte, other signals) may differ between them.

Without `RELMAN_MIN_CONFIG` the file is `<user config dir>/relman-min/config.json`
(not exercised by the checks). The config file is written atomically: a
new temporary file created exclusively in the same directory, then renamed
over it; the download the same way beside its target. On `INT` / `TERM` the
child's process group (it runs in its own) gets `TERM` and relman-min exits
`128 + signal`.

## Measured (`run.py`, results in `RESULTS.md`)

Only an implementation that passes every check above is measured.

1. Size of the stripped executable, and of three reference programs per
   toolchain: `hello` (print a line), `hello + args` (the same parser, one
   option), `hello + https` (one HTTPS GET).
2. Start-up: `--version` and `--help`, 1000 runs each, median and minimum
   (`launch.c`, which fails the measurement if any run exits non-zero); on
   Linux also `strace -c -f` system call counts.
3. Peak RSS: `--version` (median of the 1000 runs, and the maximum), and
   `download` of 100 MiB from a local server (5 runs, the median time and the
   median peak RSS; every run must leave the whole file). Every implementation downloads the same way: written as it
   arrives, closed and checked for errors, no `fsync` — except that the two
   Rust implementations and Zig cannot check the close: Rust's `File`
   closes when it is dropped and ignores a close error, and Zig's
   `File.close` returns nothing, so they check the writes (and, where they
   buffer, the flush: Rust + lexopt and Zig) only. A download whose last step fails (the target is a
   directory) leaves no temporary file behind, in every implementation.
4. Build time: cold (empty build cache, dependencies already downloaded), and
   with the warm cache after a one-line edit that changes what `--version`
   prints (the program name, a string literal in the source of every
   implementation; the rebuilt binary must print `relman-mini 0.1.0`), and
   after appending a comment line. For the Pion programs, which print
   `pkg_version()`, also after changing only the version line of
   `pion.toml` (reported apart, not compared across languages).
5. Distribution: targets from one command, extra tools needed, dynamic
   dependencies and the glibc floor (`cross.py`).
6. Source lines and dependencies, counted the same way for every language:
   - lines: the implementation's own source files, tests excluded (none of
     them has any), not counting blank lines and lines that hold only a
     comment (`//`, `///`, `/* ... */`, `#!`);
   - dependencies: third-party packages only, `direct / total` — what the
     manifest names (`pion.toml` entries that are not `std = true`,
     `Cargo.toml`, `go.mod`) and the whole resolved graph. A standard
     library is never counted (Pion's `std = true` packages are reported
     next to the count); C's libcurl is a system library, counted as 1.
