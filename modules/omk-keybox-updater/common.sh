#!/system/bin/sh
# Shared by update.sh, patchlevels.sh, and service.sh, which set MODDIR before
# they source it. omk_patch also needs OMK_CONFIG.
# shellcheck disable=SC2034 # used by the scripts that source this file

STATUS_URL="https://android.googleapis.com/attestation/status"

# YYYYMMDDHHMMSS -> YYYY-MM-DD HH:MM UTC
when() { echo "$1" | sed 's/^\(....\)\(..\)\(..\)\(..\)\(..\).*/\1-\2-\3 \4:\5 UTC/'; }

fetch() {
    # -q ignores ~/.curlrc, and --noproxy ignores the proxy variables.
    if curl -q -fsSL --proto '=https' --noproxy '*' --connect-timeout 15 --max-time 60 \
        --max-filesize 4194304 -o "$2" "$1" 2>&1 && [ -s "$2" ]; then
        return 0
    fi
    rm -f "$2"
    return 1
}

# Puts $1 in brackets before the module description, which root managers show.
# awk replaces the previous brackets: dash and BusyBox ash garble some UTF-8
# bytes in ${var#pattern}. No [] in the patterns: the root managers' x86_64
# BusyBox crashes when it compares one with an emoji.
set_description() {
    prop="$MODDIR/module.prop"
    [ -f "$prop" ] || return 0
    if ! awk -v status="$1" '/^description=/ {
            d = substr($0, 13)
            if (substr(d, 1, 1) == "[") d = substr(d, index(d, "] ") + 2)
            $0 = "description=[" status "] " d
        } { print }' "$prop" > "$prop.$$"; then
        rm -f "$prop.$$"
        return 1
    fi
    if cmp -s "$prop.$$" "$prop"; then
        rm -f "$prop.$$"
    else
        chmod 0644 "$prop.$$" && mv -f "$prop.$$" "$prop"
    fi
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
