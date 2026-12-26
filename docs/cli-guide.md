# Writing a command-line tool in Pion

This guide is for people (and agents) writing a CLI in Pion: a program that parses arguments, prints results, touches files, runs other programs, talks HTTP and exits with a meaningful code.
Each section has up to four parts:

- **What to use**: the APIs, with the reasons behind the choice.
- **Example**: a test in [`examples/cli-guide`](../examples/cli-guide) that runs the real executable, for §1–§7 and §9 (§8's is the `--version` check of §1). The test names start with the section number (`pionc test examples/cli-guide --filter "§5"`). §10's example is a script run by hand, not a test.
- **In relman**: where [`examples/relman`](../examples/relman), a complete CLI built this way, does the same thing.
- **Pitfalls**: what tripped people up while building those two programs.

`pionc docs <name>` prints any signature quoted here (`pionc docs proc::start`, `pionc docs fs`), and `pionc docs std` lists the standard library.
Appendix A says where the numbers come from.

## 1. Project layout

**What to use.**
`pionc init --template cli <name>` gives a package with `src/main.pion`, `main_test.pion` and a `pion.toml`; its `--version` prints `[package] version` through `let VERSION : String = pkg_version()` (§8).
Standard-library packages are dependencies like any other, marked `std = true` (`os = { std = true }`): they ship with `pionc`, resolve offline and are never pinned in `pion.lock`.
Registry packages come from `pionc add cli`, which writes the tag and version into `pion.toml` and the exact revision into `pion.lock`.
Put this in `pion.toml` so that `pionc test` builds the executable first and the tests can run it:

<!-- snippet: examples/cli-guide/pion.toml#build-bin -->
```toml
[test]
build_bin = true
```

When the program grows, keep `main.pion` a thin `World` shell and move parsing, formatting and decisions into a package with no `World` (relman's `packages/relcore`): those functions are tested directly, without starting a process.

**Example.** `examples/cli-guide/pion.toml`.

**In relman.** `examples/relman/pion.toml`; the pure core is `packages/relcore`, the shell is `src/main.pion`.

**Pitfalls.**
- The `cli` template parses arguments by hand, with the standard library only (no download, the smallest program); its `README.md` says when to move to `cli_lex`, `argp` or `cli` (`pionc add argp`).
- A sub-package marked `[no_io]` cannot import a package that takes `World`; split pure code from code that does I/O before you split packages.

## 2. Arguments: `cli_lex`, `argp` or `cli`

**What to use.**
Three registry packages cover argument parsing, from the smallest to the most complete:
- `cli_lex` only splits the words: options and values one at a time, everything else is your code.
- `argp` takes fixed options and one level of subcommands, declared once as data: help, version, usage errors (exit 2), environment fallbacks and defaults come from the declaration.
- `cli` adds what `argp` leaves out: nested subcommands, constraints between arguments, shell completion and generated docs.


<!-- results: linux: pion (cli 0.3.1); pion (cli_lex); pion (hand-written args) -->
| | `cli` | `cli_lex` |
|---|---|---|
| Model | declarative, after Rust `clap`: `Command`, typed `Flag` / `Opt[T]` / `Multi[T]` | a lexer, after Rust `lexopt`: `next()` hands out one option or value at a time |
| You get | generated `--help` / `--version`, usage errors with exit code 2, environment fallback (`.env("NAME")`), subcommands, shell completion | exactly the parsing; usage text, fallbacks and checks are your code |
| Same program ([cli_rosetta](../benchmarks/cli_rosetta), Linux x86_64, stripped) | 230 lines, 281.3 KB | 243 lines, 227.9 KB (hand-written parser: 256 lines, 219.7 KB) |

Use `cli_lex` when you want to write the parsing yourself and only need the words split.
Use `argp` when the command line is fixed options plus at most one level of subcommands.
Use `cli` when it needs nested subcommands, constraints between arguments, shell completion or generated docs.
`--version` start-up time shows no measurable difference between `cli` and `cli_lex` (measured together on an idle machine); `argp` has no measurement of the same kind.
Over hand-written parsing, on the same program measured on one machine, `cli_lex` adds 4.1 KB, `argp` 0.1.0 20.5 KB and `cli` 61.6 KB (`--release --strip`, Linux x86_64, GNU ld 2.44: [`benchmarks/results/cli-rosetta-pion.linux-x86_64.json`](../benchmarks/results/cli-rosetta-pion.linux-x86_64.json), [cli_rosetta](../benchmarks/cli_rosetta/RESULTS.md) "Added later: `argp` 0.1.0").
GNU ld rounds each to 4 KB pages, so a row moves by a page between machines: `cli_lex` is +8.2 KB in the table above, measured on another machine.

With `argp`, the command line is one declaration that the program reads by name:

<!-- snippet: examples/cli-guide/src/main.pion#argp -->
```pion
/// `guide argp`: the `greet` command line through `argp`, declared once as
/// data; parsing, help and usage errors all come from it.
fn argp_spec() -> argp::Spec {
  argp::build("guide argp")
  .opt("name", "n", "NAME", "Who to greet").env("GUIDE_NAME").default("world")
  .flag("shout", "", "Upper case, with an exclamation mark")
  .done()
}

fn argp_main(w : World, argv : Array[String]) -> Int {
  let m = match argp::parse(argp_spec(), argv, fn(k : String) -> Option[String] { env_get(w, k) }) {
    Ok(m) => m
    Err(e) => {
      // help and version: exit 0 on stdout; usage errors: exit 2 on stderr
      let s = e.text + "\n"
      let _ = if e.to_stdout { os::stdout_write_str(w, s) } else { os::stderr_write_str(w, s) }
      return e.code
    }
  }
  say(w, false, greeting(m.str("name").unwrap_or("world"), m.flag("shout")))
}
```

Check the declaration in a unit test, `argp::check(argp_spec())` (`§2 the argp declaration is valid`): `argp::parse` does not check it, so a release build links none of the check, and given a declaration `check` rejects, `parse` may misbehave.

With `cli`, declare the arguments once as top-level `let`s:

<!-- snippet: examples/cli-guide/src/main.pion#k-name -->
```pion
let K_NAME : cli::Opt[String] = cli::Opt::string("name").long("name").short('n').env("GUIDE_NAME").help("Who to greet")
```

and read them back from the matches by the same value:

<!-- snippet: examples/cli-guide/src/main.pion#parse -->
```pion
let m = match app().try_parse_argv_with(argv, fn(k : String) -> Option[String] { env_get(w, k) }) {
  Ok(m) => m
  Err(f) => {
    // --help and --version are "errors" that go to stdout with exit code 0.
    let s = f.message(cli::HelpStyle::plain(100)) + "\n"
    let _ = if f.use_stderr() { os::stderr_write_str(w, s) } else { os::stdout_write_str(w, s) }
    return f.exit_code()
  }
}
let j = m.flag(K_JSON)
match m.subcommand() {
  Some(("greet", s)) => say(w, j, greeting(s.one(K_NAME).unwrap_or("world"), s.flag(K_SHOUT)))
  ...
}
```

**Example.**
`§2 cli, cli_lex and argp read the same command line the same way` runs `guide greet …` (`cli`), `guide lex …` (`cli_lex`) and `guide argp …` (`argp`) on the same seven command lines and requires the same output, including the environment fallback.
`§2 usage errors: exit 2, the reason on stderr, nothing on stdout` covers unknown options, missing values and extra words for all three, and an unknown subcommand for `cli` (`guide lex` and `guide argp` have none).

**In relman.** `packages/relcore/src/app.pion` declares the whole command tree; `decide` turns the matches into an `Action`.

**Pitfalls.**
- `cli` builders are values: `cmd.about("x")` on its own line returns a new command and changes nothing. `pionc lint` reports it (`L_UNUSED_RESULT`); write `cmd = cmd.about("x")` or chain the calls.
- `cli` treats a word starting with `-` after an option as the next option, not its value: `--name -x` is a usage error, as in `clap`. Opt in with `.allow_hyphen_values(true)`. `cli_lex`'s `value()` takes whatever word comes next. `argp` takes `-` alone, and `-` or `-.` followed by a digit, as a value (`--name -1`), and any other word starting with `-` as a missing value (`--name -x`). The §2 test pins all three.
- A positional `Multi` needs `.last(true)` to collect everything after `--` (relman's `run -- <command>…`).
- Declare each key once, as a top-level `let` (`K_NAME` above), and read with that value. A key built again where it is read, `m.one(cli::Opt::string("naem"))`, compiles (`pionc check` reports nothing) and panics on every run that reaches it, given the option or not: `cli: mismatch between definition and access: argument id 'naem' is not defined`, exit 134.
- `argp` reads values by name, with the same risk: `m.str("naem")` compiles and stops the program where it runs, naming the argument; `argp::check` checks the declaration, not the names the program reads.

## 3. Output

**What to use.**
Results go to stdout, everything else (errors, warnings, progress) to stderr, so that `tool | jq` and `tool > file` work.
Offer `--json` for results and print errors as a JSON object on stderr under the same flag: the one error line the program itself prints for a failure is a JSON object (a command it runs writes to the same stderr, and a usage error is text, see §7).
Write with `os::stdout_write_str` / `os::stderr_write_str`: they report a closed reader as an `IoError` of kind `BrokenPipe`, which a CLI should treat as success (`tool | head -1`).

Color only when the stream is a terminal and the user has not said otherwise.
The `ansi` package decides from everything the conventions look at: whether the stream is a terminal (`term::is_terminal`), `NO_COLOR`, `CLICOLOR_FORCE`, `FORCE_COLOR`, `TERM=dumb`, a `--color` argument and, on Windows, whether the console takes escape codes (`term::enable_vt_output`).
Decide per stream: stdout can be a pipe while stderr is a terminal.

<!-- snippet: examples/cli-guide/src/main.pion#color-level -->
```pion
fn color_level(w : World, fd : Int) -> ansi::ColorLevel {
  let mut env = ansi::ColorEnv::new(term::is_terminal(w, fd)).args(world_args(w))
  if os::is_windows() {
    env = env.windows(0, term::enable_vt_output(w, fd))
  }
  for name in ansi::color_env_vars() {
    match env_get(w, name) {
      Some(v) => env = env.var(name, v)
      None => ()
    }
  }
  ansi::detect_level(env)
}
```

Pass text that came from outside (file names, server messages) through `ansi::sanitize` before printing it to a terminal.
Draw progress (`progress`) only on a terminal that is not `dumb`, and never with `--json`; tables come from the `table` package.

**Example.**
`§3 --json: results on stdout, errors on stderr, both JSON`;
`§3 color: never into a pipe, CLICOLOR_FORCE forces it, NO_COLOR wins` (and the error prefix follows stderr's own setting);
`§3 a reader that goes away is not an error: exit 0, stderr empty` pipes 4 MiB into `head -c 10`.

**In relman.** `fail` and `color_level` in `src/main.pion`; the download spinner in `cmd_get`; `ls` as a table in `relcore/src/format.pion`.

**Pitfalls.**
- `table::add_row` takes plain text: give colored cells as `Cell::new(text).style(...)` (relman's `ls`), not text with escape codes in it, which is measured and shown literally.
- Two registry packages of the same name from different revisions are both linked in; `pionc check` warns `W_DUPLICATE_PACKAGE` and pairs each `sources[i]` with a shortest dependency chain in `paths[i]` (e.g. `app -> glass -> view`). Pin the shared ones at the top level (or depend on releases cut from one commit), and see what each copy costs with `pionc diag native-size`.
- Padding colored text by its length counts the escape codes; pad by the plain text (`cmd_list` in the example).
- On Windows, a console shows non-ASCII text correctly when it is written with `os::stdout_write_str` / `os::stderr_write_str`, which hand a console its text through `WriteConsoleW`; the built-ins `io_print`, `io_println` and `io_eprintln` write the UTF-8 bytes through the C runtime, and the console shows them in its own code page.

## 4. Files

**What to use.** `std/fs`, whose functions return `Result[_, ioerr::IoError]` with a kind to branch on.

- Configuration and state: `fs::write_atomic` (temporary file in the same directory, flushed, renamed over the target, directory flushed): a reader sees the old file or the new one.
  For several steps under one decision, `atomic_create` → `write_all` → `atomic_commit` / `atomic_abort`.
- Read-modify-write by several processes: take `fs::lock` on a separate lock file (`<path>.lock`) around the read and the write; `try_lock` when you would rather fail than wait.
- Directories: `create_dir_all`; `remove_all` (does not follow links, removes read-only entries); `copy_all` (keeps modes and link targets).
- Publishing a directory to a place that must not exist yet, as relman's `install` does (its staging directory to `current`, `cmd_install`): `fs::rename_noreplace`, not `rename` (which replaces an empty directory there) and not a check before it (a gap another process can use). The staging directory from `create_temp_dir` is `0700`, and so is what is published: to let other users read it, `set_permissions` on the staging directory before the rename. It never replaces another file, directory or link, in one kernel step; when the target is the source file itself (the same path, a case variant, another hard link of it) the answer differs by platform (SPEC §7 `std/fs`).
- Moving: `rename` within a filesystem; `move_path` when the target may be on another one (it copies and removes when `rename` says `CrossesDevices`). It brings the tree copy and removal into the program, so a program that only ever moves within one filesystem is smaller with `rename`.
- Walking a tree: `walker` + `walk_next`, `entry_metadata` when you need sizes and modes.
- Splitting and joining paths (`dirname`, `basename`, `extname`, `join`, with POSIX or Windows rules): the registry's `path` package, as relman and the guide's `set` do; do not write your own (the guide's first one got roots wrong, `/config.json` → `.`).
- Per-user locations: `os::config_dir`, `os::data_dir`, `os::cache_dir`, with an environment variable that overrides them (tests set it).

**Example.**
`§4 set and get: one locked, atomic config file, nothing left beside it` sets three keys, reads them back, checks that only the file and its lock remain, and that a file that is not a JSON object is reported, not overwritten.

**In relman.** `edit_config` (read and check, then lock + read + `write_atomic`); `cmd_ls` (`walker`); `cmd_install` (the source checked to be a regular file before anything is created, so a FIFO cannot make it wait; a staging directory from `create_temp_dir` next to `current`, published by `rename_noreplace`, whose `AlreadyExists` is the answer to "is it installed"; on any failure it tries to remove that staging directory, and only that, which stays behind if the removal fails). A relman command that fails leaves no half-written content: the old file or nothing. It may leave lock files, log files and directories of its own under its root (empty ones, or a log with what a failed start wrote). One case is not undone: when `write_atomic` has renamed the new file into place and only flushing the directory fails, the new content is in place and the error says so (the `std/fs` contract).

**Pitfalls.**
- The `World` built-ins `fs_rename`, `fs_mkdir_p`, `fs_write_atomic_bytes` and friends answer `Bool` or `Result[_, String]` and lose the error kind; use `std/fs` wherever the caller branches on what went wrong.
- `create_temp_dir` makes a `0700` directory: fine for scratch space, wrong for something other users must read.
- A command that changes one key of a file: first fix the format it supports to the smallest form it can write back without loss, and refuse everything else; do not parse, change and write back the whole of a general format (TOML, JSON), which rewrites what the command did not touch (comments, `1_000`, `0x10`, number precision: `std/json` reads a big integer or a long fraction as `Double`) or merges keys that are different (`"a.b"` and `[a] b` in TOML). relman's config is top-level `key = "value"` lines with bare keys (`[A-Za-z0-9_-]+`) and string values, as `config set` writes them, and every command refuses any other file (only a file of zero bytes is empty); the guide's `set` takes only a one-line JSON object of strings. Check what you are about to write too: both parse the new text back before writing it and refuse unless every other key is still there with the same value and the changed key holds what was asked (a key or value that is not valid UTF-8 is refused before that).

## 5. Subprocesses

**What to use.** `std/proc`.

- Output of a command: `proc::output(w, argv, opts, oo)`. `OutputOptions` chooses per stream (capture, inherit, discard), the stdin data, a byte cap and a deadline.
- A command that runs on this terminal while you wait for it: `proc::start`, then **one** wait that reports whichever comes first — the command exited, a signal arrived, the deadline passed:

<!-- snippet: examples/cli-guide/src/main.pion#run -->
```pion
match os::signal_notify(w, [os::SIGINT, os::SIGTERM]) {
  ...
}
// Its own process group, so that a timeout reaches everything it started,
// and when it ends, whatever it left in that group is ended with it.
let opts = proc::SpawnOptions::{ ..proc::spawn_options(), new_process_group: !foreground, kill_group_on_reap: !foreground }
let child = match proc::start(w, argv, opts) {
  Ok(c) => c
  Err(e) => {
    fail(w, j, ioerr::kind_name(e.kind), e.to_string(), 1)
    // 127 not found, 126 found but not executable — what a shell says.
    return proc::exit_code_for_spawn_error(e)
  }
}
// On the monotonic clock: setting the system clock does not move it.
let deadline = if timeout_ms > 0 { proc::deadline_after(w, timeout_ms) } else { proc::NO_DEADLINE }
let mut code = 0
while true {
  match proc::child_wait_event_until(w, child, deadline) {
    Ok(proc::WaitEvent::Exited(st)) => {
      code = st.shell_code() // 128 + N after signal N
      break
    }
    Ok(proc::WaitEvent::Signal(sig)) => {
      // Passed on as it came; it gets the grace period to end.
      let _ = proc::child_signal_tree(w, child, sig)
      // then child_wait_timeout; kill the tree if it is still there
      break
    }
    Ok(proc::WaitEvent::Timeout) => {
      // TERM, the grace period, then KILL — to the whole tree.
      let _ = proc::child_terminate(w, child, GRACE_MS)
      code = fail(w, j, "timed_out", argv[0] + ": timed out after " + timeout_ms.to_string() + " ms", 124)
      break
    }
    Err(e) => {
      code = fail(w, j, ioerr::kind_name(e.kind), e.to_string(), 1)
      break
    }
  }
}
proc::child_close(w, child)
code
```

  Pass INT on rather than handling it yourself: the command decides what Ctrl-C means (an editor ignores it, a server shuts down cleanly), and you end the way it ends.
  Its own process group (`new_process_group: true`) lets a timeout reach everything it started that is still in that group (a process that left it, with `setsid` or `setpgid`, is not reached).
  Compute a deadline once with `proc::deadline_after` and wait with `child_wait_event_until`: it is on the monotonic clock, so setting the system clock neither ends the command early nor lets it run on, and a deadline that has passed can never turn into "wait forever".
  A command that must read the terminal cannot have its own group (see the pitfalls); `guide run --foreground` keeps it in ours, which is what coreutils `timeout --foreground` does ("allow COMMAND to read from the TTY and get TTY signals; in this mode, children of COMMAND will not be timed out"):

  | POSIX | default: its own process group | `--foreground`: our process group |
  |---|---|---|
  | The command reads the terminal | stopped by `SIGTTIN` | reads it |
  | Ctrl-C at the terminal | reaches `guide`, passed on to the command's group | reaches both; `guide` passes it on too, so the command can see INT twice (as with `timeout --foreground`) |
  | A timeout ends | the command and everything still in its group | the command only; what it started keeps running |
  | When the command ends | what it left in its group is killed as it is reaped (`kill_group_on_reap`) | what it started keeps running |

  On Windows the command is in a Job Object either way, so a timeout ends the whole tree in both modes.
  Neither mode makes the command the terminal's foreground process group: that is job control (`tcsetpgrp`), which `std` does not offer.
- A process that outlives this one: `proc::spawn_detached`. To find it again later, record its pid together with `proc::pid_start_time`: a pid can be reused by an unrelated process, and a later process with the same pid has a different start time, except within one clock tick on Linux (start times count 10 ms ticks there), which is unlikely, not impossible.
- Replacing this process (`exec`): `proc::exec_replace`. On Windows, where there is no exec, it runs the program on this console outside any Job Object of ours and exits with its code.
- Finding a program: `proc::look_path` (Windows `PATHEXT` included).

**Windows: one line into a named pipe.**
A named pipe client is a file opened for writing, so `std/fs` is enough: no `extern "C"`, no `WaitNamedPipeW`.
`fs::sync` (`FlushFileBuffers`) returns once the server has read the line; a busy pipe is `ResourceBusy`, retried for a bounded time.
`std/fs` opens a pipe — `\\.\pipe\<name>`, its verbatim form `\\?\pipe\<name>`, or one on a server, `\\<server>\pipe\<name>` (also `\\?\UNC\<server>\pipe\<name>` and `\\.\UNC\<server>\pipe\<name>`) — with identification-only security quality of service, so a server that took the name cannot act as the client.

<!-- snippet: std/fs/e2e/app/main.pion#notify-pipe -->
```pion
/// Writes one line into a Windows named pipe: opened write-only (`read:
/// false`; `open_options()` starts from `read: true`, which a server of an
/// inbound pipe refuses), the line written and flushed (`fs::sync` returns
/// once the server has read it), closed on every path. While every instance
/// of the pipe is busy (`ResourceBusy`) it retries for up to 5 s, calling
/// `on_busy` each time.
fn notify_pipe(w : World, path : String, line : String, on_busy : (ioerr::IoError) -> Unit) -> Result[Unit, ioerr::IoError] {
  let deadline = clock_monotonic_us() + 5000000L
  while true {
    match fs::open(w, path, fs::OpenOptions::{ ..fs::open_options(), read: false, write: true }) {
      Ok(f) => {
        let sent = send_line(w, f, line)
        let closed = fs::close(w, f)
        sent?
        return closed
      }
      Err(e) =>
      if ioerr::is_kind(e, ioerr::ErrorKind::ResourceBusy) && clock_monotonic_us() < deadline {
        on_busy(e)
        sleep_ms(w, 20)
      } else {
        return Err(e)
      }
    }
  }
  Ok(())
}

fn send_line(w : World, f : fs::File, line : String) -> Result[Unit, ioerr::IoError] {
  fs::write_all(w, f, (line + "\n").to_bytes())?
  fs::sync(w, f)
}
```

This is the client the Windows E2E of `std/fs` runs against a real pipe server (`std/fs/e2e`, step 14: a free pipe, a missing one, a busy one, the verbatim spelling `\\?\pipe\`, and `\\localhost\pipe\` when the machine reaches itself over SMB).
Open it write-only (`read: false`): `open_options()` starts from `read: true`, and a server that made an inbound pipe refuses a client that asks to read (`PermissionDenied`, `ERROR_ACCESS_DENIED`).
`fs::sync` has no deadline of its own: a server that accepts the connection but never reads keeps it waiting. Skip the `sync` when the line need not be read before you go on, or run the call where a stuck server cannot hold up the rest of the program.

**Example.**
`§5 run ends as the command ends: its code, 127 missing, 126 not executable`;
`§5 run --timeout-ms ends the whole process tree: 124` (a grandchild that ignores TERM is gone afterwards);
`§5 Ctrl-C reaches the command, which decides how it ends` (the command traps INT and exits 3; so does `guide`);
`§5 capture: the command's stdout is ours to read`.

**In relman.** `cmd_run` (start, one wait, signals, timeout, a scratch directory removed however it ends); `cmd_bg_start` / `running_pid` (`spawn_detached`, pid plus start time).

**Pitfalls.**
- A child in its own process group that reads the terminal is stopped by `SIGTTIN`. Give it `Stdio::Null` stdin, or keep it in our process group when it must read (`run --foreground`).
- `child_terminate_tree` / `child_kill_tree` reach the whole tree only for a child started with `new_process_group: true`.
- `kill_group_on_reap` (which `guide run` sets outside `--foreground`) and `child_terminate` assume that `std/proc` is the only code in the process reaping children. Another reaper (`wait(-1)`, `SIGCHLD` ignored) can take the child between the moment its exit is seen and the signal to its group, and that signal is then no longer guaranteed to miss unrelated processes.

## 6. Network

**What to use.** `std/fetch`, a blocking HTTP/1.1 and HTTPS client (TLS from the system: OpenSSL loaded at run time on Linux, Network.framework on macOS, Schannel on Windows).

- `fetch::get(w, url)`, or `fetch::request(method, url)` + `set_header` / `set_bearer` / `set_body_string` + `fetch::send`.
  `request` has the defaults a CLI expects: redirects followed, `http` allowed, proxy settings from the environment.
- Large bodies: `send_stream` hands the body over in pieces; `download(w, req, path, on_progress)` writes beside `path` and renames into place only after a 2xx answer arrived in full — on any failure `path` is left as it was, and the temporary file is removed (best effort: a failure to remove it is not reported).
- Timeouts: `connect_timeout_ms`, `read_timeout_ms` and `timeout_ms` on the request.
- Several requests to the same server: give them one `let k = fetch::keep_new(15000)` with `fetch::set_keep(req, k)`, and all but the first are spared the connect and the TLS handshake (one after another, on one thread; `fetch::keep_close(k)` at the end).
  A connection is not used after waiting longer than the milliseconds given to `keep_new`; stay below what the server allows.
- Errors: `FetchError.kind` is fetch's own (`connect`, `tls`, `timeout`, `protocol`, …); `cause` carries the operating system's `IoError` when there is one (`connection_refused`).
- Compression: `fetch::accept_gzip(req, max)` asks for gzip and decodes a gzip body as it arrives, at most `max` decoded bytes (`BodyTooLarge` past that, so a small body that would decode to gigabytes is stopped).
  Without it, `request()` and `get` refuse a 2xx body that arrives with a `Content-Encoding` anyway (`Protocol` at its first byte, the message naming `accept_gzip`; a `Content-Length` known to exceed `max_body_bytes` is `BodyTooLarge` first), unless the request set an `Accept-Encoding` of its own (then the bytes are handed over as they came, as `minimal()` always does).
  With `accept_gzip` the response headers still describe the bytes on the connection (`Content-Length` is the encoded length), and a `download` that decodes gzip reports a `total` of `-1`; one answered with a plain body keeps its length.
  The decoder adds about 12 KB of code to a program that calls `accept_gzip` (+11,890 B of `std/fetch` code: `std/fetch/size/gzip`, a `minimal()` request with `accept_gzip`, against `std/fetch/size/min`, the same request without it, built with the `std/fetch` of commit `d893237b`, which has no decoder; measured once on Debian 13 with GCC 14.2 and GNU ld 2.44) and nothing to one that does not; it is 4 to 8 times slower than the registry's `flate`, so for large compressed data set `Accept-Encoding` yourself and decode with `flate`'s `gzip_decompress_with_limit`, which costs about 62 KB (146,880 → 208,672 B stripped, `flate` 0.1.4, measured once at commit `945c9aa6` on the same machine).
  This guide's examples do not use it; `std/fetch/e2e` tests it.

**Example.**
`§6 fetch: the file appears whole or not at all` downloads from a server the test runs on 127.0.0.1, then checks a 404 (exit 1, `http_status`), a refused connection (`connect` caused by `connection_refused`) and that only the good file is left.

**In relman.** `cmd_get` (`send_stream` into an `AtomicFile`, SHA-256 while streaming, a spinner on a terminal, Ctrl-C leaves no partial file).

**Pitfalls.**
- `send_stream` reports the status when it returns, after the body: a non-2xx body passes through your callback too, so write into something you can discard.
  `send_stream_head` hands you the status and headers first (`ResponseHead`: `status`, `headers`, `url`, `content_length`), before any piece, and stops without reading the body when `on_head` returns `Err`.
- TLS costs nothing until it is used: the system libraries are loaded on the first HTTPS request.

## 7. Errors and exit codes

**What to use.**
Decide by the error's kind, never by its text: `ioerr::is_not_found(e)`, `ioerr::is_kind(e, ioerr::ErrorKind::PermissionDenied)`, `fetch::ErrorKind::Timeout`.
`?` propagates an `IoError`; in a function that returns `Result[_, String]` it converts to the message (`#into`).
`ioerr::with_context(e, ": " + path)` appends context to the message and keeps the kind and code.

Exit codes: 0 success, 1 failure, 2 usage error; add distinct codes only where a caller will branch on them (relman: 3 for `bg status` of a stopped process, 124 for a timeout). sysexits gives names to common ones: 66 `EX_NOINPUT`, 77 `EX_NOPERM`. `run`-like commands end as a shell would (the command's code, 126, 127, 128 + N).

<!-- snippet: examples/cli-guide/src/main.pion#exit-code -->
```pion
fn exit_code_for(e : ioerr::IoError) -> Int {
  if ioerr::is_not_found(e) {
    66
  } else if ioerr::is_kind(e, ioerr::ErrorKind::PermissionDenied) {
    77
  } else {
    1
  }
}
```

With `--json`, print `{"error": message, "kind": kind}` on stderr, `kind` from `ioerr::kind_name` (snake case), so scripts branch on it too. A usage error stays text with exit code 2 even then: it is found while the command line is parsed, before `--json` means anything; `--json` covers the errors after a successful parse.

**Example.** `§7 exit codes follow the error kind: 66 missing, 77 not readable`.

**In relman.** `fail` / `fail_io` and the exit-code list at the top of `src/main.pion`.

**Pitfalls.**
- Kind names: `ioerr::kind_name` gives `not_found`; the enum constructor is `NotFound`. Compare kinds with `is_kind`, not names.
- An error type from a registry package may have no `#into String`; wrap it once (`fn str_err`) rather than at every `?`.
- Pion has no `defer`: whatever was opened before a `?` or an early `return` is leaked on that path. Do the work in an inner function and release in the outer one, which every way out of the inner one passes through, including returns added later: relman's `cmd_get` / `get_into` (an `AtomicFile`), `lock` / `lock_open` (a lock file), `cmd_bg_start` / `bg_start_locked` (a lock held around check, start and record).

## 8. Embedding and version

**What to use.**
Four compile-time builtins, each only as the whole initializer of a top-level `let` whose declared type is exactly the builtin's type (SPEC §3.3):
`pkg_version()` (`String`, the `[package] version` of `pion.toml`), `include_str("rel/path")` (`String`), `include_bytes("rel/path")` (`ImmBytes`) and `build_define("KEY")` (`Option[String]`, set by `pionc build -D KEY=VALUE`).
The value is static data of the program; nothing is read at run time.

<!-- snippet: examples/relman/src/main.pion#version -->
```pion
/// The version `--version` prints: this package's `[package] version`, read
/// at compile time. It is read here, in the executable, and passed to
/// `relcore`: `pkg_version()` gives the version of the package it is written in.
let VERSION : String = pkg_version()
```

**Example.** `examples/cli-guide/src/main.pion` (`.version(VERSION)`); its test `§1 --help and --version go to stdout with exit code 0` checks the output against the `version` line of `pion.toml`, read with `include_str("pion.toml")`.

**In relman.** `VERSION` in `src/main.pion`, passed to `relcore::decide` and from there to `relcore::command(version)`.

**Pitfalls.**
- `pkg_version()` is the version of the package whose source writes the call. Written in a library (relman's `relcore`), it gives the library's version, not the program's: read it in the executable's package and pass it down. Nothing warns you, and while both manifests say the same version the output is even right.
- Only a top-level `let` with the exact type: `let V = pkg_version()` is `E_MISSING_TYPE`, `let V : Option[String] = pkg_version()` is `E_TYPE_MISMATCH`, and a call in a function or in a larger expression (`"v" + pkg_version()`) is `E_EMBED_CONTEXT`, whose fix-it names the `let` to declare. Build larger values from the `let` in ordinary code.
- `include_str` paths are relative to the source file and must stay inside the package.

## 9. Testing

**What to use.**
`test "name" (w : World) { ... }` blocks get a `World` and run the real executable through `std/cmdtest`:

- `cmdtest::bin(w).args([...]).env(...).timeout_ms(...)` builds a command; `.output(w)` runs it.
- Assertions chain: `.assert_code(2).assert_stdout_eq("").assert_stderr_contains("...")`; failures print the command, the status and both streams.
- `.assert_snapshot(w, "help", rules)` compares against `snapshots/help.snap`; `PION_UPDATE_SNAPSHOTS=1` rewrites them; `Redaction`s replace temporary paths.
- `.background(w)` starts it and returns a `Running`: `wait_for_line`, `signal`, `write_stdin`, then `wait`.
- `cmdtest::wait_until(w, ms, cond)` for conditions without an event.
- `cmdtest::with_temp_dir` gives each test its own directory.

Network tests use a server the test starts on 127.0.0.1 (`tcp_listen` + `scope` / `spawn`); nothing leaves the machine.
Behaviour that only makes sense on one platform prints a `SKIPPED: … (why)` line elsewhere, so CI logs show what did not run.

The CLI conventions relman checks, one test each: exit codes 0 / 1 / 2; results on stdout, diagnostics on stderr; color never into a pipe, `NO_COLOR` wins; progress only on a terminal that is not `dumb`; `--root` beats `RELMAN_ROOT` beats the config file; Ctrl-C ends with 130 and cleans up; a timeout ends the whole tree.

**Example.** all of `examples/cli-guide/main_test.pion`; `§1 --help and --version go to stdout with exit code 0` uses a snapshot.

**In relman.** `main_test.pion` (28 tests, three of them under a pseudo-terminal) and `relcore_test.pion` for the pure core.

**Pitfalls.**
- Terminal behaviour needs a pseudo-terminal: `proc::pty_spawn` and a read loop (relman's `on_tty`, about 65 lines with a bounded wait); `cmdtest` has no pty mode yet.
- The built-in `Array` has no `filter`, `map` or `+`: build arrays with `for` and `push`, or `extend`.
- Tests that send signals should start the program in its own process group so a signal for it cannot reach the test runner.

## 10. Distribution

**What to use.**

- One command builds every target: `pionc build --release --strip --target arm64_apple,amd64_sysv-gnu.2.28,arm64-gnu.2.28,amd64_win,arm64_win -o out/tool .` (cross targets use `zig` from `$PION_ZIG` or `PATH`).
- The glibc floor is the host's unless you name one: `amd64_sysv-gnu.2.28` runs on any Linux with glibc 2.28 or later.
- Check what a binary needs: `pionc diag deps out/tool --allow-system --max-glibc 2.28 [--static] --json`.
- Keep the size in check: `pionc diag native-size out/tool --max-bytes N` fails above a budget; `--diff old` shows what grew, by package.
- On Linux, `pionc` links with `ld.mold` or `ld.lld` when it finds one, and they leave out GNU ld's page padding: a stripped `hello` is 26,336 B with LLD 18.1.3, 29,552 B with mold 2.30 and 34,984 B with GNU ld 2.42 (Ubuntu 24.04, GCC 13.3; [cli_rosetta](../benchmarks/cli_rosetta/RESULTS.md) has more programs).
- Install from source: `pionc install` builds a package's release executable and puts it in `<prefix>/bin` (a path, a git URL or a registry name; `--root` picks the prefix).

**Example.** [`examples/relman-min/measure.sh`](../examples/relman-min/measure.sh) builds the size yardstick and breaks it down by package (run by hand; not part of CI).

**In relman.** Nothing in CI runs this section: the five-target build and sizes of every implementation of [cli_rosetta](../benchmarks/cli_rosetta/RESULTS.md) come from `cross.py`, run by hand; the dynamic dependencies of the host builds from its `run.py`, and `pionc diag deps` by hand for the cross builds. The results are recorded there.

**Pitfalls.**
- macOS executables grow in 16 KB page steps: a change of a few hundred bytes can show as 0 or as 16 KB.
- `native-size` attributes code by package on ELF and Mach-O; on Windows (PE) budget by file size.
- With GNU ld only, `[link] flags = ["-Wl,-z,noseparate-code"]` saves up to 8 KB (0, 4 or 8 KB on the `cli_rosetta` and example programs measured on Ubuntu 24.04 with GNU ld 2.42), but it puts the read-only data in the executable segment, which GNU ld's default `-z separate-code` is there to avoid.
- `"-Wl,--rosegment"` keeps the read-only data out of the executable segment and saves up to a page (4,096 B on a `hello` on Debian 13 with GNU ld 2.44); it needs GNU ld 2.43 or later (GNU ld 2.42 on Ubuntu 24.04 stopped the link with an error).

## Appendix A. Where the numbers come from

All sizes are stripped release executables (`--release --strip`); start-up times are the median of 1,000 runs of `--version` started with `fork` / `exec` / `wait4`, on an idle machine; downloads are 100 MiB from a server on the same machine.
The full tables, machines and methods are in [`benchmarks/cli_rosetta/RESULTS.md`](../benchmarks/cli_rosetta/RESULTS.md).
The numbers of the §2 table come from that file's latest run (its base commit and machines are named there) and are checked against it by `scripts/guide-snippets.py`, so a rerun that changes them fails the check until the guide follows.
The other benchmark numbers are in §2 (the `argp` sentence, from [`benchmarks/results/cli-rosetta-pion.linux-x86_64.json`](../benchmarks/results/cli-rosetta-pion.linux-x86_64.json)), §6 and §10. §6's costs of `accept_gzip` and `flate` were each measured once, at the commit and on the machine named next to them. In §10, the `hello` sizes with each linker come from the section "Pion on Linux with lld" of `RESULTS.md` (measured at the commit named there); the savings of the two GNU ld flags were measured separately, on the machines named next to them. The script checks none of them.

## Appendix B. Common CLI needs and the API for each

| Need | API |
|---|---|
| Arguments, subcommands, help | `cli_lex` (only the words), `argp` (fixed options, one level of subcommands) or `cli` (nesting, constraints, completion, docs), all from the registry (§2) |
| Environment variable | `env_get(w, name)`; set or unset: `os::env_set`, `os::env_unset`; all: `os::environ` |
| Program path, working directory, pid | `os::current_exe`, `os::cwd`, `os::pid`, `proc::parent_pid` |
| Program version | `let VERSION : String = pkg_version()` (§8) |
| Exit with a code | `os::exit` |
| Per-user directories | `os::config_dir`, `os::data_dir`, `os::cache_dir`, `os::home_dir` |
| Platform | `os::os_name()`, `os::os_version(w)`, `os::arch()`, `os::is_windows()` |
| Raw stdout / stderr, closed reader | `os::stdout_write(_str)`, `os::stderr_write(_str)`, `ioerr::is_broken_pipe` |
| stdin | `os::stdin_read(w, max)`, `os::stdin_read_all_bytes(w)`, `io_read_line(w)` |
| Is it a terminal, color | `term::is_terminal`, `ansi::detect_level` |
| Read / write a whole file | `fs::read_file`, `fs::write_file`, `fs::write_atomic` |
| Truncate a file | `fs::set_len` |
| Append, rotate a log | `fs::open_append` + `fs::file_metadata` + `fs::rename` |
| Stream a file | `fs::open_read` / `fs::open`, `fs::read`, `fs::write_all`, `fs::close` |
| Atomic multi-step write | `fs::atomic_create`, `fs::atomic_commit`, `fs::atomic_abort` |
| Inter-process lock | `fs::open` + `fs::lock` / `fs::try_lock` / `fs::unlock` |
| File metadata (kind, size, mode, executable, device) | `fs::stat`, `fs::lstat`, `fs::file_metadata`; when it may be missing `fs::try_stat`, `fs::try_lstat` |
| Exists | `fs::try_exists` |
| Permissions | `fs::set_permissions` |
| Make / remove / copy trees | `fs::create_dir_all`, `fs::remove_all`, `fs::copy_all` |
| Copy / remove one file | `fs::copy_file`, `fs::remove_file` |
| Split / join paths | `path` (registry): `path::join`, `path::dirname`, `path::basename`, `path::extname` |
| Rename, onto a free name only, across filesystems, swap | `fs::rename`, `fs::rename_noreplace`, `fs::move_path`, `fs::rename_exchange` |
| Directory listing, tree walk | `fs::read_dir`; `fs::walker` + `fs::walk_next` + `fs::entry_metadata` |
| Temporary file / directory | `fs::create_temp`, `fs::create_temp_dir` |
| Is a directory writable | `fs::create_temp(w, dir, ".probe-*")` + `close` + `remove_file` |
| Symbolic links | `fs::read_link`, `fs::symlink` |
| Windows named pipe client | `fs::open` (write) + `write_all` + `sync`, retry on `ResourceBusy` (§5) |
| Run and capture output | `proc::output` |
| Run, wait, pass signals on, deadline | `proc::start` + `proc::child_wait_event` + `child_signal_tree` / `child_terminate` |
| Child stdio to a file | `proc::Stdio::File` |
| Clean up the process group a child leaves when it is reaped | `SpawnOptions.kill_group_on_reap` |
| Exit codes like a shell | `ExitStatus::shell_code`, `proc::exit_code_for_spawn_error`, `os::exit_code_for_signal` |
| Background process, find it again | `proc::spawn_detached`, `proc::pid_start_time`, `proc::pid_alive` |
| Stop a process by pid | `proc::pid_signal`, `proc::pid_terminate`, `proc::pid_wait_exit` |
| A pid's program | `proc::pid_exe` |
| Replace this process | `proc::exec_replace` |
| Find a program on `PATH` | `proc::look_path` |
| Pseudo-terminal | `proc::pty_spawn`, `pty_read`, `pty_write`, `pty_resize` |
| Signals in this process | `os::signal_notify`, `os::install_terminate_handler`, `os::terminated_signal` |
| HTTP(S) request | `fetch::get`, `fetch::request` + `fetch::send` |
| Request headers, bearer token, proxy | `fetch::set_header`, `fetch::set_bearer`; `fetch::request` reads the proxy environment, `fetch::set_proxy` sets an HTTP, HTTPS, SOCKS5 or SOCKS5h proxy, `fetch::use_system_proxy` adds OS settings, and `fetch::resolve_system_proxy` returns the selection |
| Several requests to one server | `fetch::keep_new`, `fetch::set_keep`, `fetch::keep_close` |
| Large body, download | `fetch::send_stream`, `fetch::download` |
| Compressed transfer (gzip) | `fetch::accept_gzip(req, max)`; for large data, `Accept-Encoding` of your own and `flate` (registry) `gzip_decompress_with_limit` (§6) |
| TCP with a deadline | `dial::tcp_connect_timeout` |
| JSON | `json::parse`, `json::stringify` |
| JSON object to and from a `Map` | `json::map_to_string`, `json::map_from_str` |
| Streaming SHA-256 | `crypto` (registry): `crypto::Sha256::new` + `update` (relman's `cmd_get`) |
| Random bytes, nonce | `rand::random_hex` and the rest of `std/rand` |
| Clocks, sleep | `clock_now_ms`, `clock_monotonic_us`, `sleep_ms` |
| End-to-end tests | `std/cmdtest` |
| Build for five targets, glibc floor | `pionc build --target …` (`-gnu.2.28`) |
| Install a CLI into a user directory | `pionc install` |
| Package and sign a release | `tar` + `flate` (registry: `tar::Writer`, `flate::gzip_compress`), `crypto::ed25519_sign` |
| Dynamic dependencies, size budget | `pionc diag deps`, `pionc diag native-size --max-bytes` |

Not in the standard library, on purpose: listing other processes, macOS extended attributes, code signing, property lists and `NSWorkspace`, and Windows elevation. Like Go and Rust, Pion leaves these to platform code or to the system tools (`codesign`, `xattr`, `PlistBuddy`, PowerShell).

## Appendix C. Known gaps

- `cmdtest` has no pseudo-terminal mode (§9).
- No timed `fs::lock`: loop over `try_lock` with a deadline.
- No `defer`: release resources in an outer function around the one that does the work (§7).
- No job control: a child cannot be made the terminal's foreground process group (`tcsetpgrp`); `run --foreground` keeps it in ours instead (§5).
- `fetch::download` does not resume an interrupted download; a `Range` request through `send_stream_head` (check the `206`, `ETag` and `Content-Range` in `on_head` before taking a byte) does it in about 25 lines.
- `proc::pid_exe` gives a process's executable, not its whole command line.
