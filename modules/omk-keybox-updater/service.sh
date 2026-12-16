#!/system/bin/sh

# Posts a notification when OhMyKeymint's keybox has expired or Google has
# revoked it, and when the Play Integrity Fork profile is about to expire, and
# shows the results in the module description. Downloads Google's revocation
# list once a day and changes nothing.
#   service.sh           check after boot and then every few minutes
#   service.sh --status  update the description once (update.sh runs this)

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
    if fetch "$STATUS_URL" "$STATUS.tmp.$$" && grep -q '"entries"' "$STATUS.tmp.$$"; then
        mv -f "$STATUS.tmp.$$" "$STATUS"
        return
    fi
    rm -f "$STATUS.tmp.$$"
    return 1
}

# Prints "revoked <serial>", "expired <notAfter>", "invalid", "expiring
# <notAfter>", or "valid <notAfter>" for the current keybox, in that order.
# "invalid" means that a certificate is not valid yet or cannot be parsed, and
# "expiring" that one expires within KEYBOX_WARN_DAYS. Prints nothing without a
# readable keybox.
keybox_states() {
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
        $5 == "valid" && (first == "" || $4 + 0 < first + 0) { first = $4 }
        NF > 0 && (NF != 5 || $5 == "future") { invalid = 1 }
        END {
            if (expired != "") print "expired", expired
            else if (invalid) print "invalid"
            else if (first != "" && first + 0 <= soon + 0) print "expiring", first
            else if (first != "") print "valid", first
        }'
}

# Prints "expiring <date>" or "expired <date>" when the Play Integrity Fork
# profile is within PIF_WARN_DAYS of the estimated expiry that autopif4.sh
# writes into it, or on or past that date, and "valid <date>" before that.
profile_state() {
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
    else
        echo "valid $date"
    fi
}

# Prints the date that OhMyKeymint uses for its patch level $1 (security_patch,
# os_patchlevel, vendor_patchlevel, or boot_patchlevel) as YYYY-MM-DD, as its
# CONFIGURATION.md describes, or nothing when it cannot tell. A boot patch level
# of "auto" comes from the boot image's vbmeta, which this does not read.
omk_patch() {
    value=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$OMK_CONFIG" 2>/dev/null | tail -n 1)
    case "$value" in
        latest) date +%Y-%m-05 ;;
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) echo "$value" ;;
        # A decimal boot patch level, such as 20261205.
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) echo "$value" | sed 's/^\(....\)\(..\)/\1-\2-/' ;;
        auto | '')
            case "$1" in
                security_patch) getprop ro.build.version.security_patch ;;
                os_patchlevel) omk_patch security_patch ;;
                vendor_patchlevel)
                    vendor=$(getprop ro.vendor.build.security_patch)
                    if [ -n "$vendor" ]; then echo "$vendor"; else omk_patch os_patchlevel; fi
                    ;;
            esac
            ;;
    esac
}

# Prints "<pif_patch>" when Play Integrity Fork sets an active security patch
# and OhMyKeymint's boot, OS, or vendor patch level is known and differs.
patch_mismatch() {
    [ -f "$PIF_PROFILE" ] && [ -f "$OMK_CONFIG" ] || return 0
    pif_patch=$(sed -n 's/^[[:space:]]*ro\.build\.version\.security_patch=\([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]\)[[:space:]]*$/\1/p' \
        "$PIF_PROFILE" 2>/dev/null | tail -n 1)
    [ -n "$pif_patch" ] || return 0
    for key in boot_patchlevel os_patchlevel vendor_patchlevel; do
        val=$(omk_patch "$key")
        if [ -n "$val" ] && [ "$val" != "$pif_patch" ]; then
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

# Sets keybox, profile, and patch to the result of each check, or to "off" when
# a module it needs is disabled.
check() {
    keybox=off profile=off patch=off
    if enabled "$OMK_MODULE"; then
        keybox=$(keybox_states | head -n 1)
    fi
    if enabled "$PIF_MODULE"; then
        profile=$(profile_state)
    fi
    if enabled "$OMK_MODULE" && enabled "$PIF_MODULE"; then
        patch=$(patch_mismatch)
    fi
}

# Adds a sentence for show_status. $1 is ok, warn, or fail.
add_status() {
    status_text="${status_text:+$status_text. }$2"
    case "$1" in
        fail) status_icon="❌" ;;
        warn) [ "$status_icon" = "❌" ] || status_icon="⚠️" ;;
    esac
}

show_status() {
    status_icon="✅" status_text=""
    # shellcheck disable=SC2086 # split into kind and value
    set -- $keybox
    case "$1" in
        off) add_status warn "OhMyKeymint is disabled" ;;
        revoked) add_status fail "Keybox revoked" ;;
        expired) add_status fail "Keybox expired on $(when "$2" | cut -d ' ' -f 1)" ;;
        invalid) add_status fail "Keybox has a certificate that is not valid yet or cannot be read" ;;
        expiring) add_status warn "Keybox expires on $(when "$2" | cut -d ' ' -f 1)" ;;
        valid) add_status ok "Keybox valid until $(when "$2" | cut -d ' ' -f 1)" ;;
        *) add_status warn "No readable keybox" ;;
    esac
    # shellcheck disable=SC2086 # split into kind and date
    set -- $profile
    case "$1" in
        expired) add_status fail "Profile expired on $2" ;;
        expiring) add_status warn "Profile expires on $2" ;;
        valid) add_status ok "Profile valid until about $2" ;;
    esac
    case "$patch" in
        off | '') ;;
        *) add_status warn "Patch levels differ from the profile" ;;
    esac
    set_description "$status_icon $status_text"
}

if [ "$1" = --status ]; then
    check
    show_status
    exit 0
fi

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
    if enabled "$MODDIR"; then
        today=$(date -u +%Y%m%d)
        if enabled "$OMK_MODULE" && [ "$today" != "$fetched" ] && refresh; then
            fetched=$today
        fi
        check
        # The Action button reports an invalid certificate, the description shows it.
        case "$keybox" in off) ;; valid* | invalid) problem="" ;; *) problem=$keybox ;; esac
        if [ "$keybox" != off ] && [ "$problem" != "$notified" ]; then
            # shellcheck disable=SC2086 # split into kind and value
            if [ -z "$problem" ] || notify_keybox $problem; then
                notified=$problem
            fi
        fi
        case "$profile" in off) ;; valid*) problem="" ;; *) problem=$profile ;; esac
        if [ "$profile" != off ] && [ "$problem" != "$profile_notified" ]; then
            # shellcheck disable=SC2086 # split into kind and date
            if [ -z "$problem" ] || notify_profile $problem; then
                profile_notified=$problem
            fi
        fi
        if [ "$patch" != off ] && [ "$patch" != "$patch_notified" ]; then
            if [ -z "$patch" ] || notify_patch "$patch"; then
                patch_notified=$patch
            fi
        fi
        show_status
    fi
    sleep "$INTERVAL"
done
