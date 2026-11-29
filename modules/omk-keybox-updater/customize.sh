#!/system/bin/sh

ui_print "- Run the module's Action to update OhMyKeymint's keybox."
ui_print "- It never changes the keybox in the background, but notifies you when it expires or is revoked."
[ -d /data/adb/modules/oh_my_keymint ] || ui_print "! OhMyKeymint is not installed."
