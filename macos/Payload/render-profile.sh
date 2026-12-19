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
  {
    gsub(/@BASE@/, base); gsub(/@LISTS@/, lists); gsub(/@IPSET@/, ipset); gsub(/@GAME_TCP@/, tcp); gsub(/@GAME_UDP@/, udp)
    print
    # Keep one source of truth for the voice fake rules. The second profile
    # applies them on other high ports only for known voice address ranges.
    if ($0 == "--name=\"Discord Voice\"") {
      voice = "--name=\"Discord Voice alternate ports\"\n--ipset=\"" base "/discord-voice-ips.txt\""
      next
    }
    if (voice != "") {
      if ($0 == "--new") {
        print voice
        print "--new"
        voice = ""
      } else {
        line = $0
        if (line ~ /^--filter-udp=/) line = "--filter-udp=1024-65535"
        voice = voice "\n" line
      }
    }
  }
' "$base/strategies/$4.conf.in"
