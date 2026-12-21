# Source from a required step. Keep optional stage errors and outputs private
# until after required work, cache saves and prebuilt uploads have completed.
start_stage() {
  stage_pid=
  if [ "$STAGE_TOOLCHAIN" = true ]; then
    (
      rc=0
      py=python3
      if [ -n "${PION_WIN_PYTHON:-}" ]; then
        py=$(cygpath -u "$PION_WIN_PYTHON")
        export PATH="$PATH:$(dirname "$py")"
        if ! command -v python3 >/dev/null 2>&1; then
          shim=$(mktemp -d)
          printf '#!/bin/sh\nexec "%s" "$@"\n' "$py" > "$shim/python3"
          chmod +x "$shim/python3"
          export PATH="$PATH:$shim"
        fi
      fi
      GITHUB_OUTPUT=stage.outputs "$py" scripts/ci-stage-result.py "$1" >stage.log 2>&1 || rc=$?
      echo "$rc" >stage.status
    ) &
    stage_pid=$!
  fi
}

join_stage() {
  if [ -n "$stage_pid" ]; then
    wait "$stage_pid" || echo "::warning::Toolchain stage unavailable"
    cat stage.log || true
  fi
}
