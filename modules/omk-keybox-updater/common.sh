#!/system/bin/sh
# Shared by update.sh and service.sh, which set MODDIR before they source it.
# shellcheck disable=SC2034 # used by the scripts that source this file

STATUS_URL="https://android.googleapis.com/attestation/status"

# YYYYMMDDHHMMSS -> YYYY-MM-DD HH:MM UTC
when() { echo "$1" | sed 's/^\(....\)\(..\)\(..\)\(..\)\(..\).*/\1-\2-\3 \4:\5 UTC/'; }

fetch() {
    # -q skips ~/.curlrc, so neither it nor proxy variables change the download.
    if curl -q -fsSL --proto '=https' --noproxy '*' --connect-timeout 15 --max-time 60 \
        --max-filesize 4194304 -o "$2" "$1" 2>/dev/null && [ -s "$2" ]; then
        return 0
    fi
    rm -f "$2"
    return 1
}

# Puts $1 in brackets before the module description, which root managers show.
# awk replaces the previous brackets: dash and BusyBox ash garble some UTF-8
# bytes in ${var#pattern}.
set_description() {
    prop="$MODDIR/module.prop"
    [ -f "$prop" ] || return 0
    if ! awk -v status="$1" '/^description=/ {
            d = substr($0, 13)
            sub(/^\[[^]]*\] /, "", d)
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
