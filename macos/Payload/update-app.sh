#!/bin/sh
set -eu

# Install an update over /Library/ZapretMac/ZapretMac.app.
#
# Nothing the caller provides is trusted. The unprivileged app only names a
# release tag; this script resolves that tag against the GitHub API itself,
# downloads the asset and checks the published digest, then extracts as root
# into a directory the user cannot write. Letting the app supply the digest
# or a pre-extracted bundle would mean a compromised user process could have
# root install its own build, and an ad-hoc signature cannot rule that out:
# codesign only proves a bundle is self-consistent, never who made it.

TAG=$1
APP_PID=$2
WAS_RUNNING=$3
DATA_ROOT=$4
USER_UID=$5
USER_GID=$6

INSTALL_DIR=/Library/ZapretMac
TARGET_APP="$INSTALL_DIR/ZapretMac.app"
SERVICE=io.github.flowseal.zapretmac.control
PLIST="/Library/LaunchDaemons/$SERVICE.plist"
REPO=furmish/zapret-mac-discord-youtube
ASSET=ZapretMac-macOS-universal.zip

case "$DATA_ROOT" in
    /Users/*/'Library/Application Support/ZapretMac') ;;
    *) exit 1 ;;
esac
case "$APP_PID:$USER_UID:$USER_GID" in
    ''|*[!0-9:]*) exit 1 ;;
esac
case "$WAS_RUNNING" in
    0|1) ;;
    *) exit 1 ;;
esac
# Tags are matched verbatim against the API response, so keep them to the
# characters a release tag can hold and out of shell or URL metacharacters.
case "$TAG" in
    ''|*[!0-9A-Za-z.+_-]*) exit 1 ;;
esac
[ -d "$TARGET_APP" ]

ERROR_FILE="$DATA_ROOT/update-error"
STAGE=

fail() {
    printf '%s\n' "$1" > "$ERROR_FILE"
    /usr/sbin/chown "$USER_UID:$USER_GID" "$ERROR_FILE" || true
    if [ -n "$STAGE" ]; then /bin/rm -rf "$STAGE"; fi
    exit 1
}

# Work inside the root-owned install directory so the staged bundle cannot
# be swapped between verification and installation.
STAGE=$(/usr/bin/mktemp -d "$INSTALL_DIR/.update.XXXXXXXX")
trap '/bin/rm -rf "$STAGE"' EXIT
/bin/chmod 700 "$STAGE"

curl() {
    /usr/bin/curl --fail --location --silent --show-error \
        --connect-timeout 10 --max-time 300 --proto '=https' --tlsv1.2 \
        --user-agent zapret-mac "$@"
}

# Resolve the tag through the API so the digest and the download URL both
# come from GitHub over TLS rather than from the calling process.
curl --header 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$REPO/releases/tags/$TAG" > "$STAGE/release.json" ||
    fail 'Не удалось получить описание релиза.'

DIGEST=$(/usr/bin/python3 - "$STAGE/release.json" "$ASSET" <<'PY' || true
import json, sys
with open(sys.argv[1], "rb") as handle:
    release = json.load(handle)
for asset in release.get("assets", []):
    if asset.get("name") == sys.argv[2]:
        digest = asset.get("digest") or ""
        if digest.startswith("sha256:"):
            print(digest[7:].strip().lower())
        break
PY
)
case "$DIGEST" in
    *[!0-9a-f]*|'') fail 'Релиз не публикует контрольную сумму обновления.' ;;
esac
[ ${#DIGEST} -eq 64 ] || fail 'Релиз не публикует контрольную сумму обновления.'

curl --output "$STAGE/update.zip" \
    "https://github.com/$REPO/releases/download/$TAG/$ASSET" ||
    fail 'Не удалось скачать обновление.'

ACTUAL=$(/usr/bin/shasum -a 256 "$STAGE/update.zip" | /usr/bin/cut -d' ' -f1)
[ "$ACTUAL" = "$DIGEST" ] || fail 'Контрольная сумма обновления не совпала.'

/usr/bin/ditto -x -k "$STAGE/update.zip" "$STAGE/extracted"
NEW_APP="$STAGE/extracted/ZapretMac.app"
[ -d "$NEW_APP" ] || fail 'Архив обновления не содержит ZapretMac.app.'
[ -x "$NEW_APP/Contents/MacOS/ZapretMac" ] || fail 'Архив обновления повреждён.'

/usr/sbin/chown -Rh root:wheel "$NEW_APP"
/bin/chmod -R go-w "$NEW_APP"
if [ -n "$(/usr/bin/find "$NEW_APP" -type l -print -quit)" ]; then
    fail 'Архив обновления содержит символические ссылки.'
fi
/usr/bin/codesign --verify --deep --strict "$NEW_APP" ||
    fail 'Подпись обновления недействительна.'
# lipo -verify_arch takes a single arch_type: passing both at once makes lipo
# read the second as an input file and always fail, so check each separately.
for ARCH in x86_64 arm64; do
    /usr/bin/lipo "$NEW_APP/Contents/MacOS/ZapretMac" -verify_arch "$ARCH" ||
        fail 'Обновление собрано не для обеих архитектур.'
done

NEW_ID=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$NEW_APP/Contents/Info.plist")
OLD_ID=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$TARGET_APP/Contents/Info.plist")
[ "$NEW_ID" = "$OLD_ID" ] || fail 'Обновление принадлежит другому приложению.'

# The tag drives the download, so make sure the bundle inside agrees with it
# and is actually newer than what is installed.
NEW_VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$NEW_APP/Contents/Info.plist")
OLD_VERSION=$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$TARGET_APP/Contents/Info.plist")
EXPECTED=${TAG#[vV]}
EXPECTED=${EXPECTED%%-*}
[ "$NEW_VERSION" = "$EXPECTED" ] || fail 'Версия в архиве не совпадает с релизом.'
NEWEST=$(printf '%s\n%s\n' "$OLD_VERSION" "$NEW_VERSION" | /usr/bin/sort -V | /usr/bin/tail -1)
[ "$NEW_VERSION" = "$NEWEST" ] && [ "$NEW_VERSION" != "$OLD_VERSION" ] ||
    fail 'Обновление не новее установленной версии.'

TEMPLATE="$NEW_APP/Contents/Library/LaunchDaemons/$SERVICE.plist"
[ -f "$TEMPLATE" ] || fail 'В обновлении нет описания службы.'
/usr/bin/sed "s/INSTALL_UID/$USER_UID/" "$TEMPLATE" > "$STAGE/service.plist"
/usr/bin/plutil -lint "$STAGE/service.plist" >/dev/null || fail 'Описание службы повреждено.'

# Wait for the menu bar app to exit so its bundle is not replaced underneath it.
I=0
while /bin/kill -0 "$APP_PID" >/dev/null 2>&1; do
    I=$((I + 1))
    [ "$I" -le 300 ] || fail 'Приложение не завершилось, обновление отменено.'
    /bin/sleep 0.1
done

reopen() {
    /bin/launchctl asuser "$USER_UID" /usr/bin/sudo -u "#$USER_UID" -H \
        /usr/bin/open "$TARGET_APP" || true
}

rollback() {
    # Disarm the traps first: fail() exits, which would re-enter this handler.
    trap - EXIT HUP INT TERM
    /bin/launchctl bootout "system/$SERVICE" 2>/dev/null || true
    if [ -d "$STAGE/previous.app" ]; then
        /bin/rm -rf "$TARGET_APP"
        /bin/mv "$STAGE/previous.app" "$TARGET_APP"
    fi
    if [ -f "$STAGE/previous.plist" ]; then
        /usr/bin/install -o root -g wheel -m 644 "$STAGE/previous.plist" "$PLIST"
    fi
    if [ -f "$PLIST" ]; then
        /bin/launchctl bootstrap system "$PLIST" 2>/dev/null || true
    fi
    reopen
    fail "$1"
}

# From here the installed bundle is moved aside, so any unexpected failure
# must restore it rather than let the EXIT trap delete the only copy.
trap 'rollback "Обновление прервано."' HUP INT TERM
trap 'STATUS=$?; [ "$STATUS" -eq 0 ] || rollback "Обновление не завершилось."; /bin/rm -rf "$STAGE"' EXIT

# The control service executes the installed bundle, so it has to be taken
# down before that bundle moves and re-bootstrapped from the new copy.
/bin/launchctl bootout "system/$SERVICE" 2>/dev/null || true
/bin/mv "$TARGET_APP" "$STAGE/previous.app"
if [ -f "$PLIST" ]; then /bin/cp "$PLIST" "$STAGE/previous.plist"; fi

/bin/mv "$NEW_APP" "$TARGET_APP" || rollback 'Не удалось установить обновление.'
/usr/bin/install -o root -g wheel -m 644 "$STAGE/service.plist" "$PLIST" ||
    rollback 'Не удалось обновить описание службы.'
/bin/launchctl enable "system/$SERVICE" || true
/bin/launchctl bootstrap system "$PLIST" || rollback 'Не удалось запустить службу после обновления.'
/usr/bin/sudo -u "#$USER_UID" "$TARGET_APP/Contents/MacOS/ZapretMac" --check-service ||
    rollback 'Служба не отвечает после обновления.'

/bin/rm -f "$ERROR_FILE"
if [ "$WAS_RUNNING" = 1 ]; then
    if ! /bin/sh "$TARGET_APP/Contents/Resources/Payload/install.sh" \
        "$TARGET_APP/Contents/Resources/Payload" "$DATA_ROOT"; then
        printf '%s\n' 'Приложение обновлено, но не удалось перезапустить Zapret. Запустите его из меню ещё раз.' > "$ERROR_FILE"
        /usr/sbin/chown "$USER_UID:$USER_GID" "$ERROR_FILE" || true
    fi
fi
reopen
