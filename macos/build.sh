#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
BUILD="$ROOT/build/macos"
DIST="$ROOT/dist"
APP="$BUILD/ZapretMac.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
SDK=$(/usr/bin/xcrun --sdk macosx --show-sdk-path)
SWIFTC=$(/usr/bin/xcrun -f swiftc)
CLANG=$(/usr/bin/xcrun -f clang)
# Read the version from the bundle rather than repeating it here: the
# release workflow checks the archive name against Info.plist, so a stale
# literal would silently ship a mislabelled installer.
VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$ROOT/macos/Info.plist")

/bin/rm -rf "$BUILD"
/bin/mkdir -p "$MACOS" "$RESOURCES" "$DIST"
# Build the artwork on the host. The generated icon is shared by both slices.
/bin/mkdir -p "$BUILD/ZapretMac.iconset" "$BUILD/installer-resources"
"$SWIFTC" -O -sdk "$SDK" "$ROOT/macos/App/Monogram.swift" "$ROOT/macos/Artwork/main.swift" -o "$BUILD/artwork"
"$BUILD/artwork" render "$BUILD"
/usr/bin/iconutil -c icns -o "$RESOURCES/ZapretMac.icns" "$BUILD/ZapretMac.iconset"
"$ROOT/macos/build-engine.sh"
"$ROOT/macos/build-voice-audit.sh"
"$SWIFTC" -O -parse-as-library -sdk "$SDK" -target x86_64-apple-macos14.0 -framework AppKit "$ROOT/macos/App/"*.swift -o "$BUILD/ZapretMac-x86_64"
"$SWIFTC" -O -parse-as-library -sdk "$SDK" -target arm64-apple-macos14.0 -framework AppKit "$ROOT/macos/App/"*.swift -o "$BUILD/ZapretMac-arm64"
/usr/bin/lipo -create "$BUILD/ZapretMac-x86_64" "$BUILD/ZapretMac-arm64" -output "$MACOS/ZapretMac"
/bin/cp "$ROOT/macos/Info.plist" "$CONTENTS/Info.plist"
/bin/cp "$ROOT/LICENSE" "$RESOURCES/LICENSE"
/usr/bin/ditto "$ROOT/macos/LaunchDaemons" "$CONTENTS/Library/LaunchDaemons"
/usr/bin/ditto "$ROOT/macos/Payload" "$RESOURCES/Payload"
"$CLANG" -O2 -Wall -Wextra -fblocks -isysroot "$SDK" -mmacosx-version-min=14.0 -arch arm64 -arch x86_64 \
    -framework SystemConfiguration -framework CoreFoundation -framework IOKit \
    "$ROOT/macos/network-watch.c" -lpcap -o "$BUILD/network-watch"
/bin/cp "$BUILD/network-watch" "$RESOURCES/Payload/bin/network-watch"
/usr/bin/codesign --force --sign - "$BUILD/utunws"
/bin/cp "$BUILD/utunws" "$RESOURCES/Payload/bin/utunws"
/bin/cp "$BUILD/voice-audit" "$RESOURCES/Payload/bin/voice-audit"
/bin/chmod 755 "$MACOS/ZapretMac" "$RESOURCES/Payload/bin/utunws" "$RESOURCES/Payload/bin/voice-audit" "$RESOURCES/Payload/install.sh" "$RESOURCES/Payload/run.sh" "$RESOURCES/Payload/restart.sh" "$RESOURCES/Payload/stop.sh" "$RESOURCES/Payload/test-strategies.sh" "$RESOURCES/Payload/voice-monitor.sh" "$RESOURCES/Payload/status.sh" "$RESOURCES/Payload/update-app.sh" "$RESOURCES/Payload/bin/network-watch"
SIGN_IDENTITY=${ZAPRET_SIGN_IDENTITY:--}
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$RESOURCES/Payload/bin/utunws"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$RESOURCES/Payload/bin/voice-audit"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$RESOURCES/Payload/bin/network-watch"
/usr/bin/codesign --force --options runtime --sign "$SIGN_IDENTITY" "$APP"
/bin/rm -f "$DIST/ZapretMac-macOS-D-universal.zip"
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP" "$DIST/ZapretMac-macOS-D-universal.zip"
PACKAGE_SCRIPTS="$BUILD/package-scripts"
/bin/mkdir -p "$PACKAGE_SCRIPTS"
/usr/bin/ditto "$APP" "$PACKAGE_SCRIPTS/ZapretMac.app"
/usr/bin/install -m 755 "$ROOT/macos/Install ZapretMac.command" "$PACKAGE_SCRIPTS/install-zapretmac"
/usr/bin/install -m 755 "$ROOT/macos/Package/postinstall" "$PACKAGE_SCRIPTS/postinstall"
/usr/bin/pkgbuild --nopayload --scripts "$PACKAGE_SCRIPTS" \
    --identifier io.github.furmish.zapretmac.installer --version "$VERSION" "$BUILD/ZapretMacComponent.pkg"
PKG="$DIST/ZapretMac-$VERSION-D.pkg"
set -- --distribution "$ROOT/macos/Package/Distribution.xml" \
    --package-path "$BUILD" --resources "$BUILD/installer-resources"
if [ -n "${ZAPRET_INSTALLER_SIGN_IDENTITY:-}" ]; then
    set -- "$@" --sign "$ZAPRET_INSTALLER_SIGN_IDENTITY"
fi
/usr/bin/productbuild "$@" "$PKG"
# The installer artwork travels inside the package. Finder stores its file
# icon in a resource fork, so include an archive that keeps it in transit.
"$BUILD/artwork" finder "$RESOURCES/ZapretMac.icns" "$PKG"
/usr/bin/ditto -c -k --sequesterRsrc "$PKG" "$PKG.zip"
/usr/bin/file "$MACOS/ZapretMac" "$RESOURCES/Payload/bin/utunws" "$RESOURCES/Payload/bin/voice-audit"
/usr/bin/codesign --verify --deep --strict "$APP"
