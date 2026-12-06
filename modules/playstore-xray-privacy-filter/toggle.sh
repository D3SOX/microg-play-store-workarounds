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
    if [ -f "$DOWNLOAD_MARKER" ] &&
            ! pm enable --user 0 "$DOWNLOAD_COMPONENT" >/dev/null 2>&1; then
        rm -f "$PAUSED"
        log "ERROR could not enable Play Store DownloadService; not paused"
        echo "Could not enable the Play Store's DownloadService, so the filter stays on."
        return 1
    fi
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
    [ ! -f "$DOWNLOAD_MARKER" ] || pm disable --user 0 "$DOWNLOAD_COMPONENT" >/dev/null 2>&1
    dumpsys deviceidle whitelist -com.android.vending >/dev/null 2>&1
    log "resumed"
    echo "Privacy filter is on again."
}

# One change at a time, so a resume from the watchdog cannot remove the marker
# of a pause that started after it. Without the lock, never pause, only turn
# the filter back on, which is always safe.
exec 9>"$LOCK"
LOCKED=1
flock 9 || LOCKED=0

case "$1" in
    resume)
        # A missing or unreadable resume time also ends the pause.
        [ -f "$PAUSED" ] || exit 0
        UNTIL="$(cat "$PAUSED" 2>/dev/null)"
        [ "$(uptime_seconds)" -lt "${UNTIL:-0}" ] 2>/dev/null || resume
        ;;
    *)
        if [ -f "$PAUSED" ]; then
            resume
        elif [ "$LOCKED" = "1" ]; then
            pause
        else
            echo "Could not lock $LOCK, so the filter stays on."
            exit 1
        fi
        ;;
esac
