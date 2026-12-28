# Play install provenance repair

Root module with a WebUI and a CLI. It fixes apps you own that complain they were not installed from Google Play, for example after you installed them with Aurora, ADB, or a restore tool.

It also fixes apps that lost their installer when you uninstalled microG Companion during the [`playstore-base` setup](../../README.md#remove-microg-companion). After that uninstall, Android sets their installer to `null`, and they can no longer see the Play Store.

It changes only install-source metadata. It does not create purchases and does not bypass a failed license check. Use it only when the real Play Store already recognizes that your account owns the app.

This problem is separate from Play Integrity. The Play Store can know that you own an app while the app still sees a non-Play install source from an earlier installation.

## Use it

Flash the ZIP in your root manager. The module needs Android 14 or later, because Android 13 does not show which app started an installation. It has no boot scripts, mounts nothing, and changes nothing until you confirm an action. KernelSU and APatch open the WebUI from the module list. Magisk has no built-in WebUI, so use the shell commands below there.

In the module's WebUI:

1. Find the app. The list shows every app you installed with its installer, such as **Play Store**, **F-Droid**, **ADB**, or **No installer**. Search by name or package name, or filter the list to apps that are **Not from Play**.
2. Tap the app to inspect it. The WebUI shows the version, installer, installer UID, initiator, originator, package source, and whether PAIRIP (Google Play automatic protection) is present.
3. Select **Repair provenance** only if the app complains about its install source.

To repair several apps, tick them in the list, or tap **Select shown** to tick every app the search and filter show, then tap **Repair** in the bar at the bottom. The WebUI lists the apps and asks you to confirm, then repairs them one after another. It shows each app's result and transcript, keeps going when one fails, and keeps failed apps selected. **Stop** ends the run after the current app. This helps after you uninstall microG Companion, when many apps lose their installer at once.

Apps from F-Droid, Obtainium, Aurora, restore tools, or manual installs can have a non-Play install source for good reasons. The WebUI never selects apps by itself, and the CLI has no command that repairs all apps.

On a phone with more than one Android user, such as Private space or a work profile, pick the user next to the search field. Private space and work profiles must be unlocked to check an app's eFuse preferences and to clear them. A locked user shows `locked` as the eFuse state.

The same actions work from a shell on the phone, in a terminal app or after `adb shell`:

```sh
su -c '/data/adb/modules/play_provenance_repair/playfix.sh inspect PACKAGE [USER]'
su -c '/data/adb/modules/play_provenance_repair/playfix.sh repair PACKAGE [USER]'
su -c '/data/adb/modules/play_provenance_repair/playfix.sh clear-efuse PACKAGE [USER]'
su -c '/data/adb/modules/play_provenance_repair/playfix.sh apps [USER]'
su -c '/data/adb/modules/play_provenance_repair/playfix.sh users'
su -c '/data/adb/modules/play_provenance_repair/playfix.sh play-uid [USER]'
```

`USER` is an Android user ID from `users`. It defaults to 0, the main user. Android keeps one installer and initiator per app, shared by every user that has it, so a repair in one user also changes them for the others. `apps` prints each user-installed app with its installer, separated by a tab.

The module's Action button shows these commands.

## What it checks

Three pieces of state can each make an app reject its install source:

```text
installerPackageName      the app that installed the package
initiatingPackageName     the app that started the installation
app-specific warning      a flag some apps store after they once saw a non-Play installer
```

An app counts as repaired when both `installerPackageName` and `initiatingPackageName` are `com.android.vending`.

## How the repair works

1. The helper first sets the installer to the Play Store, running as the Play Store's UID in that user. This equals `su <play-uid> -c 'cmd package set-installer PACKAGE com.android.vending'`. The helper looks up the UID itself.
2. If either field is still not Google Play, the helper reinstalls the app in place as the Play Store. This happens when Android rejects step 1 because the old installer has a different signing key, and when the initiator is wrong, because step 1 does not change it. The helper creates a PackageInstaller session as the Play Store's UID with `-i com.android.vending`, stages the app's currently installed APK and splits, and commits the session.

The reinstall keeps the app's data and downloads nothing. A plain `cmd package install -r` from the Play Store's UID does not work, because Android restricts install modes by calling UID.

The helper reports success only after it reads both fields as Google Play. `null` means PackageManager reports no package for that field. A missing or unreadable field is an inspection error.

| CLI exit code | Meaning |
|---|---|
| `0` | Repaired and verified. |
| `1` | The operation failed. |
| `2` | The reinstall succeeded, but the install source is still incomplete. |
| `3` | The reinstall succeeded, but verification could not read the metadata. |

When verification fails after a successful reinstall, the WebUI shows "Reinstall succeeded; verification failed". Refresh the inspection before you retry the repair.

## Stale eFuse warning

One tested app still showed its own "not installed from Google Play" warning after the repair, even though its PAIRIP license check passed. The app had stored `eFuse=true` in its preferences when it once saw a non-Play installer, and repairing Android's metadata did not reset that flag.

The helper offers `clear-efuse` only when all of these are true:

- The installer and initiator are both Google Play.
- The app has PAIRIP components.
- That exact `eFuse=true` preference exists.

It never runs automatically. It force-stops the app, saves a backup of the preferences file to `/data/adb/play_provenance_repair/backups/`, which apps cannot read, and prints the backup's path. This is a fix for the pattern seen in testing, not a general PAIRIP interface.

## Tested cases

- One app needed only the installer change, because its initiator was already `com.android.vending`.
- Another app had the Play Store as installer but `com.android.shell` as initiator, and failed its Play license check. The in-place reinstall fixed both fields, and the license check passed without data loss.
- A third app needed the [eFuse cleanup](#stale-efuse-warning) after the repair.
- On official LineageOS, uninstalling microG Companion left 50 apps with a `null` installer and `com.android.shell` as initiator. The repair fixed all 50 through the in-place reinstall.

These did not fix any of the tested cases: unrestricted Play Store network access, changes to the device-idle whitelist, and re-enabling the Play Store's `DownloadService`. They affect Store downloads, not install sources.

## Uninstall

Remove the module in your root manager. eFuse backups stay in `/data/adb/play_provenance_repair/backups/`. Delete `/data/adb/play_provenance_repair` to remove them.
