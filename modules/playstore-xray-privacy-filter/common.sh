#!/system/bin/sh
# Shared by service.sh and toggle.sh, which set MODDIR before they source it.
# shellcheck disable=SC2034 # used by the scripts that source this file

STATE="/data/adb/playstore_xray_privacy_filter"
BOOTLOG="$STATE/boot.log"
XRAY="$MODDIR/bin/xray"

# /dev is tmpfs, so these files do not survive a reboot, which always ends a
# pause.
PIDFILE="/dev/playstore_xray_privacy_filter.xray.pid"
# The PID of the service.sh that watches the filter.
WATCHDOG="/dev/playstore_xray_privacy_filter.watchdog.pid"
# Holds the resume time in seconds since boot, which clock changes cannot move.
PAUSED="/dev/playstore_xray_privacy_filter.paused"
LOCK="/dev/playstore_xray_privacy_filter.lock"
# A problem that service.sh found, for show_status.
PROBLEM="/dev/playstore_xray_privacy_filter.problem"

# Per-table chains owned by this module, hooked at the top of OUTPUT.
CHAIN="playstore_xray"
TABLES="iptables:filter ip6tables:filter iptables:nat"

DOWNLOAD_COMPONENT="com.android.vending/com.google.android.finsky.downloadservice.DownloadService"
# Lists the users whose DownloadService service.sh disabled, one per line.
# Versions before 1.7 left it empty, which means user 0.
DOWNLOAD_MARKER="$STATE/downloadservice_disabled_by_module"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$BOOTLOG"
}

download_users() {
    [ -f "$DOWNLOAD_MARKER" ] || return 0
    if [ -s "$DOWNLOAD_MARKER" ]; then cat "$DOWNLOAD_MARKER"; else echo 0; fi
}

uptime_seconds() {
    UPTIME="$(cat /proc/uptime)"
    echo "${UPTIME%%.*}"
}

xray_running() {
    PID="$(cat "$PIDFILE" 2>/dev/null)"
    [ -n "$PID" ] && [ "$(readlink "/proc/$PID/exe" 2>/dev/null)" = "$XRAY" ]
}

# Succeeds when OUTPUT jumps to this module's chain in every table.
hooked() {
    for SPEC in $TABLES; do
        "${SPEC%:*}" -w -t "${SPEC#*:}" -C OUTPUT -j "$CHAIN" 2>/dev/null || return 1
    done
}

# Puts $1 in brackets before the module description, which root managers show.
# awk replaces the previous brackets: dash and BusyBox ash garble some UTF-8
# bytes in ${var#pattern}. No [] in the patterns: the root managers' x86_64
# BusyBox crashes when it compares one with an emoji.
set_description() {
    prop="$MODDIR/module.prop"
    [ -f "$prop" ] || return 0
    if ! awk -v status="$1" '/^description=/ {
            d = substr($0, 13)
            if (substr(d, 1, 1) == "[") d = substr(d, index(d, "] ") + 2)
            $0 = "description=[" status "] " d
        } { print }' "$prop" > "$prop.$$"; then
        rm -f "$prop.$$"
        return 1
    fi
    if cmp -s "$prop.$$" "$prop"; then
        rm -f "$prop.$$"
    else
        chmod 0644 "$prop.$$" && mv -f "$prop.$$" "$prop"
    fi
}

# Shows whether the filter is on. Call it with the lock held, so that a pause
# cannot change the state meanwhile.
show_status() {
    if [ -f "$PAUSED" ]; then
        UNTIL="$(cat "$PAUSED" 2>/dev/null)"
        AT=""
        case "$UNTIL" in
            '' | *[!0-9]*) ;;
            *) AT="$(date -d "@$(($(date +%s) + UNTIL - $(uptime_seconds)))" '+%H:%M' 2>/dev/null)" ;;
        esac
        set_description "⏸️ Paused${AT:+ until $AT}"
    elif ! hooked; then
        set_description "❌ Off: firewall rules are missing, see boot.log"
    elif ! xray_running; then
        set_description "❌ Xray is not running, so the Play Store has no network"
    elif [ -s "$PROBLEM" ]; then
        set_description "⚠️ $(cat "$PROBLEM")"
    else
        set_description "✅ Filtering"
    fi
}
