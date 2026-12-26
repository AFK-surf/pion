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

## What `check.py` compares

Each case checks what its row says, and nothing else. "Exactly" means byte
for byte. "As JSON" means the file is parsed with Python's `json.loads` and
compared as data, so its spacing is free (a key given twice is not
refused there: the last one counts). "Strictly as JSON" means it is parsed
as one JSON object of UTF-8 text with no key twice, no lone surrogate and
numbers kept as their text (`strict_json`). Where a row does not name
stdout or stderr, they are not looked at; stderr is only ever checked for
being non-empty, since help, usage and error texts differ between argument
parsers.

| Case | What is checked |
|---|---|
| `-V`, `--version` | exit 0, stdout exactly `relman-min 0.1.0\n` |
| `-h`, `--help` | exit 0, stdout not empty (its text is not compared) |
| usage errors: no arguments; `frob`; `api` without URL; `config` without KEY; `config a b c`; `run` with no command; `--nope` | exit 2, stdout exactly empty, stderr not empty |
| `api <base>/hello` | exit 0, stdout exactly the body (`hello "world"\n`) |
| `api <base>/auth --token abc` | exit 0, stdout exactly `auth=Bearer abc\n` (the server echoes the header) |
| `RELMAN_TOKEN=xyz api <base>/auth` | exit 0, stdout exactly `auth=Bearer xyz\n`; with `--token abc` too: `auth=Bearer abc\n` |
| `--json api <base>/hello`, `api <base>/hello --json` | exit 0, stdout exactly `{"status":200,"body":"hello \"world\"\n"}\n` |
| `api <base>/missing` | exit 1, stdout exactly `not found\n` (the body); with `--json`: exactly `{"status":404,"body":"not found\n"}\n` |
| `api http://127.0.0.1:1/` | exit 1, stdout exactly empty, stderr not empty |
| `download <base>/blob -o F` | exit 0, stdout exactly empty, `F` exactly the 1 MiB body |
| `download <base>/missing -o G` | exit 1, `G` does not exist |
| config, with `RELMAN_MIN_CONFIG=<dir>/sub/config.json` (the directory does not exist yet): `config a 1`, `config b 2`, `config a 3` | each exit 0 with stdout exactly empty; then the file is exactly `{"b":"2","a":"3"}` (no newline): setting a key removes it and appends it |
| `config a` / `--json config a` | exit 0, stdout exactly `"3"\n` |
| `config zz` | exit 1, stdout exactly empty, stderr not empty |
| `config q 'x"y\z'` then `config q` | exit 0 with stdout exactly empty; the file exactly `{"b":"2","a":"3","q":"x\"y\\z"}`; then exit 0, stdout exactly `"x\"y\\z"\n` |
| `run -- sh -c 'exit 7'` | exit 7 |
| `run -- sh -c 'echo out; echo err >&2'` | exit 0, stdout exactly `out\n` (stdio inherited) |
| `run -- /nonexistent/program` | exit 1, stderr not empty |
| `run -- sh -c 'echo $$ > P; exec sleep 30'`, then `TERM` to relman-min | exit 143 and the child gone within 2 s; `INT` instead: exit 130 |
| config file that exists but cannot be read (mode `0200`, not as root) | non-zero exit, stderr not empty, the file exactly as it was |
| files beside the targets named `f.bin.part`, `f.bin.tmp`, `.f.bin.part`, `f.bin.0.part`, `.config.json.tmp`, `config.json.tmp`, `config.json.part`, `config.json.0.tmp`, then a `download` and a `config` write | both exit 0 with stdout exactly empty; each of those files exactly as it was; the directory holds exactly them and the two targets |
| a config of 300 keys written with whitespace (`"k" : "v"` on separate lines): read a key, then set a new one | the read: exit 0, stdout exactly `"vk150"\n`; the write: exit 0, stdout exactly empty, and the file, as JSON, the 300 keys with their values in order, then the new one |
| two `config` writes at once (3 rounds) | both exit 0; the file, as JSON, holds every key and value it held before, at least one of the two new keys with its value, and no other key; after the rounds nothing else is beside it |
| a config with `\u0000` inside a value, then setting another key | either refused (non-zero exit, stderr not empty, the file exactly as it was), or the file, strictly as JSON, is exactly that value whole and the new key |
| a config that is not a JSON object of strings (`{"a": `, `["a", "b"]`, `{"a":"1"} trailing`), then a write | non-zero exit, stderr not empty, the file exactly as it was |
| a config with a value that is not a string (`18446744073709551615`, `9007199254740993.0`, `0.123456789012345678901`), then setting another key | either refused (as above), or the file, strictly as JSON, holds exactly the two keys, the new value, and that number with the same text as before |
| a value that is not UTF-8; a key that is not UTF-8 and would become the name of a key already there | either refused (as above), or the file, strictly as JSON, holds every earlier key with its value plus exactly one new key holding a string (for the value case the new key is the one given; for the key case the value is the one given) |
| `download` whose last step fails (the target is a directory holding one file) | exit 1, the directory still lists only that file, nothing else beside it |

`check.py` is the definition of "the same program": the implementations are claimed to be equivalent in what it checks and in nothing else.
The five Pion implementations differ only in argument parsing and, in `pion_small`, the fetch configuration: `pion_same.py` checks that every other function is the same text in all five (run by `tests/e2e/cli_examples`).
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
