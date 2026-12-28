#!/system/bin/sh

# Pauses the filter so the Play Store can download apps, or turns it back on.
#   toggle.sh          pause, or resume if paused
#   toggle.sh resume   resume if the pause has ended (service.sh runs this)

MODDIR=${0%/*}
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$MODDIR/common.sh"
PAUSE_SECONDS=600

pause() {
    # Without rules, the Play Store was not found yet.
    if ! iptables -w -C OUTPUT -j "$CHAIN" 2>/dev/null ||
        ! iptables -w -S "$CHAIN" 2>/dev/null | grep -q REJECT; then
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
    show_status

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
        # This fails when something else just deleted the chain. service.sh
        # soon creates and fills it again, also during a pause.
        "${SPEC%:*}" -w -t "${SPEC#*:}" -C OUTPUT -j "$CHAIN" 2>/dev/null ||
            "${SPEC%:*}" -w -t "${SPEC#*:}" -I OUTPUT 1 -j "$CHAIN" 2>/dev/null || FAILED=1
    done
    if [ "$FAILED" = "1" ]; then
        log "ERROR could not turn the filter back on"
        echo "Could not turn the filter back on. Try again in a minute, or reboot."
        return 1
    fi
    rm -f "$PAUSED"
    for U in $(download_users); do
        pm disable --user "$U" "$DOWNLOAD_COMPONENT" >/dev/null 2>&1 ||
            log "WARNING could not disable Play Store DownloadService of user $U"
    done
    dumpsys deviceidle whitelist -com.android.vending >/dev/null 2>&1
    log "resumed"
    show_status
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
