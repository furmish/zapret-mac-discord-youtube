#!/bin/sh
set -eu
base=$1
/usr/bin/awk -v base="$base" -v lists="$2" -v ipset="$3" -v tcp="$6" -v udp="$7" -v mode="$5" '
  function expand(line) {
    gsub(/@BASE@/, base, line); gsub(/@LISTS@/, lists, line); gsub(/@IPSET@/, ipset, line)
    gsub(/@GAME_TCP@/, tcp, line); gsub(/@GAME_UDP@/, udp, line)
    return line
  }
  /^@(lua|exclusions)@$/ {
    file = base "/common-" substr($0, 2, length($0)-2) ".in"
    if ((getline line < file) != 1) exit 1
    do { print expand(line) } while ((result = getline line < file) > 0)
    close(file)
    if (result < 0) exit 1
    next
  }
  /^@WS_(OPTIONS|PROFILE)@$/ {
    file = base "/ws/" mode ($0 == "@WS_OPTIONS@" ? ".options" : ".profile")
    if ((getline line < file) < 0) exit 1
    close(file)
    $0 = line
  }
  {
    $0 = expand($0)
    print
    # Keep one source of truth for the voice fake rules. The second profile
    # applies them on other high ports only for known voice address ranges.
    if ($0 == "--name=\"discord_voice\"") {
      voice = "--name=\"discord_voice_alt\"\n--ipset=\"" base "/discord-voice-ips.txt\""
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
