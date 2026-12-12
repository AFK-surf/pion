#!/bin/sh
# Effective macOS deployment version for the given architecture. Match pionc:
# keep explicit patches, drop the host patch, and clamp Apple Silicon to 11.0.
set -eu
host=$(sw_vers -productVersion 2>/dev/null || true)
_PION_HOST_VER="$host" _PION_ARCH="$1" awk '
  BEGIN {
    s = ENVIRON["MACOSX_DEPLOYMENT_TARGET"]
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
    if (length(s) > 0) {
      keep_patch = 1
    } else {
      s = ENVIRON["_PION_HOST_VER"]
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", s)
      keep_patch = 0
    }
    arch = ENVIRON["_PION_ARCH"]
    if (s !~ /^[0-9]+(\.[0-9]+(\.[0-9]+)?)?/) {
      print "15.0"
      exit
    }
    match(s, /^[0-9]+(\.[0-9]+(\.[0-9]+)?)?/)
    s = substr(s, RSTART, RLENGTH)
    n = split(s, a, ".")
    maj = a[1] + 0
    min = (n >= 2 ? a[2] + 0 : 0)
    pat = (keep_patch && n >= 3 ? a[3] + 0 : 0)
    if ((arch == "arm64" || arch == "aarch64") && maj < 11) {
      print "11.0"
      exit
    }
    if (pat > 0) printf "%d.%d.%d\n", maj, min, pat
    else printf "%d.%d\n", maj, min
    exit
  }
'
