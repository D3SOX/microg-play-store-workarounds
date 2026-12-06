#!/system/bin/sh

MODID="play_provenance_repair"
MODDIR="/data/adb/modules/$MODID"
TOOL="$MODDIR/playfix.sh"

clear 2>/dev/null || true

cat <<EOF
Play Install Provenance Repair
==============================

This Action button does not repair anything by itself.
Use the module WebUI for the graphical interface, or run the
commands below from a root terminal.

Terminal usage
--------------

Inspect an installed package:
  su -c '$TOOL inspect PACKAGE'

Repair Google Play installer/initiator provenance:
  su -c '$TOOL repair PACKAGE'

Clear a detected stale PAIRIP eFuse warning after provenance
has already been repaired:
  su -c '$TOOL clear-efuse PACKAGE'

List the user-installed apps and their installers:
  su -c '$TOOL apps'

Show the Google Play UID:
  su -c '$TOOL play-uid'

For an app in another Android user, such as Private space or a
work profile, add its user ID from 'users' after the command:
  su -c '$TOOL users'
  su -c '$TOOL repair PACKAGE 10'

Example:
  su -c '$TOOL inspect com.example.app'
  su -c '$TOOL repair com.example.app'

Notes
-----
- Only use repair on apps you legitimately own.
- Repair preserves app data and reuses the installed APK/splits.
- There is intentionally no "repair all" command. The WebUI can
  repair several apps that you select.
- clear-efuse is guarded and only works when the module detects
  the expected PAIRIP + stale eFuse state.

WebUI
-----
Open this module's WebUI to search apps, filter them by installer,
and inspect or repair one or several of them.
EOF

# APatch closes the output as soon as an action succeeds, so keep it readable
# there. KernelSU and KernelSU Next keep it open. Don't wait for
# input: managers run actions in a root shell whose stdin never sends any, and
# KernelSU Next blocks Back until the action exits.
[ "$APATCH" != true ] || sleep 20
