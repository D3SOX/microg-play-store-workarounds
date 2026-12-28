#!/system/bin/sh

echo "This button does not repair anything. Open this module's WebUI, or run"
echo "one of these commands in a root shell."
echo
sh /data/adb/modules/play_provenance_repair/playfix.sh

# APatch closes the output as soon as the action ends, even if it failed, so
# keep it readable. Don't wait for input: managers never send any to stdin, and
# KernelSU Next blocks Back until the action exits.
[ "$APATCH" != true ] || sleep 20
