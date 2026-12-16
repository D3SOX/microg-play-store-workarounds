#!/system/bin/sh

MODDIR=${0%/*}
STATE="/data/adb/playstore_xray_privacy_filter"
XRAY="$MODDIR/bin/xray"
CONFIG="$MODDIR/config.json"
BOOTLOG="$STATE/boot.log"

# /dev is tmpfs, so this PID file cannot survive a reboot and point at a
# recycled PID. Keep compatibility cleanup for v1.0's persistent PID file.
PIDFILE="/dev/playstore_xray_privacy_filter.xray.pid"
OLD_PIDFILE="$STATE/xray.pid"

# Per-table chains owned by this module, hooked at the top of OUTPUT.
CHAIN="playstore_xray"

DOWNLOAD_COMPONENT="com.android.vending/com.google.android.finsky.downloadservice.DownloadService"
# Lists the users whose DownloadService this module disabled, one per line.
# Versions before 1.7 left it empty, which means user 0.
DOWNLOAD_MARKER="$STATE/downloadservice_disabled_by_module"
PAUSED="/dev/playstore_xray_privacy_filter.paused"

# How often to check that Xray still runs, and the longest wait after restarts.
WATCH_SECONDS=30
WATCH_MAX_SECONDS=3600

mkdir -p "$STATE"
: > "$BOOTLOG"
rm -f "$OLD_PIDFILE"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$BOOTLOG"
}

FAILED=0
ipt() {
    "$@" 2>>"$BOOTLOG" || {
        log "ERROR failed: $*"
        FAILED=1
    }
}

# Create (or empty) this module's chain and hook it at the top of OUTPUT.
setup_chain() {
    "$1" -w -t "$2" -N "$CHAIN" 2>/dev/null || ipt "$1" -w -t "$2" -F "$CHAIN"
    "$1" -w -t "$2" -C OUTPUT -j "$CHAIN" 2>/dev/null ||
        ipt "$1" -w -t "$2" -I OUTPUT 1 -j "$CHAIN"
}

# Adds a rule to this module's chain unless it is there, so a retry adds only
# the rules that failed before. OP is -A to append or -I to insert at the top.
add_rule() {
    BIN=$1 TABLE=$2 OP=$3
    shift 3
    "$BIN" -w -t "$TABLE" -C "$CHAIN" "$@" 2>/dev/null ||
        ipt "$BIN" -w -t "$TABLE" "$OP" "$CHAIN" "$@"
}

add_uid_rules() {
    # Default-deny: the UID may only reach the local Xray listeners. The filter
    # table sees packets after the nat REDIRECT below, so redirected traffic
    # passes, while all other traffic, including any IPv6 or UDP, is rejected.
    # If Xray is not running, the redirected traffic fails too.
    # The exceptions go to the top, so a retry still puts them before REJECT.
    add_rule iptables filter -I -m owner --uid-owner "$1" \
        -p tcp -d 127.0.0.1 --dport 12345 -j RETURN
    add_rule iptables filter -I -m owner --uid-owner "$1" \
        -p udp -d 127.0.0.1 --dport 10853 -j RETURN
    add_rule iptables filter -A -m owner --uid-owner "$1" -j REJECT
    add_rule ip6tables filter -A -m owner --uid-owner "$1" -j REJECT

    # IPv4 TCP and plain DNS -> Xray.
    add_rule iptables nat -A -m owner --uid-owner "$1" \
        -p tcp -j REDIRECT --to-ports 12345
    add_rule iptables nat -A -m owner --uid-owner "$1" \
        -p udp --dport 53 -j REDIRECT --to-ports 10853
}

# Users have one file each here, readable long before PackageManager is up.
USERS_DIR="/data/system/users"
# UIDs that already have rules, with spaces around each.
FILTERED=" "

# Prints the IDs of all Android users: the main user, work profiles, Private
# space, and secondary users.
user_ids() {
    FOUND=0
    for F in "$USERS_DIR"/*.xml; do
        U="${F##*/}"
        U="${U%.xml}"
        case "$U" in ''|*[!0-9]*) continue ;; esac
        echo "$U"
        FOUND=1
    done
    [ "$FOUND" = 1 ] || echo 0
}

# Adds rules for the Play Store UID of every user. A user's UID is its user ID
# times 100000 plus the app ID, so the Play Store of a user that does not have
# it yet is blocked as soon as it is installed.
filter_app_id() {
    for U in $(user_ids); do
        TARGET=$((U * 100000 + $1))
        case "$FILTERED" in *" $TARGET "*) continue ;; esac
        # Remember the UID only once all its rules are in, so the watchdog
        # retries the rest.
        WAS_FAILED=$FAILED
        FAILED=0
        add_uid_rules "$TARGET"
        if [ "$FAILED" = 0 ]; then
            FILTERED="$FILTERED$TARGET "
            log "blocking Play Store UID=$TARGET of user $U from $2"
        else
            log "ERROR rules for Play Store UID=$TARGET of user $U are incomplete; retrying"
        fi
        [ "$WAS_FAILED" = 0 ] || FAILED=1
    done
}

packages_list_app_id() {
    sed -n 's/^com\.android\.vending \([0-9][0-9]*\) .*/\1/p' /data/system/packages.list 2>/dev/null | head -n1
}

download_users() {
    [ -f "$DOWNLOAD_MARKER" ] || return 0
    if [ -s "$DOWNLOAD_MARKER" ]; then cat "$DOWNLOAD_MARKER"; else echo 0; fi
}

package_manager_uid() {
    LINE="$(cmd package list packages -U 2>/dev/null | grep '^package:com.android.vending ' | head -n1)"
    UIDS="${LINE##*uid:}"
    case "${UIDS%%,*}" in
        ''|*[!0-9]*) ;;
        *) echo "${UIDS%%,*}" ;;
    esac
}

start_xray() {
    "$XRAY" run -c "$CONFIG" >/dev/null 2>&1 &
    XRAY_PID=$!
    echo "$XRAY_PID" > "$PIDFILE"
    log "started xray pid=$XRAY_PID"
}

log "starting"

setup_chain iptables filter
setup_chain ip6tables filter
setup_chain iptables nat

# Block before the Play Store can start. packages.list is left over from the
# previous boot and is readable long before PackageManager is up. It lists the
# app ID, which is also the UID of user 0.
APP_ID="$(packages_list_app_id)"
[ -z "$APP_ID" ] || filter_app_id "$APP_ID" packages.list

# Reuse Xray only if the PID actually belongs to this module's binary.
if [ -f "$PIDFILE" ]; then
    OLD_PID="$(cat "$PIDFILE" 2>/dev/null)"
    OLD_EXE=""
    [ -n "$OLD_PID" ] && OLD_EXE="$(readlink "/proc/$OLD_PID/exe" 2>/dev/null)"
    if [ -n "$OLD_PID" ] && [ "$OLD_EXE" = "$XRAY" ]; then
        log "xray already running pid=$OLD_PID"
    else
        log "discarding stale pidfile pid=${OLD_PID:-none} exe=${OLD_EXE:-none}"
        rm -f "$PIDFILE"
    fi
fi

if [ ! -f "$PIDFILE" ]; then
    start_xray
fi

I=0
while ! ss -lnt 2>/dev/null | grep -q '127\.0\.0\.1:12345'; do
    I=$((I + 1))
    if [ "$I" -ge 15 ]; then
        log "ERROR xray did not listen on 127.0.0.1:12345; Play Store traffic stays blocked"
        break
    fi
    sleep 1
done

# Confirm the UID once PackageManager is up.
PM_UID=""
I=0
while [ "$I" -lt 90 ]; do
    PM_UID="$(package_manager_uid)"
    [ -n "$PM_UID" ] && break
    I=$((I + 1))
    sleep 1
done

if [ -n "$PM_UID" ] && [ "$((PM_UID % 100000))" != "$APP_ID" ]; then
    [ -z "$APP_ID" ] || log "WARNING packages.list app ID $APP_ID differs from PackageManager"
    APP_ID=$((PM_UID % 100000))
    filter_app_id "$APP_ID" PackageManager
fi

if [ -z "$APP_ID" ]; then
    log "ERROR could not resolve com.android.vending UID; no firewall rules installed"
    exit 1
fi

if [ "$FAILED" = "1" ]; then
    log "ERROR some firewall rules failed; filtering is incomplete"
else
    log "rules installed"
fi

# The Play Store's DownloadService crashes on this setup when it attempts a
# systemExempted foreground service without the required exemption. This
# component is not required by the tested minimal Play Integrity path.
# Only mark it as module-owned if it was enabled before we changed it.
# This runs before the users are unlocked, when queries hide components that
# are not direct-boot aware, so ask for both kinds (MATCH_DIRECT_BOOT_AWARE |
# MATCH_DIRECT_BOOT_UNAWARE). Disabled components stay hidden, and so does the
# service of a user without the Play Store.
DOWNLOAD_CHECKED=" "
disable_download_service() {
    for U in $(user_ids); do
        case "$DOWNLOAD_CHECKED" in *" $U "*) continue ;; esac
        if ! ENABLED="$(cmd package query-services --brief --components --user "$U" \
                --query-flags 786432 -n "$DOWNLOAD_COMPONENT" 2>/dev/null)"; then
            log "WARNING could not query Play Store DownloadService of user $U"
        elif echo "$ENABLED" | grep -Fq "$DOWNLOAD_COMPONENT"; then
            if pm disable --user "$U" "$DOWNLOAD_COMPONENT" >/dev/null 2>&1; then
                # shellcheck disable=SC2046 # one user ID per word
                printf '%s\n' $(download_users | grep -vx "$U") "$U" > "$DOWNLOAD_MARKER"
                log "disabled Play Store DownloadService of user $U"
                DOWNLOAD_CHECKED="$DOWNLOAD_CHECKED$U "
            else
                log "WARNING could not disable Play Store DownloadService of user $U"
            fi
        else
            log "Play Store DownloadService of user $U already disabled or not installed"
            DOWNLOAD_CHECKED="$DOWNLOAD_CHECKED$U "
        fi
    done
}

disable_download_service

# DownloadService is disabled, so the Play Store needs no device-idle
# exemption. playstore_base skips adding it while this module is enabled; this
# removes an entry left over from earlier boots.
I=0
while [ "$I" -lt 180 ] && [ "$(getprop sys.boot_completed)" != "1" ]; do
    I=$((I + 1))
    sleep 1
done

if [ "$(getprop sys.boot_completed)" = "1" ]; then
    dumpsys deviceidle whitelist -com.android.vending >/dev/null 2>&1

    if [ "$(dumpsys deviceidle whitelist =com.android.vending 2>/dev/null)" = "false" ]; then
        log "Play Store removed from device-idle whitelist"
    else
        log "WARNING could not confirm Play Store device-idle whitelist removal"
    fi
else
    log "WARNING boot completion not observed; device-idle whitelist unchanged"
fi

# Turn the filter back on when a pause from the Action button (toggle.sh) ends.
#
# The rules send all Play Store traffic to Xray, so without Xray the Play Store,
# and Play Integrity with it, has no network until the next reboot. Restart
# Xray when it exits, waiting twice as long after each restart that does not
# last, so a broken binary does not fill the log.
DELAY="$WATCH_SECONDS"
WAITED=0
while sleep "$WATCH_SECONDS"; do
    [ ! -f "$PAUSED" ] || sh "$MODDIR/toggle.sh" resume >/dev/null
    # Block the Play Store of users created since boot, and follow a new app ID.
    ID="$(packages_list_app_id)"
    [ -z "$ID" ] || filter_app_id "$ID" packages.list
    [ -f "$PAUSED" ] || disable_download_service

    WAITED=$((WAITED + WATCH_SECONDS))
    [ "$WAITED" -ge "$DELAY" ] || continue
    WAITED=0
    PID="$(cat "$PIDFILE" 2>/dev/null)"
    if [ -n "$PID" ] && [ "$(readlink "/proc/$PID/exe" 2>/dev/null)" = "$XRAY" ]; then
        DELAY="$WATCH_SECONDS"
        continue
    fi
    log "xray pid=${PID:-none} is not running; restarting"
    start_xray
    DELAY=$((DELAY * 2))
    [ "$DELAY" -le "$WATCH_MAX_SECONDS" ] || DELAY="$WATCH_MAX_SECONDS"
done
