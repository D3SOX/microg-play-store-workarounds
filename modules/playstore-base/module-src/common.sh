#!/system/bin/sh
# Shared by customize.sh and doctor.sh.
# shellcheck disable=SC2034 # used by the scripts that source this file

# SHA-256 of the certificates that sign Google's Play Store and microG's
# GmsCore.
PLAY_SIGNER="7ce83c1b71f3d572fed04c8d40c5cb10ff75e6d87d9df6fbd53f0468c2905053"
MICROG_SIGNER="9bd06727e62796c0130eb6dab39b73157451582cbd138e86c468acc395d14165"

# Prints the SHA-256 of the signing certificate that PackageManager verified
# for the installed package, or nothing if it has more than one or none.
# PackageManager prints it with the package's domain verification state, which
# the Play Store and microG have because they handle web links.
installed_signer() {
    dumpsys package "$1" 2>/dev/null |
        sed -n 's/^[[:space:]]*Signatures: \[\([0-9A-Fa-f:]*\)\][[:space:]]*$/\1/p' |
        head -n 1 | tr -d : | tr A-F a-f
}
