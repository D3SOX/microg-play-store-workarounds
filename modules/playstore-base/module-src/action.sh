#!/system/bin/sh
sh "${0%/*}/doctor.sh"
status=$?

# APatch closes the output as soon as the action ends, even if it failed, so
# keep it readable. Don't wait for input: managers never send any to stdin, and
# KernelSU Next blocks Back until the action exits.
[ "$APATCH" != true ] || sleep 20
exit "$status"
