#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
cd "$root"
arch=$(uname -m)
swiftc -parse-as-library macos/App/ServiceControl.swift macos/App/ServiceMenuState.swift tests/menu-state.swift -o build/macos/test-menu-state
build/macos/test-menu-state
set --
for src in nfq2/*.c; do
    case "$src" in nfq2/macsend.c|nfq2/macos_utun.c) continue ;; esac
    set -- "$@" "$src"
done
clang -O2 -flto=thin -Wno-address-of-packed-member -include sys/random.h -Dst_mtim=st_mtimespec \
    -Ivendor/lua "$@" nfq2/crypto/*.c tests/mock-link.c \
    "build/macos/lua-$arch/liblua.a" -lz -lpcap -o build/macos/test-engine
clang -O2 -flto=thin -Wno-address-of-packed-member -Infq2 tests/checksum.c -o build/macos/test-checksum
build/macos/test-checksum
clang -O2 -Wno-address-of-packed-member -Infq2 tests/bpf-frame.c -o build/macos/test-frame
build/macos/test-frame
clang -O2 -Wall -Wextra tests/voice-audit.c -lpcap -o build/macos/test-voice-audit
build/macos/test-voice-audit
clang -O2 -Wall -Wextra tests/voice-observer.c -lpcap -o build/macos/test-voice-observer
build/macos/test-voice-observer
python3 tests/packaging.py
python3 tests/network.py
python3 tests/strategy-report.py
python3 tests/shutdown.py
python3 tests/network-watch.py
python3 tests/voice-monitor.py
python3 tests/reinject.py
python3 tests/list-reload.py
python3 tests/uploads.py
python3 tests/voice-direct.py
python3 tests/profiles.py
python3 tests/discord.py
python3 tests/youtube.py
