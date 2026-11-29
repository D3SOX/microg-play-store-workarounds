#!/system/bin/sh
# Shared by update.sh and service.sh.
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
