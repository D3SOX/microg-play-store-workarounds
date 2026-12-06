#!/system/bin/sh

# Pauses the filter so the Play Store can download apps, or turns it back on.
#   toggle.sh          pause, or resume if paused
#   toggle.sh resume   resume if the pause has ended (service.sh checks this)

STATE="/data/adb/playstore_xray_privacy_filter"
BOOTLOG="$STATE/boot.log"
CHAIN="playstore_xray"
DOWNLOAD_COMPONENT="com.android.vending/com.google.android.finsky.downloadservice.DownloadService"
DOWNLOAD_MARKER="$STATE/downloadservice_disabled_by_module"

# /dev is tmpfs, so a reboot always ends the pause. Holds the resume time in
# seconds since boot, which clock changes cannot move.
PAUSED="/dev/playstore_xray_privacy_filter.paused"
LOCK="/dev/playstore_xray_privacy_filter.lock"
PAUSE_SECONDS=600

TABLES="iptables:filter ip6tables:filter iptables:nat"

uptime_seconds() {
    UPTIME="$(cat /proc/uptime)"
    echo "${UPTIME%%.*}"
}

# Users whose DownloadService service.sh disabled. Empty means user 0.
download_users() {
    [ -f "$DOWNLOAD_MARKER" ] || return 0
    if [ -s "$DOWNLOAD_MARKER" ]; then cat "$DOWNLOAD_MARKER"; else echo 0; fi
}

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$BOOTLOG"
}

pause() {
    if ! iptables -w -C OUTPUT -j "$CHAIN" 2>/dev/null; then
        echo "The filter is not active, so there is nothing to pause."
        echo "Check $BOOTLOG."
        return 1
    fi
    if ! echo "$(($(uptime_seconds) + PAUSE_SECONDS))" > "$PAUSED"; then
        rm -f "$PAUSED"
        echo "Could not record the pause, so the filter stays on."
        return 1
    fi
    for U in $(download_users); do
        pm enable --user "$U" "$DOWNLOAD_COMPONENT" >/dev/null 2>&1 && continue
        for E in $(download_users); do
            pm disable --user "$E" "$DOWNLOAD_COMPONENT" >/dev/null 2>&1
        done
        rm -f "$PAUSED"
        log "ERROR could not enable Play Store DownloadService of user $U; not paused"
        echo "Could not enable the Play Store's DownloadService, so the filter stays on."
        return 1
    done
    for SPEC in $TABLES; do
        while "${SPEC%:*}" -w -t "${SPEC#*:}" -D OUTPUT -j "$CHAIN" 2>/dev/null; do :; done
    done
    dumpsys deviceidle whitelist +com.android.vending >/dev/null 2>&1
    log "paused for $PAUSE_SECONDS seconds"

    AT="$(date -d "@$(($(date +%s) + PAUSE_SECONDS))" '+%H:%M' 2>/dev/null)"
    echo "Privacy filter paused${AT:+ until $AT}."
    echo
    echo "The Play Store can now reach all hosts and download apps."
    echo "While paused, it can also update any app it can replace."
    echo
    echo "Tap the Action button again to turn the filter back on."
    echo "It turns back on by itself after $((PAUSE_SECONDS / 60)) minutes and at the next reboot."
    echo "Downloads that are still running then stop."
}

resume() {
    FAILED=0
    for SPEC in $TABLES; do
        "${SPEC%:*}" -w -t "${SPEC#*:}" -C OUTPUT -j "$CHAIN" 2>/dev/null ||
            "${SPEC%:*}" -w -t "${SPEC#*:}" -I OUTPUT 1 -j "$CHAIN" || FAILED=1
    done
    if [ "$FAILED" = "1" ]; then
        log "ERROR could not turn the filter back on"
        echo "Could not turn the filter back on. Reboot to restore it."
        return 1
    fi
    rm -f "$PAUSED"
    for U in $(download_users); do
        pm disable --user "$U" "$DOWNLOAD_COMPONENT" >/dev/null 2>&1
    done
    dumpsys deviceidle whitelist -com.android.vending >/dev/null 2>&1
    log "resumed"
    echo "Privacy filter is on again."
}

# One change at a time, so a resume from the watchdog cannot remove the marker
# of a pause that started after it. A pause needs the lock to start, and a
# reboot ends it, so giving up without the lock never leaves the filter off.
# Open the lock for a command group: Android's mksh closes a descriptor that
# exec opens before it runs flock.
{
    if ! flock 9; then
        echo "Could not lock $LOCK, so nothing changed."
        exit 1
    fi

    case "$1" in
        resume)
            # A missing or unreadable resume time also ends the pause.
            [ -f "$PAUSED" ] || exit 0
            UNTIL="$(cat "$PAUSED" 2>/dev/null)"
            [ "$(uptime_seconds)" -lt "${UNTIL:-0}" ] 2>/dev/null || resume
            ;;
        *) if [ -f "$PAUSED" ]; then resume; else pause; fi ;;
    esac
} 9>"$LOCK"
