#!/system/bin/sh
# Shared by update.sh, patchlevels.sh, and service.sh, which set MODDIR before
# they source it.
# shellcheck disable=SC2034 # used by the scripts that source this file

OMK_MODULE="/data/adb/modules/oh_my_keymint"
OMK_DIR="/data/misc/keystore/omk"
OMK_CONFIG="$OMK_DIR/config.toml"
OMK_LOG="$OMK_DIR/logs/keymint.log"
KEYBOX="$OMK_DIR/keybox.xml"
STATE="/data/adb/omk_keybox_updater"
BACKUPS="$STATE/backups"
STATUS="$STATE/status.json"
STATUS_URL="https://android.googleapis.com/attestation/status"
WAIT_SECONDS=15

export LC_ALL=C
# Backups hold private keys and OhMyKeymint's secrets.
umask 077

say() { echo "$*"; }
fail() {
    echo "! $*"
    exit 1
}

# YYYYMMDDHHMMSS -> YYYY-MM-DD HH:MM UTC
when() { echo "$1" | sed 's/^\(....\)\(..\)\(..\)\(..\)\(..\).*/\1-\2-\3 \4:\5 UTC/'; }

fetch() {
    # -q ignores ~/.curlrc, and --noproxy ignores the proxy variables.
    curl -q -fsSL --proto '=https' --noproxy '*' --connect-timeout 15 --max-time 60 \
        --max-filesize 4194304 -o "$2" "$1" 2>&1 && [ -s "$2" ] && return
    rm -f "$2"
    return 1
}

# Refreshes the cached revocation list. A stale list can miss new revocations,
# but is better than none, so keep it when the download fails.
refresh() {
    mkdir -p "$STATE"
    fetch "$STATUS_URL" "$STATUS.tmp.$$" && grep -q '"entries"' "$STATUS.tmp.$$" &&
        mv -f "$STATUS.tmp.$$" "$STATUS" && return
    rm -f "$STATUS.tmp.$$"
    return 1
}

# Puts $1 in brackets before the module description, which root managers show.
# awk replaces the previous brackets: dash and BusyBox ash garble some UTF-8
# bytes in ${var#pattern}. No [] in the patterns: the root managers' x86_64
# BusyBox crashes when it compares one with an emoji.
set_description() {
    prop="$MODDIR/module.prop"
    ! grep -qF "description=[$1] " "$prop" || return 0
    awk -v status="$1" '/^description=/ {
            d = substr($0, 13)
            if (substr(d, 1, 1) == "[") d = substr(d, index(d, "] ") + 2)
            $0 = "description=[" status "] " d
        } { print }' "$prop" > "$prop.$$" && chmod 0644 "$prop.$$" && mv -f "$prop.$$" "$prop"
    rm -f "$prop.$$"
}

enabled() {
    [ -d "$1" ] && [ ! -e "$1/disable" ] && [ ! -e "$1/remove" ]
}

# Play Integrity Fork uses the ID playintegrityfork after v19.
PIF_MODULE="/data/adb/modules/playintegrityfork"
enabled "$PIF_MODULE" || PIF_MODULE="/data/adb/modules/playintegrityfix"
PIF_PROFILE="$PIF_MODULE/custom.pif.prop"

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

# Prints the security patch that the Play Integrity Fork profile sets, as
# YYYY-MM-DD, or nothing when the profile sets none.
profile_patch() {
    sed -n 's/^[[:space:]]*ro\.build\.version\.security_patch=\([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]\)[[:space:]]*$/\1/p' \
        "$PIF_PROFILE" 2>/dev/null | tail -n 1
}

# Copies $1 to $BACKUPS and keeps the five newest copies. Sets BACKUP to the
# copy, or to nothing if $1 does not exist, and sets the owner, mode, and SELinux
# label that place gives the new file.
back_up() {
    OWNER=$(stat -c %u:%g "$1" 2>/dev/null) || OWNER=1017:1017
    MODE=$(stat -c %a "$1" 2>/dev/null) || MODE=600
    # shellcheck disable=SC2012 # toybox stat has no SELinux context field
    CONTEXT=$(ls -Z "$1" 2>/dev/null | awk '{ print $1 }')
    case "$CONTEXT" in u:object_r:*) ;; *) CONTEXT=u:object_r:keystore_data_file:s0 ;; esac
    BACKUP=""
    [ -f "$1" ] || return 0
    name=${1##*/}
    BACKUP="$BACKUPS/${name%.*}-$(date -u +%Y%m%d-%H%M%S)-$$.${name##*.}"
    { mkdir -p "$BACKUPS" && cp "$1" "$BACKUP"; } || fail "Could not back up $1. Nothing changed."
    # Backup names sort by date, so the oldest come first and the new one stays.
    set -- "$BACKUPS/${name%.*}"-*."${name##*.}"
    while [ "$#" -gt 5 ]; do
        [ "$1" = "$BACKUP" ] || rm -f "$1"
        shift
    done
}

# Replaces $2 with a copy of $1 in one rename.
place() {
    tmp="${2%/*}/.${2##*/}.tmp-$$"
    LOG_POS=$(wc -c < "$OMK_LOG" 2>/dev/null || echo 0)
    cp "$1" "$tmp" && chown "$OWNER" "$tmp" && chmod "$MODE" "$tmp" &&
        chcon "$CONTEXT" "$tmp" && mv -f "$tmp" "$2" && return
    rm -f "$tmp"
    return 1
}

# Waits for OhMyKeymint to reload the file that place replaced. Passes the new
# log lines to the script's reload_result, which sets RESULT once they show the
# outcome. Otherwise sets RESULT to timeout.
await_reload() {
    RESULT=""
    i=0
    while [ "$i" -lt "$WAIT_SECONDS" ]; do
        sleep 1
        # OhMyKeymint can start a new log.
        [ "$(wc -c < "$OMK_LOG" 2>/dev/null || echo 0)" -ge "$LOG_POS" ] || LOG_POS=0
        reload_result "$(tail -c +"$((LOG_POS + 1))" "$OMK_LOG" 2>/dev/null)"
        [ -z "$RESULT" ] || return 0
        i=$((i + 1))
    done
    RESULT="timeout"
}
