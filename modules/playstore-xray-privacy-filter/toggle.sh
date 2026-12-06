#!/system/bin/sh

# Pauses the filter so the Play Store can download apps, or turns it back on.
#   toggle.sh          pause, or resume if paused
#   toggle.sh resume   resume if paused (service.sh calls this when time is up)

STATE="/data/adb/playstore_xray_privacy_filter"
BOOTLOG="$STATE/boot.log"
CHAIN="playstore_xray"
DOWNLOAD_COMPONENT="com.android.vending/com.google.android.finsky.downloadservice.DownloadService"
DOWNLOAD_MARKER="$STATE/downloadservice_disabled_by_module"

# /dev is tmpfs, so a reboot always ends the pause. Holds the resume time.
PAUSED="/dev/playstore_xray_privacy_filter.paused"
PAUSE_SECONDS=600

TABLES="iptables:filter ip6tables:filter iptables:nat"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$BOOTLOG"
}

pause() {
    if ! iptables -w -C OUTPUT -j "$CHAIN" 2>/dev/null; then
        echo "The filter is not active, so there is nothing to pause."
        echo "Check $BOOTLOG."
        return 1
    fi
    UNTIL=$(($(date +%s) + PAUSE_SECONDS))
    echo "$UNTIL" > "$PAUSED"
    for SPEC in $TABLES; do
        while "${SPEC%:*}" -w -t "${SPEC#*:}" -D OUTPUT -j "$CHAIN" 2>/dev/null; do :; done
    done
    [ ! -f "$DOWNLOAD_MARKER" ] || pm enable --user 0 "$DOWNLOAD_COMPONENT" >/dev/null 2>&1
    dumpsys deviceidle whitelist +com.android.vending >/dev/null 2>&1
    log "paused for $PAUSE_SECONDS seconds"

    AT="$(date -d "@$UNTIL" '+%H:%M' 2>/dev/null)"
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

case "$1" in
    resume) [ ! -f "$PAUSED" ] || resume ;;
    *) if [ -f "$PAUSED" ]; then resume; else pause; fi ;;
esac
