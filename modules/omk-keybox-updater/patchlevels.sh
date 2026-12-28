#!/system/bin/sh

# Sets OhMyKeymint's boot, OS, and vendor patch levels to the security patch of
# the Play Integrity Fork profile. Runs on demand from the module's Action
# button, after update.sh. OhMyKeymint applies new patch levels without a
# reboot. service.sh only notifies.

MODDIR=${0%/*}
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$MODDIR/common.sh"

reload_result() {
    case "$1" in
        *"failed to read changed config"* | *"failed to parse changed config"* | \
            *"failed to resolve changed patch levels"* | *"failed to apply config update"*) RESULT=rejected ;;
        *"Trust config changed on disk beyond patch levels"*) RESULT=restart ;;
        *"config updated via"*) RESULT=ok ;;
    esac
}

[ "$(id -u)" = 0 ] || fail "Run this as root."
enabled "$OMK_MODULE" || fail "OhMyKeymint is not installed or not enabled."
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
for key in boot_patchlevel os_patchlevel vendor_patchlevel; do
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

for key in $CHANGE; do
    [ "$(grep -c "^$key = \"$PATCH\"\$" "$WORK/config.toml")" = 1 ] ||
        fail "$OMK_CONFIG has no single $key line in [trust]. Set it to \"$PATCH\" yourself. Nothing changed."
done

back_up "$OMK_CONFIG"

for key in $CHANGE; do
    old=$(sed -n "s/^[[:space:]]*${key}[[:space:]]*=[[:space:]]*//p" "$OMK_CONFIG" | tail -n 1)
    say "  $key: $old -> \"$PATCH\""
done
place "$WORK/config.toml" "$OMK_CONFIG" || fail "Could not write $OMK_CONFIG. Nothing changed."

await_reload
if [ "$RESULT" != rejected ]; then
    sh "$MODDIR/service.sh" --status
    case "$RESULT" in
        ok) say "- Done. OhMyKeymint uses the profile's patch level $PATCH." ;;
        restart) say "- Done. OhMyKeymint applies the patch level $PATCH after a reboot." ;;
        *) say "- Done, but OhMyKeymint did not confirm the change within $WAIT_SECONDS seconds. Check $OMK_LOG." ;;
    esac
    exit 0
fi

# OhMyKeymint keeps its previous values, but would not start with this file.
say "! OhMyKeymint rejected the new patch levels. See $OMK_LOG."
if place "$BACKUP" "$OMK_CONFIG"; then
    fail "Restored the previous config.toml."
fi
fail "Could not restore the previous config.toml. Copy $BACKUP to $OMK_CONFIG."
