#!/system/bin/sh

# Posts a notification when OhMyKeymint's keybox has expired or Google has
# revoked it. Downloads Google's revocation list once a day and changes nothing.

MODDIR=${0%/*}
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$MODDIR/common.sh"
OMK_MODULE="/data/adb/modules/oh_my_keymint"
KEYBOX="/data/misc/keystore/omk/keybox.xml"
STATE="/data/adb/omk_keybox_updater"
STATUS="$STATE/status.json"
# sleep stops while the phone is suspended, so wake often and go by the clock.
INTERVAL=300

export LC_ALL=C
umask 077

# Refreshes the cached revocation list. A stale list stays correct, since
# Google does not lift revocations, so keep it when the download fails.
refresh() {
    command -v curl > /dev/null && mkdir -p "$STATE" && chmod 700 "$STATE" || return 1
    if fetch "$STATUS_URL" "$STATUS.tmp" && grep -q '"entries"' "$STATUS.tmp"; then
        mv -f "$STATUS.tmp" "$STATUS"
        return
    fi
    rm -f "$STATUS.tmp"
    return 1
}

# Prints "revoked <serial>" or "expired <notAfter>" for the current keybox, in
# that order, or nothing while it is valid.
problems() {
    now=$(date -u +%Y%m%d%H%M%S)
    certs=$(awk -f "$MODDIR/keybox.awk" "$KEYBOX" 2>/dev/null | while read -r kind value; do
        [ "$kind" = CERT ] || continue
        printf '%s' "$value" | base64 -d 2>/dev/null | od -An -v -tx1 | awk -v now="$now" -f "$MODDIR/certinfo.awk"
    done)
    if [ -s "$STATUS" ]; then
        echo "$certs" | while read -r hex dec _; do
            [ -n "$dec" ] && grep -q -e "\"$hex\"" -e "\"$dec\"" "$STATUS" && echo "revoked $hex"
        done
    fi
    # The keybox stops working when its first certificate expires.
    echo "$certs" | awk '$5 == "expired" && (first == "" || $4 + 0 < first + 0) { first = $4 }
        END { if (first != "") print "expired", first }'
}

active() {
    for module in "$MODDIR" "$OMK_MODULE"; do
        [ -d "$module" ] && [ ! -e "$module/disable" ] && [ ! -e "$module/remove" ] || return 1
    done
}

notify() {
    case "$1" in
        revoked) title="Keybox revoked" text="Google revoked the OhMyKeymint keybox." ;;
        *) title="Keybox expired" text="The OhMyKeymint keybox expired on $(when "$2")." ;;
    esac
    text="$text Tap the Action button of OhMyKeymint Keybox Updater in your root manager to install a newer one."
    post="cmd notification post -S bigtext -t '$title' omk_keybox_updater '$text'"
    # Android accepts the command from root but shows nothing, so post as shell.
    su 2000 -c "$post" > /dev/null 2>&1
}

until [ "$(getprop sys.boot_completed)" = 1 ]; do
    sleep 5
done

# Download the list after boot and then once per UTC day, retrying on failure.
# Notify once per problem, and again after each reboot while it lasts.
fetched=""
notified=""
while :; do
    if active; then
        today=$(date -u +%Y%m%d)
        if [ "$today" != "$fetched" ] && refresh; then
            fetched=$today
        fi
        problem=$(problems | head -n 1)
        if [ "$problem" != "$notified" ]; then
            # shellcheck disable=SC2086 # split into kind and value
            if [ -z "$problem" ] || notify $problem; then
                notified=$problem
            fi
        fi
    fi
    sleep "$INTERVAL"
done
