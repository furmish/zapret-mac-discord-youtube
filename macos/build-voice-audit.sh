#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
OUT="$ROOT/build/macos"
for arch in arm64 x86_64; do
    mkdir -p "$OUT"
    clang -target "$arch-apple-macos14.0" -O2 -Wall -Wextra -Wno-unused-parameter \
        "$ROOT/macos/voice-audit.c" -lpcap -o "$OUT/voice-audit-$arch"
done
/usr/bin/lipo -create "$OUT/voice-audit-arm64" "$OUT/voice-audit-x86_64" -output "$OUT/voice-audit"
