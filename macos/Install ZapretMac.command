#!/bin/sh
set -eu

app_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
source_app="$app_dir/ZapretMac.app"
install_dir=/Library/ZapretMac
installed_app="$install_dir/ZapretMac.app"
service=io.github.furmish.zapretmac.control
plist="/Library/LaunchDaemons/$service.plist"
legacy_service=io.github.flowseal.zapretmac.control
legacy_control_plist="/Library/LaunchDaemons/$legacy_service.plist"
legacy_engine=io.github.flowseal.zapretmac
legacy_engine_plist="/Library/LaunchDaemons/$legacy_engine.plist"

if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    /usr/bin/codesign --verify --deep --strict "$source_app"
    /usr/bin/sudo /bin/sh "$0"
    "$installed_app/Contents/MacOS/ZapretMac" --check-service
    /usr/bin/open "$installed_app"
    printf '%s\n' 'ZapretMac установлен. Служба отвечает.'
    exit 0
fi

uid=${SUDO_UID:-}
case "$uid" in ''|*[!0-9]*) exit 1 ;; esac
[ "$uid" -ne 0 ] && [ "$uid" = "$(/usr/bin/stat -f %u /dev/console)" ] || {
    printf '%s\n' 'Запустите установщик из сеанса пользователя, который будет управлять ZapretMac.' >&2
    exit 1
}

if [ -L "$install_dir" ] || { [ -e "$install_dir" ] && [ ! -d "$install_dir" ]; }; then exit 1; fi
if [ ! -d "$install_dir" ]; then
    /usr/bin/install -d -o root -g wheel -m 755 "$install_dir"
fi
[ "$(/usr/bin/stat -f '%u:%Lp' "$install_dir")" = 0:755 ] || exit 1
# Stage and verify the exact copy that launchd will execute.
stage=$(/usr/bin/mktemp -d "$install_dir/.install.XXXXXXXX")
trap '/bin/rm -rf "$stage"' EXIT
/bin/chmod 700 "$stage"
/usr/bin/ditto --noacl "$source_app" "$stage/ZapretMac.app"
/usr/sbin/chown -Rh root:wheel "$stage/ZapretMac.app"
/bin/chmod -R go-w "$stage/ZapretMac.app"
/usr/bin/codesign --verify --deep --strict "$stage/ZapretMac.app"
if [ -n "$(/usr/bin/find "$stage/ZapretMac.app" -type l -print -quit)" ]; then exit 1; fi
template="$stage/ZapretMac.app/Contents/Library/LaunchDaemons/$service.plist"
/usr/bin/sed "s/INSTALL_UID/$uid/" "$template" >"$stage/service.plist"
/usr/bin/plutil -lint "$stage/service.plist"

# A package upgrade reuses the installation path. Do not leave an
# older interceptor running underneath the newly installed menu.
if /bin/launchctl print system/io.github.furmish.zapretmac >/dev/null 2>&1; then
    /bin/sh "$stage/ZapretMac.app/Contents/Resources/Payload/stop.sh"
fi

# Stop the control service and, when upgrading from a build with the old
# reverse-DNS identifier, its control service and engine job as well. A job
# left under the old label would not be managed by the new control service.
/bin/launchctl bootout "system/$service" 2>/dev/null || true
/bin/launchctl bootout "system/$legacy_service" 2>/dev/null || true
legacy_engine_loaded=0
if /bin/launchctl print "system/$legacy_engine" >/dev/null 2>&1; then
    legacy_engine_loaded=1
    /bin/launchctl bootout "system/$legacy_engine" 2>/dev/null || true
fi
if [ -e "$installed_app" ]; then /bin/mv "$installed_app" "$stage/previous.app"; fi
if [ -f "$plist" ]; then /bin/mv "$plist" "$stage/previous.plist"; fi
if [ -f "$legacy_control_plist" ]; then /bin/mv "$legacy_control_plist" "$stage/previous-legacy-control.plist"; fi
if [ -f "$legacy_engine_plist" ]; then /bin/mv "$legacy_engine_plist" "$stage/previous-legacy-engine.plist"; fi
if /bin/mv "$stage/ZapretMac.app" "$installed_app" &&
   /usr/bin/install -o root -g wheel -m 644 "$stage/service.plist" "$plist" &&
   /bin/launchctl enable "system/$service" &&
   /bin/launchctl bootstrap system "$plist" &&
   /usr/bin/sudo -u "#$uid" "$installed_app/Contents/MacOS/ZapretMac" --check-service; then
    exit 0
fi

/bin/launchctl bootout "system/$service" 2>/dev/null || true
if [ -e "$installed_app" ]; then /bin/mv "$installed_app" "$stage/failed.app"; fi
/bin/rm -f "$plist"
if [ -e "$stage/previous.app" ]; then /bin/mv "$stage/previous.app" "$installed_app"; fi
if [ -f "$stage/previous.plist" ]; then /bin/mv "$stage/previous.plist" "$plist"; fi
if [ -f "$stage/previous-legacy-control.plist" ]; then
    /bin/mv "$stage/previous-legacy-control.plist" "$legacy_control_plist"
fi
if [ -f "$stage/previous-legacy-engine.plist" ]; then
    /bin/mv "$stage/previous-legacy-engine.plist" "$legacy_engine_plist"
fi
# Bring back whatever was running before this attempt.
if [ -f "$plist" ]; then /bin/launchctl bootstrap system "$plist" || true; fi
if [ -f "$legacy_control_plist" ]; then
    /bin/launchctl bootstrap system "$legacy_control_plist" || true
fi
if [ "$legacy_engine_loaded" = 1 ] && [ -f "$legacy_engine_plist" ]; then
    /bin/launchctl bootstrap system "$legacy_engine_plist" || true
fi
printf '%s\n' 'Не удалось запустить службу управления ZapretMac.' >&2
exit 1
