#!/system/bin/sh

PLAY_PKG="com.android.vending"
USER_ID=0
SESSION=""
BACKUP_DIR="/data/adb/play_provenance_repair/backups"

say() {
    printf '%s\n' "$*"
}

fail() {
    say "ERROR: $*" >&2
    exit 1
}

# SESSION is set only while a repair has an open install session.
cleanup_session() {
    [ -z "$SESSION" ] || su "$PLAY_UID" -c "cmd package install-abandon '$SESSION'" >/dev/null 2>&1
}

trap cleanup_session EXIT
trap 'exit 130' INT TERM

set_user() {
    # Android reads 010 as user 10, but its data is in /data/user/10.
    case "${1:-0}" in
        *[!0-9]*|0?*) fail "Invalid user ID: $1" ;;
    esac
    USER_ID="${1:-0}"
}

# Credential-encrypted app data, such as preferences, is readable only while
# the user is unlocked. A stopped Private space or work profile is locked.
user_unlocked() {
    am get-started-user-state "$USER_ID" 2>/dev/null | grep -q RUNNING_UNLOCKED
}

get_play_uid() {
    cmd package list packages -U --user "$USER_ID" 2>/dev/null |
        sed -n "s/^package:${PLAY_PKG} uid:\([0-9][0-9]*\).*/\1/p" |
        head -n1
}

field_from_dump() {
    sed -n "s/^[[:space:]]*$1=//p" | head -n1
}

# Feed potentially large dumps through stdin: external printf hits Android's
# per-argument exec limit when the complete dump is passed as one argument.
print_dump() {
    cat <<EOF
$DUMP
EOF
}

pairip_detected() {
    print_dump | grep -q 'com\.pairip\.licensecheck\.'
}

find_efuse_file() {
    PREFDIR="/data/user/${USER_ID}/${PKG}/shared_prefs"
    # The app owns this directory. Never follow its symlinks as root.
    [ -d "$PREFDIR" ] && [ ! -L "$PREFDIR" ] || return 1
    find "$PREFDIR" -maxdepth 1 -type f -name '*.xml' \
        -exec grep -l '<boolean name="eFuse" ' {} + 2>/dev/null | head -n1
}

get_efuse_state() {
    FILE="$1"
    [ -n "$FILE" ] && [ -f "$FILE" ] || {
        printf 'absent\n'
        return 0
    }

    VALUE="$(grep -o '<boolean name="eFuse" value="[a-z]*"' "$FILE" 2>/dev/null | head -n1)"
    case "$VALUE" in
        *'"true"') printf 'true\n' ;;
        *'"false"') printf 'false\n' ;;
        *) printf 'unknown\n' ;;
    esac
}

read_package_dump() {
    DUMP="$(dumpsys package "$PKG" 2>/dev/null)" || {
        say "ERROR: Could not read package metadata for $PKG." >&2
        return 1
    }
    INSTALLER="$(print_dump | field_from_dump installerPackageName)"
    INITIATING="$(print_dump | field_from_dump initiatingPackageName)"
    if [ -z "$INSTALLER" ] || [ -z "$INITIATING" ]; then
        say "ERROR: Installer/initiator metadata is unreadable for $PKG." >&2
        return 1
    fi
}

inspect_pkg() {
    read_package_dump || return 1

    INSTALLER_UID="$(print_dump | field_from_dump installerPackageUid)"
    ORIGINATING="$(print_dump | field_from_dump originatingPackageName)"
    PACKAGE_SOURCE="$(print_dump | field_from_dump packageSource)"
    VERSION_NAME="$(print_dump | field_from_dump versionName)"
    VERSION_CODE="$(print_dump | sed -n 's/^[[:space:]]*versionCode=\([^[:space:]]*\).*/\1/p' | head -n1)"

    if pairip_detected; then
        PAIRIP="true"
    else
        PAIRIP="false"
    fi

    if user_unlocked; then
        EFUSE_FILE="$(find_efuse_file)"
        EFUSE_STATE="$(get_efuse_state "$EFUSE_FILE")"
    else
        EFUSE_FILE=""
        EFUSE_STATE="locked"
    fi

    say "package=$PKG"
    say "user=$USER_ID"
    say "versionName=$VERSION_NAME"
    say "versionCode=$VERSION_CODE"
    say "installerPackageName=$INSTALLER"
    say "installerPackageUid=$INSTALLER_UID"
    say "initiatingPackageName=$INITIATING"
    say "originatingPackageName=$ORIGINATING"
    say "packageSource=$PACKAGE_SOURCE"
    say "pairipDetected=$PAIRIP"
    say "eFuseState=$EFUSE_STATE"
    say "eFuseFile=${EFUSE_FILE:-null}"
}

repair_pkg() {
    PLAY_UID="$(get_play_uid)"
    [ -n "$PLAY_UID" ] || fail "Could not determine the Play Store UID of user $USER_ID."

    say "Package: $PKG"
    say "User: $USER_ID"
    say "Play Store UID: $PLAY_UID"
    say
    say "[1/4] Setting installer package to Google Play..."

    SET_OUT="$(su "$PLAY_UID" -c "cmd package set-installer '$PKG' '$PLAY_PKG'" 2>&1)"
    SET_RC=$?
    [ -n "$SET_OUT" ] && say "$SET_OUT"

    if [ "$SET_RC" -ne 0 ]; then
        say
        say "Direct set-installer was not permitted for the current installer."
        say "Continuing with a Play-owned in-place reinstall instead."
    fi

    read_package_dump || return 1

    say "installerPackageName=$INSTALLER"
    say "initiatingPackageName=$INITIATING"

    if [ "$INSTALLER" = "$PLAY_PKG" ] && [ "$INITIATING" = "$PLAY_PKG" ]; then
        say
        say "PackageManager provenance is already fully attributed to Google Play."
        say "No in-place reinstall is needed."
        am force-stop --user "$USER_ID" "$PKG" >/dev/null 2>&1
        am force-stop --user "$USER_ID" "$PLAY_PKG" >/dev/null 2>&1
        say "SUCCESS"
        return 0
    fi

    APKS="$(pm path --user "$USER_ID" "$PKG" 2>/dev/null | sed 's/^package://')"
    [ -n "$APKS" ] || fail "Could not locate the currently installed APKs."

    say
    say "[2/4] Creating install session owned by Google Play..."

    OUT="$(
        su "$PLAY_UID" -c \
            "cmd package install-create -r -i '$PLAY_PKG' --install-reason 4 --user '$USER_ID' --pkg '$PKG'" \
            2>&1
    )"
    say "$OUT"

    SESSION="$(printf '%s\n' "$OUT" | sed -n 's/.*\[\([0-9][0-9]*\)\].*/\1/p' | head -n1)"
    [ -n "$SESSION" ] || fail "Could not parse the install session ID."
    say "Session: $SESSION"

    say
    say "[3/4] Copying the currently installed APKs..."

    for APK in $APKS; do
        NAME="$(basename "$APK")"
        say "  $NAME"
        OUT="$(cmd package install-write "$SESSION" "$NAME" "$APK" 2>&1)" || fail "Failed to copy $NAME: $OUT"
    done

    say
    say "[4/4] Committing as Google Play..."

    RESULT="$(su "$PLAY_UID" -c "cmd package install-commit '$SESSION'" 2>&1)"
    say "$RESULT"

    case "$RESULT" in
        *Success*) ;;
        *) fail "Install commit failed" ;;
    esac

    # Session has been consumed successfully; do not abandon it in the trap.
    SESSION=""

    am force-stop --user "$USER_ID" "$PKG" >/dev/null 2>&1
    am force-stop --user "$USER_ID" "$PLAY_PKG" >/dev/null 2>&1

    say
    say "reinstallCompleted=true"
    say "Final install source:"
    if ! inspect_pkg; then
        say "WARNING: Reinstall succeeded; package metadata verification failed. Refresh inspection before retrying repair."
        return 3
    fi

    say
    if [ "$INSTALLER" = "$PLAY_PKG" ] && [ "$INITIATING" = "$PLAY_PKG" ]; then
        say "SUCCESS"
    else
        say "WARNING: Reinstall succeeded, but provenance is still not fully Google Play."
        return 2
    fi
}

clear_efuse() {
    user_unlocked || fail "User $USER_ID is locked. Unlock it, then try again."

    read_package_dump || return 1

    [ "$INSTALLER" = "$PLAY_PKG" ] && [ "$INITIATING" = "$PLAY_PKG" ] ||
        fail "Refusing to clear eFuse until installer and initiator are both Google Play. Repair provenance first."

    pairip_detected ||
        fail "PAIRIP/Google Play protection was not detected for this package. Refusing generic preference editing."

    check_efuse_true() {
        EFUSE_FILE="$(find_efuse_file)"
        [ -n "$EFUSE_FILE" ] || fail "No eFuse preference was found for this package."
        STATE="$(get_efuse_state "$EFUSE_FILE")"
        [ "$STATE" = "true" ] || fail "eFuse is not currently true (state: $STATE)."
    }

    # Check before stopping the app, then again once it is stopped, so it
    # cannot swap its files for symlinks between these checks and the write.
    check_efuse_true
    am force-stop --user "$USER_ID" "$PKG" >/dev/null 2>&1
    check_efuse_true

    say "Package: $PKG"
    say "PAIRIP detected: true"
    say "Preference: $EFUSE_FILE"
    say "Current eFuse: true"
    say
    say "Clearing stale eFuse flag..."

    # Keep the backup out of the app's reach and edit from that snapshot.
    OWNER="$(stat -c '%u:%g' "$EFUSE_FILE")" || fail "Could not read preference file owner"
    MODE="$(stat -c '%a' "$EFUSE_FILE")" || fail "Could not read preference file mode"
    mkdir -p "$BACKUP_DIR" || fail "Could not create $BACKUP_DIR"
    chmod 0700 "$BACKUP_DIR" || fail "Could not restrict $BACKUP_DIR"
    BACKUP="$BACKUP_DIR/${PKG}.user${USER_ID}.$(basename "$EFUSE_FILE").$(date +%Y%m%d%H%M%S)"
    cp "$EFUSE_FILE" "$BACKUP" || fail "Could not create backup: $BACKUP"
    [ "$(get_efuse_state "$BACKUP")" = "true" ] || fail "Preference changed while creating the backup."

    # Write to a new, randomly named file and rename it into place. Staying in the
    # same directory keeps the move a rename: across encryption policies mv would
    # fall back to a copy that follows symlinks.
    TMP="$(mktemp -p "${EFUSE_FILE%/*}" .playfix.XXXXXX)" || fail "Could not create a file for the edited preference"
    if ! { sed 's/<boolean name="eFuse" value="true"/<boolean name="eFuse" value="false"/' "$BACKUP" > "$TMP" &&
        chown "$OWNER" "$TMP" && chmod "$MODE" "$TMP" && mv -f "$TMP" "$EFUSE_FILE"; }; then
        rm -f "$TMP"
        fail "Failed to write edited preference"
    fi
    restorecon "$EFUSE_FILE" >/dev/null 2>&1

    say "New eFuse: false"
    say "Backup: $BACKUP"
    say "SUCCESS"
}

# Prints "ID<TAB>name<TAB>running" or "...<TAB>stopped" for each Android user.
list_users() {
    pm list users 2>/dev/null | sed -n \
        -e 's/.*UserInfo{\([0-9][0-9]*\):\(.*\):[0-9a-fA-F]*} running.*/\1	\2	running/p' \
        -e 's/.*UserInfo{\([0-9][0-9]*\):\(.*\):[0-9a-fA-F]*}[[:space:]]*$/\1	\2	stopped/p'
}

# Prints "package<TAB>installer" for each user-installed app of the user.
# The installer is "null" when PackageManager has none.
list_apps() {
    OUT="$(pm list packages -3 -i --user "$USER_ID" 2>/dev/null)" ||
        fail "Could not list the apps of user $USER_ID."
    printf '%s\n' "$OUT" |
        sed -n 's/^package:\([A-Za-z0-9._]*\)[[:space:]]*installer=\(.*\)$/\1	\2/p' | sort
}

ACTION="${1:-}"
[ $# -eq 0 ] || shift
case "$ACTION" in
    inspect|repair|clear-efuse)
        [ $# -eq 1 ] || [ $# -eq 2 ] || fail "Usage: $0 $ACTION PACKAGE [USER]"
        set_user "${2:-}"
        PKG="$1"
        case "$PKG" in
            ""|*[!A-Za-z0-9._]*) fail "Invalid package name: $PKG" ;;
        esac
        [ "$ACTION" = inspect ] || [ "$PKG" != "$PLAY_PKG" ] ||
            fail "Refusing to modify the Play Store package itself."
        pm path --user "$USER_ID" "$PKG" 2>/dev/null | grep -q '^package:' ||
            fail "Package is not installed for user $USER_ID: $PKG"
        case "$ACTION" in
            inspect) inspect_pkg ;;
            repair) repair_pkg ;;
            clear-efuse) clear_efuse ;;
        esac
        ;;
    play-uid)
        [ $# -le 1 ] || fail "Usage: $0 play-uid [USER]"
        set_user "${1:-}"
        UID_VALUE="$(get_play_uid)"
        [ -n "$UID_VALUE" ] || fail "Could not determine Play Store UID"
        say "$UID_VALUE"
        ;;
    apps)
        [ $# -le 1 ] || fail "Usage: $0 apps [USER]"
        set_user "${1:-}"
        list_apps
        ;;
    users)
        list_users
        ;;
    *)
        say "Usage:"
        say "  $0 inspect PACKAGE [USER]"
        say "  $0 repair PACKAGE [USER]"
        say "  $0 clear-efuse PACKAGE [USER]"
        say "  $0 play-uid [USER]"
        say "  $0 apps [USER]"
        say "  $0 users"
        say
        say "USER is an Android user ID from 'users'. It defaults to 0, the main user."
        exit 1
        ;;
esac
