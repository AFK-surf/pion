# Sourced by the Windows (MSYS2 / Git Bash) build scripts.
# pion_win_arch [cc]: prints `aarch64` or `x86_64`, the architecture of the
# Windows toolchain in use. MSYS2's own runtime is x86_64 (emulated on ARM64
# hosts), so `uname -m` cannot tell, and an x64 toolchain (UCRT64 / MINGW64)
# on an ARM64 host targets x86_64: the MSYS2 environment decides first, then
# the C compiler's target, and only then the Windows host architecture.
pion_win_arch() {
  case "${MSYSTEM_CARCH:-}" in
    aarch64) echo aarch64; return 0 ;;
    x86_64|i686) echo x86_64; return 0 ;;
  esac
  if [ -n "${1:-}" ]; then
    case "$("$1" -dumpmachine 2>/dev/null || true)" in
      aarch64*|arm64*) echo aarch64; return 0 ;;
      x86_64*|amd64*|i686*) echo x86_64; return 0 ;;
    esac
  fi
  # the host: MSYS `uname -s` ends in -ARM64 on ARM64 hosts (its x86_64-
  # emulated processes see PROCESSOR_ARCHITECTURE=AMD64)
  case "$(uname -s 2>/dev/null):${PROCESSOR_ARCHITEW6432:-}:${PROCESSOR_ARCHITECTURE:-}" in
    *-ARM64:*|*:ARM64:*|*:ARM64) echo aarch64 ;;
    *) echo x86_64 ;;
  esac
}
