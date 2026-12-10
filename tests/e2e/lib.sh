# Shared helpers for E2E scripts: `. "$(dirname -- "$0")/../lib.sh"` right after `set -eu`.
# Each run_e2e.sh still runs alone (`sh run_e2e.sh <pionc>`).

# wf: write a here-document to a file through the shell itself,
#   wf > "$f" <<'EOF' ... EOF        (same bytes as `cat > "$f" <<'EOF'`)
# without a process per file: a fork + exec of cat costs ~4 ms on macOS, and
# some suites write hundreds of fixture files.
wf() {
  while IFS= read -r _wf_line; do printf '%s\n' "$_wf_line"; done
}

# git_fixture_init <dir>: a fixture repository without background maintenance
# (`git maintenance` / auto-gc), whose lock files come and go under `cp -R` of a
# fresh repository. Set per repository, not through `GIT_CONFIG_*`: pionc's own
# git child processes keep their own settings. The two settings are appended to
# .git/config as `git config` writes them (one git process instead of three).
git_fixture_init() {
  git -C "$1" init -q
  printf '[maintenance]\n\tauto = false\n[gc]\n\tauto = 0\n' >> "$1/.git/config"
}
