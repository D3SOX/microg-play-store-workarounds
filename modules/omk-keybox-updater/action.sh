#!/system/bin/sh
sh "${0%/*}/update.sh"
status=$?
sh "${0%/*}/patchlevels.sh" || status=1

# APatch closes the output as soon as an action succeeds, so keep it readable
# there. KernelSU and KernelSU Next keep it open. Don't wait for
# input: managers run actions in a root shell whose stdin never sends any, and
# KernelSU Next blocks Back until the action exits.
[ "$APATCH" != true ] || sleep 20
exit "$status"
