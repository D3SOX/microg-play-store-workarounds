#!/system/bin/sh

chmod 0755 "$MODPATH/action.sh" "$MODPATH/service.sh" "$MODPATH/update.sh" "$MODPATH/patchlevels.sh"
chmod 0644 "$MODPATH/common.sh" "$MODPATH/certinfo.awk" "$MODPATH/keybox.awk" "$MODPATH/module.prop"

ui_print "- Run the module's Action to update OhMyKeymint's keybox and match its patch levels to the Play Integrity Fork profile."
ui_print "- It never changes the keybox in the background, but notifies you when it expires, is about to expire, or is revoked."
[ -d /data/adb/modules/oh_my_keymint ] || ui_print "! OhMyKeymint is not installed."
