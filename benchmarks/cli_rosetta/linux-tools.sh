#!/bin/sh
# Fetches what run.py needs on a Debian/Ubuntu x86_64 machine into $1 without
# root: Zig 0.17.1, Go 1.27.3 and the libcurl headers (the library itself is
# the system's). Prints the environment to export.
set -eu
T="$1"
mkdir -p "$T"
cd "$T"
if [ ! -x zig/zig ]; then
  curl -fsSL -o zig.tar.xz https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz
  mkdir -p zig && tar -xf zig.tar.xz -C zig --strip-components=1 && rm zig.tar.xz
fi
if [ ! -x go/bin/go ]; then
  curl -fsSL -o go.tar.gz https://go.dev/dl/go1.27.3.linux-amd64.tar.gz
  tar -xzf go.tar.gz && rm go.tar.gz
fi
if [ ! -d curl/usr/include/curl ]; then
  mkdir -p curl && cd curl
  apt-get download libcurl4-openssl-dev >/dev/null 2>&1 || apt-get download libcurl4-gnutls-dev >/dev/null
  for d in *.deb; do dpkg -x "$d" .; done
  cd ..
fi
# Link against the system's shared libcurl, never the static archive of the
# -dev package (that one needs the whole GSSAPI / LDAP / ... closure).
L=curl/usr/lib/x86_64-linux-gnu
rm -f "$L/libcurl.a" "$L/libcurl.so"
ln -s "$(ls /usr/lib/x86_64-linux-gnu/libcurl.so.4 /lib/x86_64-linux-gnu/libcurl.so.4 2>/dev/null | head -1)" "$L/libcurl.so"
echo "export GOTOOLCHAIN=local PATH=$T/zig:$T/go/bin:\$HOME/.cargo/bin:\$PATH CPATH=$T/curl/usr/include:$T/curl/usr/include/x86_64-linux-gnu LIBRARY_PATH=$T/curl/usr/lib/x86_64-linux-gnu"
