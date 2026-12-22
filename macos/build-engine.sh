#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
LUA="$ROOT/vendor/lua"
CORE="$ROOT/nfq2"
OUT="$ROOT/build/macos"
for arch in arm64 x86_64; do
    mkdir -p "$OUT/lua-$arch"
    cd "$OUT/lua-$arch"
    for src in "$LUA"/*.c; do
        case "${src##*/}" in lua.c|onelua.c|ltests.c) continue ;; esac
        clang -target "$arch-apple-macos14.0" -O2 -DLUA_USE_MACOSX -c "$src"
    done
    ar rcs liblua.a ./*.o
    clang -target "$arch-apple-macos14.0" -O2 -flto=thin -Wno-address-of-packed-member \
        -include sys/random.h -Dst_mtim=st_mtimespec -I"$LUA" \
        -DZAPRET_GH_VER=v1.0.9 -DZAPRET_GH_HASH=7ed8910-macos \
        "$CORE"/*.c "$CORE"/crypto/*.c liblua.a -lz -lpcap -o "$OUT/utunws-$arch"
done
lipo -create "$OUT/utunws-arm64" "$OUT/utunws-x86_64" -output "$OUT/utunws"
