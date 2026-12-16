#!/system/bin/sh

# Posts a notification when OhMyKeymint's keybox has expired or Google has
# revoked it, and when the Play Integrity Fork profile is about to expire.
# Downloads Google's revocation list once a day and changes nothing.

MODDIR=${0%/*}
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$MODDIR/common.sh"
OMK_MODULE="/data/adb/modules/oh_my_keymint"
KEYBOX="/data/misc/keystore/omk/keybox.xml"
OMK_CONFIG="/data/misc/keystore/omk/config.toml"
STATE="/data/adb/omk_keybox_updater"
STATUS="$STATE/status.json"
PIF_MODULE="/data/adb/modules/playintegrityfix"
PIF_PROFILE="$PIF_MODULE/custom.pif.prop"
# Warn this many days before the keybox or profile expires.
KEYBOX_WARN_DAYS=2
PIF_WARN_DAYS=3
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

# Prints "revoked <serial>", "expired <notAfter>", or "expiring <notAfter>" for
# the current keybox, in that order, or nothing while it is valid beyond
# KEYBOX_WARN_DAYS.
problems() {
    now=$(date -u +%Y%m%d%H%M%S)
    # Shell arithmetic can be 32-bit, so add the seconds in awk.
    soon=$(awk -v now="$(date +%s)" -v days="$KEYBOX_WARN_DAYS" 'BEGIN { printf "%d", now + days * 86400 }')
    soon=$(date -u -d "@$soon" +%Y%m%d%H%M%S)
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
    echo "$certs" | awk -v soon="$soon" '
        $5 == "expired" && (expired == "" || $4 + 0 < expired + 0) { expired = $4 }
        $5 == "valid" && $4 + 0 <= soon + 0 && (expiring == "" || $4 + 0 < expiring + 0) { expiring = $4 }
        END {
            if (expired != "") print "expired", expired
            else if (expiring != "") print "expiring", expiring
        }'
}

# Prints "expiring <date>" or "expired <date>" when the Play Integrity Fork
# profile is within PIF_WARN_DAYS of the estimated expiry that autopif4.sh
# writes into it, or on or past that date.
profile_problem() {
    expiry=$(sed -n 's/^# Estimated Expiry: \([0-9]\{4\}\)-\([0-9][0-9]\)-\([0-9][0-9]\)[[:space:]]*$/\1\2\3/p' \
        "$PIF_PROFILE" 2>/dev/null | tail -n 1)
    [ -n "$expiry" ] || return 0
    today=$(date -u +%Y%m%d)
    # Shell arithmetic can be 32-bit, so add the seconds in awk.
    soon=$(awk -v now="$(date +%s)" -v days="$PIF_WARN_DAYS" 'BEGIN { printf "%d", now + days * 86400 }')
    soon=$(date -u -d "@$soon" +%Y%m%d)
    date=$(echo "$expiry" | sed 's/^\(....\)\(..\)/\1-\2-/')
    if [ "$today" -ge "$expiry" ]; then
        echo "expired $date"
    elif [ "$soon" -ge "$expiry" ]; then
        echo "expiring $date"
    fi
}

# Prints "<pif_patch>" when Play Integrity Fork sets an active security patch
# and OhMyKeymint's config.toml does not match it on boot, OS, and vendor patch
# levels.
patch_mismatch() {
    [ -f "$PIF_PROFILE" ] && [ -f "$OMK_CONFIG" ] || return 0
    pif_patch=$(sed -n 's/^[[:space:]]*ro\.build\.version\.security_patch=\([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]\)[[:space:]]*$/\1/p' \
        "$PIF_PROFILE" 2>/dev/null | tail -n 1)
    [ -n "$pif_patch" ] || return 0
    sec_patch=$(sed -n 's/^[[:space:]]*security_patch[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
        "$OMK_CONFIG" 2>/dev/null | tail -n 1)
    for key in boot_patchlevel os_patchlevel vendor_patchlevel; do
        val=$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" \
            "$OMK_CONFIG" 2>/dev/null | tail -n 1)
        [ "$key" = os_patchlevel ] && [ "$val" = auto ] && val=$sec_patch
        if [ "$val" != "$pif_patch" ]; then
            echo "$pif_patch"
            return 0
        fi
    done
}

enabled() {
    [ -d "$1" ] && [ ! -e "$1/disable" ] && [ ! -e "$1/remove" ]
}

# Android accepts the command from root but shows nothing, so post as shell.
post() {
    su 2000 -c "cmd notification post -S bigtext -t '$2' $1 '$3'" > /dev/null 2>&1
}

notify_keybox() {
    case "$1" in
        revoked) title="Keybox revoked" text="Google revoked the OhMyKeymint keybox." ;;
        expired) title="Keybox expired" text="The OhMyKeymint keybox expired on $(when "$2")." ;;
        *) title="Keybox expires soon" text="The OhMyKeymint keybox expires on $(when "$2")." ;;
    esac
    post omk_keybox_updater "$title" \
        "$text Tap the Action button of OhMyKeymint Keybox Updater in your root manager to install a newer one."
}

notify_profile() {
    case "$1" in
        expired) title="Play Integrity profile expired" text="The Play Integrity Fork profile expired on $2." ;;
        *) title="Play Integrity profile expires soon" text="The Play Integrity Fork profile expires on $2." ;;
    esac
    post omk_keybox_updater_pif "$title" \
        "$text The date is an estimate. Update custom.pif.prop, or tap the Action button of Play Integrity Fork if you use its default device profile."
}

notify_patch() {
    post omk_keybox_updater_patch "OhMyKeymint patch level mismatch" \
        "Play Integrity Fork uses $1, but OhMyKeymint config.toml does not match. Set boot_patchlevel, os_patchlevel, and vendor_patchlevel to $1."
}

until [ "$(getprop sys.boot_completed)" = 1 ]; do
    sleep 5
done

# Download the list after boot and then once per UTC day, retrying on failure.
# Notify once per problem, and again after each reboot while it lasts.
fetched=""
notified=""
profile_notified=""
patch_notified=""
while :; do
    if enabled "$MODDIR" && enabled "$OMK_MODULE"; then
        today=$(date -u +%Y%m%d)
        if [ "$today" != "$fetched" ] && refresh; then
            fetched=$today
        fi
        problem=$(problems | head -n 1)
        if [ "$problem" != "$notified" ]; then
            # shellcheck disable=SC2086 # split into kind and value
            if [ -z "$problem" ] || notify_keybox $problem; then
                notified=$problem
            fi
        fi
    fi
    if enabled "$MODDIR" && enabled "$PIF_MODULE"; then
        problem=$(profile_problem)
        if [ "$problem" != "$profile_notified" ]; then
            # shellcheck disable=SC2086 # split into kind and date
            if [ -z "$problem" ] || notify_profile $problem; then
                profile_notified=$problem
            fi
        fi
    fi
    if enabled "$MODDIR" && enabled "$OMK_MODULE" && enabled "$PIF_MODULE"; then
        problem=$(patch_mismatch)
        if [ "$problem" != "$patch_notified" ]; then
            if [ -z "$problem" ] || notify_patch "$problem"; then
                patch_notified=$problem
            fi
        fi
    fi
    sleep "$INTERVAL"
done
