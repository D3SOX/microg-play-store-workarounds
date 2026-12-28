#!/system/bin/sh

STATE="/data/adb/playstore_base_initialized_v2"
MOUNTED="/dev/playstore_base.mounted"
PRIVACY="/data/adb/modules/playstore_xray_privacy_filter"

while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done

# The Play Store's DownloadService crashes when it starts a systemExempted
# foreground service without a device-idle exemption. The privacy filter
# disables DownloadService and removes the exemption.
if [ ! -d "$PRIVACY" ] || [ -f "$PRIVACY/disable" ] || [ -f "$PRIVACY/remove" ]; then
    dumpsys deviceidle whitelist +com.android.vending >/dev/null 2>&1
fi

# Mark one complete boot with the replacement base mounted.
[ ! -f "$MOUNTED" ] || touch "$STATE"
