#!/bin/sh
set -eu
base=$1
/usr/bin/awk -v base="$base" -v lists="$2" -v ipset="$3" -v tcp="$6" -v udp="$7" -v mode="$5" '
  /^@WS_(OPTIONS|PROFILE)@$/ {
    file = base "/ws/" mode ($0 == "@WS_OPTIONS@" ? ".options" : ".profile")
    if ((getline line < file) < 0) exit 1
    close(file)
    $0 = line
  }
  { gsub(/@BASE@/, base); gsub(/@LISTS@/, lists); gsub(/@IPSET@/, ipset); gsub(/@GAME_TCP@/, tcp); gsub(/@GAME_UDP@/, udp); print }
' "$base/strategies/$4.conf.in"
