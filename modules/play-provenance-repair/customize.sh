#!/system/bin/sh

# Android 13's package dump does not name the initiating package, which every
# check and repair needs.
[ "$API" -ge 34 ] || abort "! This module needs Android 14 or later."

ui_print "- Play Install Provenance Repair $(sed -n 's/^version=//p' "$MODPATH/module.prop")"
ui_print "- WebUI for root managers with WebUI support, such as KernelSU and APatch"
ui_print "- No boot service; changes are only made when you explicitly confirm an action"
ui_print "- Includes guarded stale PAIRIP eFuse detection/cleanup"

touch "$MODPATH/skip_mount"
set_perm "$MODPATH/playfix.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
