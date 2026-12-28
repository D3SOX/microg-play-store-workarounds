#!/system/bin/sh

MODDIR=${0%/*}
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$MODDIR/common.sh"

# After a KernelSU soft restart, the chains, Xray, and the watchdog still exist.
# The watchdog stops without its file, so it does not add the rules back.
rm -f "$WATCHDOG"
for SPEC in $TABLES; do
    BIN=${SPEC%:*} TABLE=${SPEC#*:}
    while "$BIN" -w -t "$TABLE" -D OUTPUT -j "$CHAIN" 2>/dev/null; do :; done
    "$BIN" -w -t "$TABLE" -F "$CHAIN" 2>/dev/null
    "$BIN" -w -t "$TABLE" -X "$CHAIN" 2>/dev/null
done
! xray_running || kill "$PID"
rm -f "$PIDFILE" "$PAUSED" "$LOCK" "$PROBLEM"

# Restore DownloadService only if this module was the thing that disabled it.
# Root managers usually run this script early in boot, before PackageManager
# is up, and the disabled state persists, so wait for boot completion. Keep the
# marker if enabling fails so the cause stays visible.
if [ -f "$DOWNLOAD_MARKER" ]; then
    (
        until [ "$(getprop sys.boot_completed)" = "1" ]; do
            sleep 2
        done
        OK=1
        for U in $(download_users); do
            pm enable --user "$U" "$DOWNLOAD_COMPONENT" >/dev/null 2>&1 || OK=0
        done
        [ "$OK" = 0 ] || rm -rf "$STATE"
    ) </dev/null >/dev/null 2>&1 &
else
    rm -rf "$STATE"
fi
