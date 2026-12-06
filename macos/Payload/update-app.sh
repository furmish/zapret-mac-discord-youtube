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
UPDATE_JOB="$SERVICE.update"
STAGE=${7:-}

as_user() {
    /usr/bin/sudo -u "#$USER_UID" -H "$@"
}

save_error() {
    printf '%s\n' "$1" | as_user /usr/bin/tee "$ERROR_FILE" >/dev/null || true
}

reopen() {
    /bin/launchctl asuser "$USER_UID" /usr/bin/sudo -u "#$USER_UID" -H \
        /usr/bin/open "$TARGET_APP" || true
}

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

start_worker() {
    job_plist="$STAGE/worker.plist"
    /usr/bin/install -m 755 "$0" "$STAGE/apply.sh" || return 1
    /usr/bin/plutil -create xml1 "$job_plist" || return 1
    /usr/bin/plutil -insert Label -string "$UPDATE_JOB" "$job_plist" || return 1
    /usr/bin/plutil -insert RunAtLoad -bool true "$job_plist" || return 1
    /usr/bin/plutil -insert ProgramArguments -array "$job_plist" || return 1
    index=0
    for arg in /bin/sh "$STAGE/apply.sh" "$TAG" "$APP_PID" "$WAS_RUNNING" "$DATA_ROOT" "$USER_UID" "$USER_GID" "$STAGE"; do
        /usr/bin/plutil -insert "ProgramArguments.$index" -string "$arg" "$job_plist" || return 1
        index=$((index + 1))
    done
    /bin/launchctl bootstrap system "$job_plist"
}

if [ -z "$STAGE" ]; then
    # The control service stays alive during preparation. The worker takes
    # ownership of this directory only once launchd accepts the job.
    if /bin/launchctl print "system/$UPDATE_JOB" >/dev/null 2>&1; then
        fail 'Обновление уже выполняется.'
    fi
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

    DIGEST=
    ASSET_COUNT=$(/usr/bin/plutil -extract assets raw -expect array -o - "$STAGE/release.json" 2>/dev/null) ||
        fail 'В описании релиза отсутствует список файлов.'
    INDEX=0
    while [ "$INDEX" -lt "$ASSET_COUNT" ]; do
        NAME=$(/usr/bin/plutil -extract "assets.$INDEX.name" raw -o - "$STAGE/release.json" 2>/dev/null || true)
        if [ "$NAME" = "$ASSET" ]; then
            VALUE=$(/usr/bin/plutil -extract "assets.$INDEX.digest" raw -expect string -o - "$STAGE/release.json" 2>/dev/null || true)
            case "$VALUE" in sha256:*) DIGEST=${VALUE#sha256:} ;; esac
            break
        fi
        INDEX=$((INDEX + 1))
    done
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

    start_worker || fail 'Не удалось запустить отдельную службу обновления.'
    trap - EXIT
    exit 0
fi

case "$STAGE" in "$INSTALL_DIR"/.update.????????) ;; *) exit 1 ;; esac
NEW_APP="$STAGE/extracted/ZapretMac.app"

finish_worker() {
    result=$?
    trap - EXIT HUP INT TERM
    if [ "$result" -ne 0 ]; then
        save_error 'Обновление прервано. Предыдущая версия сохранена.'
    fi
    reopen
    /bin/rm -rf "$STAGE"
    /bin/launchctl bootout "system/$UPDATE_JOB" 2>/dev/null || true
    exit "$result"
}
trap finish_worker EXIT
trap 'exit 1' HUP INT TERM

# Wait for the app to exit before touching its installed bundle.
I=0
while /bin/kill -0 "$APP_PID" >/dev/null 2>&1; do
    I=$((I + 1))
    [ "$I" -le 300 ] || fail 'Приложение не завершилось, обновление отменено.'
    /bin/sleep 0.1
done

rollback() {
    # Disarm the traps so failures during recovery cannot re-enter rollback.
    trap - EXIT HUP INT TERM
    /bin/launchctl bootout "system/$SERVICE" 2>/dev/null || true
    if [ -d "$STAGE/previous.app" ]; then
        if ! /bin/rm -rf "$TARGET_APP" || ! /bin/mv "$STAGE/previous.app" "$TARGET_APP"; then
            save_error "Не удалось восстановить приложение. Резервная копия сохранена в $STAGE."
            /bin/launchctl bootout "system/$UPDATE_JOB" 2>/dev/null || true
            exit 1
        fi
    fi
    if [ -f "$STAGE/previous.plist" ]; then
        /usr/bin/install -o root -g wheel -m 644 "$STAGE/previous.plist" "$PLIST"
    fi
    if [ -f "$PLIST" ]; then
        /bin/launchctl bootstrap system "$PLIST" 2>/dev/null || true
    fi
    save_error "$1"
    reopen
    /bin/rm -rf "$STAGE"
    /bin/launchctl bootout "system/$UPDATE_JOB" 2>/dev/null || true
    exit 1
}

# From here the installed bundle is moved aside, so any unexpected failure
# must restore it rather than let the EXIT trap delete the only copy.
trap 'rollback "Обновление прервано."' HUP INT TERM
trap 'STATUS=$?; [ "$STATUS" -eq 0 ] || rollback "Обновление не завершилось."; finish_worker' EXIT

# The control service executes the installed bundle, so it has to be taken
# down before that bundle moves and re-bootstrapped from the new copy.
/bin/launchctl bootout "system/$SERVICE" 2>/dev/null || true
if [ -f "$PLIST" ]; then /bin/cp "$PLIST" "$STAGE/previous.plist"; fi
/bin/mv "$TARGET_APP" "$STAGE/previous.app"

/bin/mv "$NEW_APP" "$TARGET_APP" || rollback 'Не удалось установить обновление.'
/usr/bin/install -o root -g wheel -m 644 "$STAGE/service.plist" "$PLIST" ||
    rollback 'Не удалось обновить описание службы.'
/bin/launchctl enable "system/$SERVICE" || true
/bin/launchctl bootstrap system "$PLIST" || rollback 'Не удалось запустить службу после обновления.'
/usr/bin/sudo -u "#$USER_UID" "$TARGET_APP/Contents/MacOS/ZapretMac" --check-service ||
    rollback 'Служба не отвечает после обновления.'

as_user /bin/rm -f "$ERROR_FILE" || true
if [ "$WAS_RUNNING" = 1 ]; then
    if ! /bin/sh "$TARGET_APP/Contents/Resources/Payload/install.sh" \
        "$TARGET_APP/Contents/Resources/Payload" "$DATA_ROOT"; then
        save_error 'Приложение обновлено, но не удалось перезапустить Zapret. Запустите его из меню ещё раз.'
    fi
fi
