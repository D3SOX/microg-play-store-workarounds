#!/system/bin/sh

# Sets OhMyKeymint's boot, OS, and vendor patch levels to the security patch of
# the Play Integrity Fork profile. Runs on demand from the module's Action
# button, after update.sh. OhMyKeymint applies new patch levels without a
# reboot. service.sh only notifies.

MODDIR=${0%/*}
OMK_MODULE="/data/adb/modules/oh_my_keymint"
OMK_DIR="/data/misc/keystore/omk"
OMK_CONFIG="$OMK_DIR/config.toml"
OMK_LOG="$OMK_DIR/logs/keymint.log"
PIF_MODULE="/data/adb/modules/playintegrityfix"
PIF_PROFILE="$PIF_MODULE/custom.pif.prop"
STATE="/data/adb/omk_keybox_updater"
BACKUPS="$STATE/backups"
KEEP_BACKUPS=5
WAIT_SECONDS=15
KEYS="boot_patchlevel os_patchlevel vendor_patchlevel"
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$MODDIR/common.sh"

export LC_ALL=C
umask 077

say() { echo "$*"; }
fail() {
    echo "! $*"
    exit 1
}

# Waits for OhMyKeymint to reload config.toml. Sets RESULT to ok, rejected,
# restart, or timeout.
await_reload() {
    i=0
    while [ "$i" -lt "$WAIT_SECONDS" ]; do
        sleep 1
        size=$(wc -c < "$OMK_LOG" 2>/dev/null || echo 0)
        [ "$size" -ge "$LOG_POS" ] || LOG_POS=0
        case "$(tail -c +"$((LOG_POS + 1))" "$OMK_LOG" 2>/dev/null)" in
            *"failed to read changed config"* | *"failed to parse changed config"* | \
                *"failed to resolve changed patch levels"* | *"failed to apply config update"*)
                RESULT=rejected
                return
                ;;
            *"Trust config changed on disk beyond patch levels"*) RESULT=restart; return ;;
            *"config updated via"*) RESULT=ok; return ;;
        esac
        i=$((i + 1))
    done
    RESULT="timeout"
}

# Replaces config.toml in one rename, with the owner, mode, and SELinux label of
# the old file.
place() {
    tmp="$OMK_DIR/.config.toml.tmp-$$"
    LOG_POS=$(wc -c < "$OMK_LOG" 2>/dev/null || echo 0)
    if cp "$1" "$tmp" && chown "$OWNER" "$tmp" && chmod "$MODE" "$tmp" &&
        chcon "$CONTEXT" "$tmp" && mv -f "$tmp" "$OMK_CONFIG"; then
        return 0
    fi
    rm -f "$tmp"
    return 1
}

[ "$(id -u)" = 0 ] || fail "Run this as root."
# update.sh already says when OhMyKeymint is missing.
enabled "$OMK_MODULE" || exit 0
say "- Checking OhMyKeymint's patch levels"
if ! enabled "$PIF_MODULE"; then
    say "  Play Integrity Fork is not enabled. Nothing changed."
    exit 0
fi
PATCH=$(profile_patch)
if [ -z "$PATCH" ]; then
    say "  The Play Integrity Fork profile sets no security patch. Nothing changed."
    exit 0
fi
[ -f "$OMK_CONFIG" ] || fail "$OMK_CONFIG does not exist. Boot once with OhMyKeymint enabled."

# A boot patch level of "auto" comes from the boot image, so set it too.
CHANGE=""
for key in $KEYS; do
    [ "$(omk_patch "$key")" = "$PATCH" ] || CHANGE="$CHANGE $key"
done
if [ -z "$CHANGE" ]; then
    say "  They match the profile's $PATCH. Nothing changed."
    exit 0
fi

WORK=$(mktemp -d "${TMPDIR:-/data/local/tmp}/omk-patch.XXXXXX") || fail "Could not create a work directory."
trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' INT TERM

# Rewrites only the lines of the changed keys in [trust].
awk -v keys="$CHANGE " -v patch="$PATCH" '
    /^[[:space:]]*\[/ { trust = ($0 ~ /^[[:space:]]*\[trust\][[:space:]]*(#.*)?$/) }
    trust && /^[[:space:]]*[a-z_]+[[:space:]]*=/ {
        key = $0
        sub(/^[[:space:]]*/, "", key)
        sub(/[[:space:]]*=.*/, "", key)
        if (index(keys, " " key " ")) $0 = key " = \"" patch "\""
    }
    { print }' "$OMK_CONFIG" > "$WORK/config.toml" || fail "Could not read $OMK_CONFIG. Nothing changed."

# Every other line must stay as it was, and each changed key must appear once.
pattern='^[[:space:]]*(boot|os|vendor)_patchlevel[[:space:]]*='
grep -Ev "$pattern" "$OMK_CONFIG" > "$WORK/old.rest"
grep -Ev "$pattern" "$WORK/config.toml" > "$WORK/new.rest"
cmp -s "$WORK/old.rest" "$WORK/new.rest" || fail "Could not update $OMK_CONFIG safely. Nothing changed."
for key in $CHANGE; do
    [ "$(grep -c "^$key = \"$PATCH\"\$" "$WORK/config.toml")" = 1 ] ||
        fail "$OMK_CONFIG has no single $key line in [trust]. Set it to \"$PATCH\" yourself. Nothing changed."
done

OWNER=$(stat -c %u:%g "$OMK_CONFIG") || fail "Could not read the owner of $OMK_CONFIG. Nothing changed."
MODE=$(stat -c %a "$OMK_CONFIG") || fail "Could not read the mode of $OMK_CONFIG. Nothing changed."
# shellcheck disable=SC2012 # toybox stat has no SELinux context field
CONTEXT=$(ls -Z "$OMK_CONFIG" 2>/dev/null | awk '{ print $1 }')
case "$CONTEXT" in u:object_r:*) ;; *) CONTEXT=u:object_r:keystore_data_file:s0 ;; esac

# config.toml also holds OhMyKeymint's secrets, so only root can read the backups.
if ! mkdir -p "$BACKUPS" || ! chmod 700 "$STATE" "$BACKUPS"; then
    fail "Could not create $BACKUPS. Nothing changed."
fi
BACKUP="$BACKUPS/config-$(date -u +%Y%m%d-%H%M%S)-$$.toml"
cp "$OMK_CONFIG" "$BACKUP" || fail "Could not back up $OMK_CONFIG. Nothing changed."

for key in $CHANGE; do
    old=$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$OMK_CONFIG" | tail -n 1)
    say "  $key: $old -> \"$PATCH\""
done
place "$WORK/config.toml" || fail "Could not write $OMK_CONFIG. Nothing changed."

await_reload
case "$RESULT" in
    ok | restart | timeout)
        # Backup names sort by date, so the oldest come first.
        set -- "$BACKUPS"/config-*.toml
        while [ "$#" -gt "$KEEP_BACKUPS" ]; do
            rm -f "$1"
            shift
        done
        sh "$MODDIR/service.sh" --status
        case "$RESULT" in
            ok) say "- Done. OhMyKeymint uses the profile's patch level $PATCH." ;;
            restart) say "- Done. OhMyKeymint applies the patch level $PATCH after a reboot." ;;
            *) say "- Done, but OhMyKeymint did not confirm the change within $WAIT_SECONDS seconds. Check $OMK_LOG." ;;
        esac
        exit 0
        ;;
esac

# OhMyKeymint keeps its previous values, but would not start with this file.
say "! OhMyKeymint rejected the new patch levels. See $OMK_LOG."
if place "$BACKUP"; then
    fail "Restored the previous config.toml."
fi
fail "Could not restore the previous config.toml. Copy $BACKUP to $OMK_CONFIG."
