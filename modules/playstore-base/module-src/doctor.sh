#!/system/bin/sh

# Checks the setup of the main README and prints what to fix. Changes nothing.
# Runs from the module's Action button, or in a root shell:
#   su -c 'sh /data/adb/modules/playstore_base/doctor.sh'

MODDIR=${0%/*}
# shellcheck source-path=SCRIPTDIR source=common.sh
. "$MODDIR/common.sh"
MODULES="/data/adb/modules"
OMK_DIR="/data/misc/keystore/omk"
OMK_CONFIG="$OMK_DIR/config.toml"
MICROG_PREFS="/data/data/com.google.android.gms/shared_prefs/com.google.android.gms_preferences.xml"
# post-fs-data.sh creates this once it has mounted the Play Store over FakeStore.
MOUNTED="/dev/playstore_base.mounted"
# The privileged permissions that the Play Store needs from the allowlist.
PLAY_PERMISSIONS="INSTALL_PACKAGES GET_ACCOUNTS_PRIVILEGED WRITE_SECURE_SETTINGS MANAGE_USERS FOREGROUND_SERVICE_SYSTEM_EXEMPTED GET_ROLE_HOLDERS"
# OhMyKeymint must answer attestation requests of these apps.
OMK_TARGETS="com.google.android.gms com.google.android.gsf com.android.vending"
KEYSTORE_MODULES="oh_my_keymint tricky_store teesim"
ZYGISK_MODULES="zygisksu rezygisk"

export LC_ALL=C

FAILS=0
WARNINGS=0
ok() { echo "  [ OK ] $*"; }
warn() {
    echo "  [WARN] $*"
    WARNINGS=$((WARNINGS + 1))
}
fail() {
    echo "  [FAIL] $*"
    FAILS=$((FAILS + 1))
}
# Indented second line of a check.
hint() { echo "         $*"; }

enabled() {
    [ -d "$MODULES/$1" ] && [ ! -e "$MODULES/$1/disable" ] && [ ! -e "$MODULES/$1/remove" ]
}

# Reports the status that a module shows in brackets before its description.
# awk turns the leading emoji into a word, because dash garbles some UTF-8
# bytes that it reads from a command substitution. No [] in the patterns: the
# root managers' x86_64 BusyBox crashes when it compares one with an emoji.
report_status() {
    line=$(awk 'index($0, "description=[") == 1 {
            status = substr($0, 14, index($0, "] ") - 14)
            space = index(status, " ")
            icon = substr(status, 1, space - 1)
            print (icon == "❌" ? "fail" : icon == "⚠️" ? "warn" : "ok") substr(status, space)
        }' "$MODULES/$1/module.prop" 2>/dev/null)
    [ -n "$line" ] || return 1
    "${line%% *}" "$2${line#* }"
}

# Prints the date that OhMyKeymint uses for its patch level $1 (security_patch,
# os_patchlevel, vendor_patchlevel, or boot_patchlevel) as YYYY-MM-DD, as its
# CONFIGURATION.md describes, or nothing when it cannot tell. A boot patch level
# of "auto" comes from the boot image's vbmeta, which this does not read.
omk_patch() {
    value=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" "$OMK_CONFIG" 2>/dev/null | tail -n 1)
    case "$value" in
        latest) date +%Y-%m-05 ;;
        [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) echo "$value" ;;
        # A decimal boot patch level, such as 20261205.
        [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) echo "$value" | sed 's/^\(....\)\(..\)/\1-\2-/' ;;
        auto | '')
            case "$1" in
                security_patch) getprop ro.build.version.security_patch ;;
                os_patchlevel) omk_patch security_patch ;;
                vendor_patchlevel)
                    vendor=$(getprop ro.vendor.build.security_patch)
                    if [ -n "$vendor" ]; then echo "$vendor"; else omk_patch os_patchlevel; fi
                    ;;
            esac
            ;;
    esac
}

check_play_store() {
    echo "Play Store"
    dump=$(dumpsys package com.android.vending 2>/dev/null)
    if ! echo "$dump" | grep -q '^ *codePath='; then
        fail "The Play Store is not installed."
        hint "Install Google's Play Store APK with adb install, as in step 4."
        return
    fi
    signer=$(installed_signer com.android.vending)
    version=$(echo "$dump" | sed -n 's/^ *versionName=\([^ ]*\).*/\1/p' | head -n 1)
    if [ "$signer" = "$PLAY_SIGNER" ]; then
        ok "Google's Play Store $version"
    else
        fail "com.android.vending $version is not signed by Google."
        hint "If it is microG Companion, uninstall it and install the Play Store, as in step 4."
    fi
    paths=$(echo "$dump" | sed -n 's/^ *codePath=//p')
    # Without the mount, this path is the ROM's own FakeStore.
    [ -e "$MOUNTED" ] || paths=$(echo "$paths" | grep -v /priv-app/FakeStore)
    case "$paths" in
        */priv-app/*) ok "Privileged system copy in $(echo "$paths" | grep /priv-app/ | head -n 1)" ;;
        *)
            fail "The Play Store has no privileged system copy."
            hint "Check that this module is enabled and that your root manager mounts it, then reboot."
            ;;
    esac
    case "$paths" in
        */data/app/*) ok "Installed update in /data/app" ;;
        *)
            fail "The Play Store runs from its system copy alone, which crashes."
            hint "Install the same APK again with adb install -r."
            ;;
    esac
    missing=""
    for perm in $PLAY_PERMISSIONS; do
        echo "$dump" | grep -q "android\.permission\.$perm: granted=true" || missing="$missing $perm"
    done
    if [ -z "$missing" ]; then
        ok "Privileged permissions are granted"
    else
        fail "Not granted:$missing"
        hint "Flash this module again to copy the installed Play Store. See \"Updates\" in the module README."
    fi
}

check_gmscore() {
    echo "microG"
    dump=$(dumpsys package com.google.android.gms 2>/dev/null)
    if ! echo "$dump" | grep -q '^ *codePath='; then
        fail "GmsCore is not installed."
        return
    fi
    version=$(echo "$dump" | sed -n 's/^ *versionName=\([^ ]*\).*/\1/p' | head -n 1)
    if [ "$(installed_signer com.google.android.gms)" = "$MICROG_SIGNER" ]; then
        ok "microG GmsCore $version"
    else
        warn "GmsCore $version is not signed by microG. This guide is for microG."
    fi
    if echo "$dump" | grep -q '^ *privateFlags=\[.* PRIVILEGED '; then
        ok "GmsCore is a privileged app"
    else
        fail "GmsCore is a normal app, so DroidGuard gets only MEETS_BASIC_INTEGRITY."
        hint "Flash this module again while GmsCore is installed. See \"microG as a privileged app\"."
    fi
    # shellcheck disable=SC2009 # pgrep cannot print SELinux contexts
    if ps -AZ 2>/dev/null | grep ' com\.google\.android\.gms' | grep -q untrusted_app; then
        fail "GmsCore runs in the untrusted_app SELinux domain. Reboot after you flash this module."
    fi
    if grep -q 'name="droidguard_block_hw_attestation" value="true"' "$MICROG_PREFS" 2>/dev/null; then
        fail "microG blocks hardware attestation."
        hint "Turn off Device Attestation > Advanced > Block hardware attestation in microG Settings."
    elif [ -f "$MICROG_PREFS" ]; then
        ok "microG allows hardware attestation"
    fi
}

check_attestation() {
    echo "Attestation"
    zygisk=""
    for id in $ZYGISK_MODULES; do
        ! enabled "$id" || zygisk="$zygisk $id"
    done
    if [ -z "$zygisk" ] && command -v magisk > /dev/null &&
        magisk --sqlite "SELECT value FROM settings WHERE key='zygisk'" 2>/dev/null | grep -q 'value=1'; then
        zygisk=" Magisk"
    fi
    if [ -n "$zygisk" ]; then
        ok "Zygisk:$zygisk"
    else
        warn "No Zygisk implementation found. Play Integrity Fork needs one."
    fi

    # Play Integrity Fork uses the ID playintegrityfork after v19.
    pif=playintegrityfix
    ! enabled playintegrityfork || pif=playintegrityfork
    PIF_PROFILE="$MODULES/$pif/custom.pif.prop"
    pif_patch=""
    if ! enabled "$pif"; then
        fail "Play Integrity Fork is not enabled."
    elif [ ! -f "$PIF_PROFILE" ]; then
        fail "Play Integrity Fork has no custom.pif.prop profile."
        hint "Run its autopif4.sh, as in step 3."
    else
        expiry=$(sed -n 's/^# Estimated Expiry: \([0-9]\{4\}-[0-9][0-9]-[0-9][0-9]\).*/\1/p' "$PIF_PROFILE" | tail -n 1)
        model=$(sed -n 's/^MODEL=//p' "$PIF_PROFILE" | head -n 1)
        if [ -z "$expiry" ]; then
            ok "Play Integrity Fork profile${model:+ for $model}"
        elif [ "$(date -u +%Y%m%d)" -ge "$(echo "$expiry" | tr -d -)" ]; then
            fail "The Play Integrity Fork profile${model:+ for $model} expired on about $expiry."
        else
            ok "Play Integrity Fork profile${model:+ for $model}, valid until about $expiry"
        fi
        pif_patch=$(sed -n 's/^[[:space:]]*ro\.build\.version\.security_patch=\([0-9-]*\)[[:space:]]*$/\1/p' "$PIF_PROFILE" | tail -n 1)
    fi

    keystores=""
    for id in $KEYSTORE_MODULES; do
        ! enabled "$id" || keystores="$keystores $id"
    done
    case "$keystores" in
        "") fail "No keystore module is enabled, such as OhMyKeymint." ;;
        *" "*" "*) fail "Several keystore modules are enabled:$keystores. Enable only one." ;;
        *) ok "Keystore module:$keystores" ;;
    esac
    enabled oh_my_keymint || return 0
    if [ ! -f "$OMK_CONFIG" ]; then
        fail "OhMyKeymint has no config.toml."
        hint "Boot once with OhMyKeymint enabled."
        return
    fi

    missing=""
    # The entries of the scoop array, without comments.
    scoop=$(awk '/^[[:space:]]*scoop[[:space:]]*=/ { on = 1 }
        on { sub(/#.*/, ""); print; if (/\]/) exit }' "$OMK_DIR/injector.toml" 2>/dev/null)
    for pkg in $OMK_TARGETS; do
        echo "$scoop" | grep -q "\"$pkg\"" || missing="$missing $pkg"
    done
    if [ -z "$missing" ]; then
        ok "OhMyKeymint answers the Play Store and microG"
    else
        fail "OhMyKeymint's injector.toml does not list:$missing"
    fi

    if [ -n "$pif_patch" ]; then
        differ="" unknown=""
        for key in boot_patchlevel os_patchlevel vendor_patchlevel; do
            value=$(omk_patch "$key")
            if [ -z "$value" ] && [ "$key" = boot_patchlevel ]; then
                unknown=" $key"
            elif [ "$value" != "$pif_patch" ]; then
                differ="$differ $key"
            fi
        done
        if [ -n "$differ" ]; then
            fail "Set$differ in OhMyKeymint's config.toml to $pif_patch, the profile's patch level."
            [ ! -f "$MODULES/omk_keybox_updater/patchlevels.sh" ] || hint "Run su -c 'sh $MODULES/omk_keybox_updater/patchlevels.sh' to set them."
        else
            ok "OhMyKeymint's patch levels match the profile ($pif_patch)"
        fi
        [ -z "$unknown" ] || hint "Not checked, because OhMyKeymint reads it from the boot image:$unknown"
    elif enabled "$pif" && [ -f "$PIF_PROFILE" ]; then
        warn "The Play Integrity Fork profile sets no security patch, so OhMyKeymint's patch levels were not checked."
        hint "Uncomment ro.build.version.security_patch in custom.pif.prop, or generate the profile again."
    fi

    [ -s "$OMK_DIR/keybox.xml" ] || fail "OhMyKeymint has no keybox.xml. See \"Keybox\" in the README."
    ! enabled omk_keybox_updater || report_status omk_keybox_updater "Keybox updater: " || :
}

check_privacy_filter() {
    enabled playstore_xray_privacy_filter || return 0
    echo "Privacy filter"
    report_status playstore_xray_privacy_filter "" ||
        warn "No status yet. Reboot once after you install or update it."
}

[ "$(id -u)" = 0 ] || { echo "Run this as root."; exit 1; }
echo "Checking the setup of microG Play Store workarounds."
echo "This changes nothing."
echo
check_play_store
check_gmscore
check_attestation
check_privacy_filter
echo
echo "Problems: $FAILS. Warnings: $WARNINGS."
if [ "$FAILS" -gt 0 ]; then
    echo "Fix the problems in order, from the top."
    exit 1
fi
echo "If the verdict is still wrong, see Troubleshooting in the README."
