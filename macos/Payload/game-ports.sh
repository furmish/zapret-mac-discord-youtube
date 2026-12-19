#!/bin/sh
# Return one validated, normalized port list from the per-user settings.
# awk reads the data as text. No part of the list is evaluated as shell code.
set -eu
[ ! -L "$1" ] || exit 1
[ -e "$1" ] || { echo 1024-65535; exit 0; }
[ -f "$1" ] || exit 1
/usr/bin/awk '
  NR == 1 {
    gsub(/ /, "")
    if (length($0) > 1024) exit 1
    n = split($0, items, ",")
    if (!n) exit 1
    for (i = 1; i <= n; i++) {
      if (items[i] !~ /^[1-9][0-9]*(-[1-9][0-9]*)?$/) exit 1
      count = split(items[i], endpoints, "-")
      if (endpoints[1]+0 > 65535 || (count == 2 && (endpoints[2]+0 > 65535 || endpoints[2]+0 < endpoints[1]+0))) exit 1
    }
    value = $0
  }
  END { if (NR != 1 || !value) exit 1; print value }
' "$1"
