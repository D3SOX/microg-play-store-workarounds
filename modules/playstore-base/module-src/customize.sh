#!/system/bin/sh

APPS="$MODPATH/system/product/priv-app"
PLAY_APK="$APPS/FakeStore/FakeStore.apk"
GMS_APK="$APPS/PrebuiltGmsCore/PrebuiltGmsCore.apk"
GMS_PERMS="$MODPATH/system/product/etc/permissions/privapp-permissions-playstore-base-gmscore.xml"
# The GmsCore copy of the installed module, if it has one.
OLD_GMS_APK="/data/adb/modules/playstore_base/system/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk"
APKSIG="$MODPATH/apksig.awk"
# SHA-256 of the certificates that sign Google's Play Store and microG's
# GmsCore.
PLAY_SIGNER="7ce83c1b71f3d572fed04c8d40c5cb10ff75e6d87d9df6fbd53f0468c2905053"
MICROG_SIGNER="9bd06727e62796c0130eb6dab39b73157451582cbd138e86c468acc395d14165"

export LC_ALL=C

# Prints the path of the package's APK, if it has exactly one. Returns 1 when
# the package is not installed and 2 when it has split APKs.
installed_apk() {
    apk_paths=$(pm path "$1" 2>/dev/null | sed -n 's/^package://p')
    [ -n "$apk_paths" ] || return 1
    [ "$(echo "$apk_paths" | wc -l)" -eq 1 ] || return 2
    echo "$apk_paths"
}

# Prints the SHA-256 of the APK's signing certificate, read from its v3 or v2
# signature block. This does not check the signature itself, so it only tells
# the right app from the wrong one, such as microG Companion. Android verified
# an installed APK when it installed it. Check a bundled APK with apksigner.
apk_signer() {
    apk_size=$(wc -c < "$1") || return 1
    apk_tail=65557
    [ "$apk_size" -ge "$apk_tail" ] || apk_tail=$apk_size
    apk_cd=$(tail -c "$apk_tail" "$1" | od -An -v -tx1 |
        awk -v mode=eocd -v base=$((apk_size - apk_tail)) -f "$APKSIG") || return 1
    [ "$apk_cd" -ge 24 ] || return 1
    # shellcheck disable=SC2046 # split into offset and length
    set -- "$1" $(tail -c +$((apk_cd - 23)) "$1" | head -c 24 | od -An -v -tx1 |
        awk -v mode=block -v cd="$apk_cd" -f "$APKSIG")
    [ "$#" -eq 3 ] || return 1
    # shellcheck disable=SC2046 # split into offset and length
    set -- "$1" $(tail -c +$(($2 + 1)) "$1" | head -c "$3" | od -An -v -tx1 |
        awk -v mode=cert -v base="$2" -f "$APKSIG")
    [ "$#" -eq 3 ] || return 1
    tail -c +$(($2 + 1)) "$1" | head -c "$3" | sha256sum | cut -d ' ' -f 1
}

rm -f "$APPS/FakeStore/PUT_PLAYSTORE_APK_HERE.txt"

if [ -f "$PLAY_APK" ]; then
    ui_print "- Using the Play Store APK in this ZIP."
    WRONG_SIGNER="The Play Store APK in this ZIP is not signed by Google."
else
    SRC=$(installed_apk com.android.vending)
    case $? in
        1) abort "! The Play Store is not installed. Install Google's Play Store APK with adb install first, or build this module with build-module.sh." ;;
        2) abort "! The installed Play Store has split APKs. Build this module with build-module.sh and a standalone APK." ;;
    esac
    ui_print "- Copying the installed Play Store from"
    ui_print "  $SRC"
    mkdir -p "$APPS/FakeStore"
    cp "$SRC" "$PLAY_APK" || abort "! Could not copy the Play Store APK."
    WRONG_SIGNER="The installed com.android.vending is not Google's Play Store. \
If it is microG Companion, uninstall it and install the Play Store APK first. \
If the ROM ships FakeStore, build this module with build-module.sh."
fi

SIGNER=$(apk_signer "$PLAY_APK")
[ "$SIGNER" = "$PLAY_SIGNER" ] ||
    abort "! $WRONG_SIGNER Its signing certificate has SHA-256 ${SIGNER:-unreadable}."

if [ -f /product/priv-app/FakeStore/FakeStore.apk ]; then
    ui_print "- This ROM ships microG FakeStore. The Play Store replaces it."
else
    # Without FakeStore, the root manager adds the Play Store as a new system
    # app, so use the directory name that Google's own builds use.
    ui_print "- This ROM has no FakeStore. The Play Store is added at"
    ui_print "  /product/priv-app/Phonesky."
    mkdir -p "$APPS/Phonesky"
    mv "$PLAY_APK" "$APPS/Phonesky/Phonesky.apk"
    rm -rf "$APPS/FakeStore"
fi

# ROMs that ship microG install GmsCore as a privileged app themselves.
ROM_GMSCORE=
for DIR in /system/priv-app/GmsCore /product/priv-app/GmsCore /system_ext/priv-app/GmsCore; do
    [ ! -d "$DIR" ] || ROM_GMSCORE=$DIR
done
if [ -n "$ROM_GMSCORE" ]; then
    [ ! -f "$GMS_APK" ] || ui_print "- The ROM already has $ROM_GMSCORE. Skipping the GmsCore APK."
    rm -rf "$APPS/PrebuiltGmsCore" "$GMS_PERMS"
elif [ -f "$GMS_APK" ]; then
    ui_print "- Using the GmsCore APK in this ZIP."
else
    # Copy the installed GmsCore, which becomes the update of this copy. If it
    # has no update, keep the copy of the installed module.
    SRC=$(installed_apk com.google.android.gms)
    case $SRC in
        /data/app/*)
            # Google Play Services must not become privileged with microG's
            # allowlist.
            if [ "$(apk_signer "$SRC")" != "$MICROG_SIGNER" ]; then
                ui_print "- The installed GmsCore is not signed by microG. Skipping it."
                ui_print "  To add another build, pass its APK to build-module.sh."
                SRC=""
            fi
            ;;
        *) SRC=$OLD_GMS_APK ;;
    esac
    if [ -z "$SRC" ]; then
        :
    elif [ -f "$SRC" ]; then
        ui_print "- Copying the installed GmsCore from"
        ui_print "  $SRC"
        mkdir -p "$APPS/PrebuiltGmsCore"
        cp "$SRC" "$GMS_APK" || abort "! Could not copy the GmsCore APK."
    else
        ui_print "- GmsCore is not installed as an app. Skipping it."
    fi
fi
if [ -f "$GMS_APK" ]; then
    ui_print "- GmsCore is added at /product/priv-app/PrebuiltGmsCore."
else
    rm -rf "$APPS/PrebuiltGmsCore" "$GMS_PERMS"
fi
