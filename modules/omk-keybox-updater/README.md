# OhMyKeymint keybox updater

Root module that replaces [OhMyKeymint](https://github.com/qwq233/OhMyKeymint)'s keybox with the newest valid public keybox when you tap its Action button, and sets OhMyKeymint's patch levels to the [Play Integrity Fork](https://github.com/osm0sis/PlayIntegrityFork) profile's. It checks every downloaded keybox on the phone first and installs nothing that is expired, revoked, or has a chain that does not end in one of Google's attestation roots.

It never changes the keybox in the background. Each keybox change makes OhMyKeymint delete the app keys tied to the old keybox, so some apps may ask you to sign in again. Updating only when you choose keeps that under your control.

## Use it

Flash the ZIP in your root manager and reboot. When your Play Integrity verdict drops, the keybox is about to expire, or you have generated a new Play Integrity Fork profile, tap the module's **Action** button. You can also run its two steps from a root shell:

```sh
su -c 'sh /data/adb/modules/omk_keybox_updater/update.sh'
su -c 'sh /data/adb/modules/omk_keybox_updater/patchlevels.sh'
```

It needs OhMyKeymint installed and enabled, network access, and `curl`.

## Notifications

After boot, the module checks the current keybox in the background and posts a notification two days before it expires, when it has expired, or when Google has revoked it. The notification asks you to tap the Action button, and it comes from Android's Shell app. It appears once per problem, and again after each reboot while the problem lasts.

To check for revocation, the module downloads Google's revocation list after boot and then once a day, retrying when the download fails. It keeps the last list in `/data/adb/omk_keybox_updater/`. The background check never changes the keybox; you still update it yourself.

If [Play Integrity Fork](https://github.com/osm0sis/PlayIntegrityFork) is enabled, the module also reads the estimated expiry that `autopif4.sh` writes into `custom.pif.prop`. It posts a notification three days before that date and another one on or after that date. Tap Play Integrity Fork's Action button to generate a new profile, unless you pinned a different device fingerprint in `custom.pif.prop`, because the Action button overwrites it (see [Only `MEETS_BASIC_INTEGRITY`](../../README.md#only-meets_basic_integrity)). The date is an estimate, so the profile can stop working earlier or later. This check works without OhMyKeymint and changes nothing.

When both OhMyKeymint and Play Integrity Fork are enabled and `custom.pif.prop` sets `ro.build.version.security_patch`, the module also notifies you if `boot_patchlevel`, `os_patchlevel`, or `vendor_patchlevel` in `/data/misc/keystore/omk/config.toml` does not match it. Tap the Action button to [set them](#patch-levels).

## Status

The module also shows the results in brackets at the start of its description in the root manager, for example `[✅ Keybox valid until 2027-01-03. Profile valid until about 2027-01-26]`. `⚠️` means that the keybox or profile expires within the warning period above, that the patch levels differ, or that OhMyKeymint is disabled or has no readable keybox. `❌` means that the keybox is revoked or expired, that one of its certificates is not valid yet or cannot be read, or that the profile has passed its estimated expiry. The module updates the description after boot, every five minutes, and each time the Action button runs.

## What it does

1. Downloads Google's revocation list from `android.googleapis.com/attestation/status`. Without it, the module keeps the current keybox.
2. Checks the current keybox.
3. Downloads and checks each source:

   | Source | URL |
   |---|---|
   | [Yurikey](https://github.com/Yurii0307/yurikey) | `https://raw.githubusercontent.com/Yurii0307/yurikey/main/key` |
   | [Integrity-Box](https://github.com/MeowDump/Integrity-Box) | `https://github.com/MeowDump/Integrity-Box/releases/download/archive/Megatron` |

4. Installs the valid keybox that expires last, but only if the current keybox is invalid or expires earlier. A keybox expires when the first of its certificates does.

Downloads go directly to these hosts over verified HTTPS. The module ignores proxy variables and `curl` configuration files.

A keybox counts as valid when:

- it has an EC key (`ecdsa` or `ec`) with a private key, as OhMyKeymint requires,
- each key lists as many certificates as it contains,
- every certificate is currently valid and not on Google's revocation list, by hex or decimal serial,
- each chain ends in one of [Google's attestation roots](https://android.googleapis.com/attestation/root).

The module does not verify certificate signatures, so it does not prove that Google issued the chain. It also does not check that the private key matches its certificate. OhMyKeymint checks the key itself and rejects a keybox that does not match.

## Patch levels

OhMyKeymint's `boot_patchlevel`, `os_patchlevel`, and `vendor_patchlevel` must match the security patch of the Play Integrity Fork profile, or the verdict can drop to `MEETS_BASIC_INTEGRITY`. After it updates the keybox, the Action button sets each of them that differs to the `ro.build.version.security_patch` date in `custom.pif.prop`. It also replaces a `boot_patchlevel` of `auto` with that date, because OhMyKeymint would read `auto` from the boot image. It skips this step when Play Integrity Fork is disabled or its profile sets no security patch, and it never changes the patch levels in the background.

It copies `config.toml` to `/data/adb/omk_keybox_updater/backups/` first and keeps the five newest copies. The file also holds OhMyKeymint's secrets, so only root can read them. It changes only those three lines in `[trust]`, then renames the new file into place in one step with the old file's owner, mode, and SELinux label. OhMyKeymint usually applies new patch levels without a reboot. If its log says that other `[trust]` settings changed too, the new patch levels apply after a reboot. If it logs nothing within 15 seconds, the module keeps the new file and asks you to check `keymint.log`. If its log reports that it could not apply them, the module restores the previous file, since OhMyKeymint would not start with it.

The Action button also installs a newer public keybox when one is available, and each keybox change deletes the app keys tied to the old keybox. To set only the patch levels, run `patchlevels.sh` from a root shell.

## Install and rollback

Before it replaces the keybox, the module copies the current one to `/data/adb/omk_keybox_updater/backups/`, which only root can read. It keeps the five newest backups.

It writes the new keybox under a temporary name in OhMyKeymint's folder, sets the owner, mode, and SELinux label of the old file, and renames it to `keybox.xml` in one step. OhMyKeymint reloads it without a reboot. The module then watches `/data/misc/keystore/omk/logs/keymint.log`:

- If OhMyKeymint accepts the keybox, the module reports how many app keys OhMyKeymint deleted.
- If OhMyKeymint rejects it, the module restores the previous keybox.
- If OhMyKeymint logs nothing within 15 seconds and the file is unchanged, the module reports the keybox as installed and asks you to check the log.

## Limits

These are public keyboxes, leaked keys that many devices share. Google revokes them sooner or later, and it can stop trusting one without listing it as revoked. The module cannot detect that case. If the verdict stays at `MEETS_BASIC_INTEGRITY` with a valid keybox, see the [main README](../../README.md#only-meets_basic_integrity).

The sources often carry the same key. On 2026-11-12, Yurikey and Integrity-Box both served `Yurikey68`. When no source has a newer keybox, the module keeps the current one.

## Uninstall

Remove the module in your root manager. The keybox stays in place. Delete `/data/adb/omk_keybox_updater` to remove the backups and the saved revocation list.
