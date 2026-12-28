#!/system/bin/sh

XRAY_VERSION="v26.11.9"
XRAY_URL="https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/Xray-android-arm64-v8a.zip"
XRAY_ZIP_SHA256="edcefc25b9b3195b11e18624c8269a969d6aabc39c6298a9a5ab29de15d46f3b"

[ "$ARCH" = arm64 ] || abort "! This module supports only ARM64 devices."

ui_print "- Downloading Xray-core $XRAY_VERSION"
ZIP="$MODPATH/xray.zip"
# Some ROMs have no curl. The root manager's BusyBox has wget.
curl -fsSL --connect-timeout 20 -o "$ZIP" "$XRAY_URL" || wget -O "$ZIP" "$XRAY_URL" ||
    abort "! Could not download Xray. Check network access and flash this ZIP again."
[ "$(sha256sum "$ZIP" | cut -d ' ' -f 1)" = "$XRAY_ZIP_SHA256" ] ||
    abort "! The downloaded Xray archive has the wrong SHA-256."
mkdir -p "$MODPATH/bin"
unzip -oq "$ZIP" xray -d "$MODPATH/bin" || abort "! Could not extract Xray."
rm "$ZIP"
chmod 0755 "$MODPATH/bin/xray"

ui_print "- Installed $("$MODPATH/bin/xray" version | head -n 1)"
ui_print "- The Play Store of every Android user can reach only play-fe.googleapis.com."
ui_print "- Tap the Action button to pause the filter for 10 minutes to install apps."
ui_print "- Reboot after installation."
