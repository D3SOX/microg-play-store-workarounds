# Play Store Xray privacy filter

Optional ARM64 root module that limits what the real Google Play Store can reach, while Play Integrity keeps working. It needs [`playstore-base`](../playstore-base/README.md) or another privileged Play Store.

With the filter enabled:

- The Play Store cannot download or update apps, unless you [pause the filter](#pause-to-install-apps).
- The Play Store can reach only one Google host, `play-fe.googleapis.com`. Everything else it tries is blocked, including its usage logs.
- Play Store pages still load app details through that host. The filter does not take the Store offline.
- Play Integrity, licensing, and app recognition keep working.
- Aurora Store and all other apps keep normal networking. The filter does not use Android's VPN slot.

It filters the Play Store of every Android user, including work profiles, Private space, and secondary users.

## How it works

At the start of `service.sh`, before Xray starts and before the Play Store can run, the module reads the Play Store's app ID from `/data/system/packages.list` and the Android users from `/data/system/users`. Each user's Play Store has its own UID, the user ID times 100000 plus the app ID. For example, the Play Store of Private space (user 10) has UID `1010231` when the app ID is `10231`. The module adds rules for the UID of every user to its own `playstore_xray` chains at the top of `OUTPUT`, also for users that do not have the Play Store yet:

- IPv4 TCP goes to the local Xray listener on `127.0.0.1:12345`.
- Everything else is rejected, including UDP (such as QUIC), ICMP, and all IPv6.

Once PackageManager is up, the module checks the app ID again and also blocks the new UIDs if it changed. If no user has the Play Store yet, it waits until you install it. Every 30 seconds, the module adds rules for users created since boot, and puts back rules, chains, and jumps from `OUTPUT` that something else removed, for example another firewall app that runs `iptables -F`. While the filter is paused, it leaves the jumps out. The Play Store can reach the network unfiltered until the module notices, which takes up to 30 seconds. If Xray fails to start, the Play Store has no network access at all. The module checks every 30 seconds that Xray still runs and restarts it if it exited. When a restarted Xray exits again, the module doubles the wait before the next restart, up to one hour.

Xray lets TLS connections through to this host and drops all other Play Store TCP traffic:

```text
play-fe.googleapis.com
```

```text
com.android.vending (all users)
    IPv6, ICMP, UDP  ->  REJECT
    TCP              ->  Xray :12345
                           allowed host above   ->  DIRECT
                           everything else      ->  BLACKHOLE

all other apps       ->  normal networking
```

These Store and CDN hosts stayed blocked in testing:

```text
play.googleapis.com
play.google.com
www.googleapis.com
play-lh.googleusercontent.com
play-apps-features.googleusercontent.com
playconsole.static.usercontent.goog
youtube.googleapis.com
i.ytimg.com
android.clients.google.com
*.gvt1.com
playstoregatewayadapter-pa.googleapis.com
prod-lt-playstoregatewayadapter-pa.googleapis.com
```

`play.googleapis.com` receives the Play Store's usage logs (`/play/log`). While it is blocked, the Play Store retries the upload about three times a minute. The retries end at Xray on the phone and send nothing. Versions before 1.9 also allowed `play.googleapis.com`, `gmscompliance-pa.googleapis.com`, and `remoteprovisioning.googleapis.com`. Play Integrity does not need them, and the Play Store never contacted the last two in testing. Remote key provisioning runs in its own app, `com.android.rkpdapp`, which the filter does not touch.

The module also disables the Play Store's `com.google.android.finsky.downloadservice.DownloadService` for each user that has the Play Store, and removes the Play Store from the device-idle whitelist. `playstore-base` normally adds that entry so downloads work, and it skips it while this module is enabled. `IntegrityService` stays enabled.

The allowlist comes from observed traffic. Google may need other hosts in the future.

## Install

Flash the ZIP in your root manager, then reboot. Every installation and update needs a full reboot, not the soft restart that KernelSU offers. The installer needs network access. It downloads the pinned [Xray-core](#xray-core) release and checks its SHA-256. If the download or check fails, the installation stops and any installed version stays in place. Upgrades replace the installed Xray binary.

## Pause to install apps

Tap the module's Action button to pause the filter for 10 minutes. The module removes its firewall rules, re-enables `DownloadService` if the module disabled it, and adds the Play Store back to the device-idle whitelist. The Play Store can then download and update apps. No reboot is needed.

Tap the Action button again when the installation finishes. Otherwise the filter turns back on after 10 minutes, or at the next reboot if that comes first. If a firewall command fails at that point, the module logs `could not turn the filter back on` and tries again every 30 seconds. Downloads that are still running then stop. The boot log records each pause and resume. The Action button's output says whether it paused or resumed the filter, so tapping it while the filter is paused turns it back on. If the module cannot enable `DownloadService`, it does not pause.

While the filter is paused, the Play Store can update every app it is allowed to replace. Android normally refuses an update signed with a different key, so the Play Store cannot replace microG's GmsCore with Google Play Services. A signature-bypass module, such as CorePatch with "Disable signature comparison" turned on, removes that check. Turn that option off before you pause the filter, or block updates for microG with a module such as [zygisk-detach](https://github.com/j-hc/zygisk-detach).

## Status

The module shows its state in brackets at the start of its description in the root manager. It updates the description at boot, every 30 seconds, and when you pause or resume the filter:

| Status | Meaning |
|---|---|
| `✅ Filtering` | The rules are in place and Xray runs. |
| `⏸️ Paused until 14:20` | You paused the filter from the Action button. |
| `⚠️ Some firewall rules are missing, see boot.log` | A firewall command failed. The module tries again every 30 seconds. |
| `❌ Xray is not running, so the Play Store has no network` | The module restarts Xray. See [Troubleshooting](#troubleshooting). |
| `❌ Off: firewall rules are missing, see boot.log` | `OUTPUT` does not jump to the module's chains, and the module could not add the jumps back. |
| `❌ Off: the Play Store was not found, see boot.log` | The module found no Play Store. It installs the rules within 30 seconds after you install the Play Store. |

While the module is disabled, the description keeps its last status.

## Verify

Run these commands on the phone, in a terminal app or after `adb shell`. After a reboot, check the boot log. It should show the Play Store UID of each user and `rules installed`:

```sh
su -c 'cat /data/adb/playstore_xray_privacy_filter/boot.log'
```

Check Xray and its listener:

```sh
su -c 'ps -A | grep xray'
su -c 'ss -lntup | grep 12345'
```

Check the firewall rules. The packet counters show traffic going to Xray and getting rejected:

```sh
su -c 'iptables -t nat -L playstore_xray -n -v'
su -c 'iptables -L playstore_xray -n -v'
su -c 'ip6tables -L playstore_xray -n -v'
```

Check that the device-idle entry is gone. This should print `false`:

```sh
su -c 'dumpsys deviceidle whitelist =com.android.vending'
```

Check that `DownloadService` is disabled. This should print `No services found`. For another user, replace `0` with its ID from `pm list users`:

```sh
su -c 'cmd package query-services --brief --components --user 0 --query-flags 786432 -n com.android.vending/com.google.android.finsky.downloadservice.DownloadService'
```

Then run a Play Integrity check with an app installed through the Play Store.

## Troubleshooting

These boot log messages point to a problem:

| Message | Meaning |
|---|---|
| `xray did not listen on 127.0.0.1:12345; Play Store traffic stays blocked` | Xray did not start, so the Play Store has no network access and Integrity checks fail. Xray's own message in the log says why. If the binary is damaged, reinstall the module. |
| `xray pid=... is not running; restarting` | Xray exited, and the module started it again. If this repeats, check Xray's own message in the log. If the binary is damaged, reinstall the module. |
| `ERROR failed: ...` and `filtering is incomplete` | A firewall command failed, and some Play Store traffic may not be filtered. The log shows the failing command. |
| `could not resolve com.android.vending UID; no firewall rules installed` | The module found no Play Store. It checks again every 30 seconds. |
| `could not query Play Store DownloadService of user ...` | The module could not tell whether `DownloadService` is enabled for that user and left it unchanged. |
| `could not turn the filter back on` | A pause ended, but a firewall command failed, so filtering may be incomplete. The module tries again every 30 seconds. Reboot to restore it. |
| `... OUTPUT lost its jump to playstore_xray; restored it` | Something else removed the module's jump from `OUTPUT`, and the module added it back. If this repeats, another module or app rebuilds the firewall. |
| `could not restore the jump to playstore_xray in ...` | The module could not add its jump back, so the Play Store may reach the network unfiltered. Reboot. |

Versions before 1.5 checked `DownloadService` before user 0 was unlocked. Android hid the service from that check, so the module logged `Play Store DownloadService already disabled` and left it enabled. The first boot with 1.5 disables it.

If Integrity fails only while the module is enabled and the log shows no errors, Google may now need a host that is not on the allowlist. Retest after Play Store, Android, microG, or Integrity-related updates.

## Uninstall

Remove the module in your root manager and reboot. The uninstall script removes the `playstore_xray` chains and stops only the Xray process this module started. If the module disabled `DownloadService`, the script re-enables it for each user once boot completes and then deletes `/data/adb/playstore_xray_privacy_filter`. If re-enabling fails, that directory stays.

If downloads still fail after you uninstall the module, or if you only turned it off in the root manager, re-enable the service yourself. For another user, replace `0` with its ID:

```sh
su -c 'pm enable --user 0 com.android.vending/com.google.android.finsky.downloadservice.DownloadService'
```

## Limits

- Allowed connections leave the device from the Xray process, which runs as root, not from the Play Store's UID. Per-app VPN and firewall rules for the Play Store do not apply to them. Rules for root traffic do.
- DNS lookups are not filtered. Android's resolver makes them for the Play Store, so your DNS server still sees every host the Play Store looks up.
- Xray routes by the TLS server name (SNI). If Google turns on Encrypted Client Hello (ECH) for these hosts, Xray can no longer see the name, and this design stops working.
- The shipped Xray config turns off access and error logs, so the device keeps no record of Play Store traffic. The module writes only its short boot log.

## Tested result

On a Pixel 8 Pro with Android 16 and LineageOS for microG, Integrity kept passing with the filter enabled. On 2026-11-12, with filter 1.5, Play Store 54.1.11-34, and OhMyKeymint, the result was:

```text
MEETS_BASIC_INTEGRITY, MEETS_DEVICE_INTEGRITY, MEETS_STRONG_INTEGRITY
PLAY_RECOGNIZED
LICENSED
```

A Play Store update stayed at 0 bytes until it was cancelled, and the app did not change.

On 2026-12-21, the same device ran Android 17 and official LineageOS 24 with Play Store 54.1.11-34. With only `play-fe.googleapis.com` allowed, the 1.9 allowlist, it returned `MEETS_BASIC_INTEGRITY`, `MEETS_DEVICE_INTEGRITY`, `MEETS_STRONG_INTEGRITY`, `PLAY_RECOGNIZED`, and `LICENSED` right away and again after 3 hours of normal use, and Play Store pages still loaded. Each integrity check used only `play-fe.googleapis.com`.

On 2026-11-16, the same device ran Android 17 and official LineageOS 24 with microG installed as normal apps and `playstore-base` 1.4. With filter 1.5, it returned `MEETS_BASIC_INTEGRITY`, `MEETS_DEVICE_INTEGRITY`, and `MEETS_STRONG_INTEGRITY`. The filter found the Play Store's new UID by itself after the Play Store replaced microG Companion. The filter blocked the Play Store's attempts to download its own split APKs, as intended.

## Xray-core

The module ZIP does not include Xray. The installer downloads this official release:

```text
Version:  v26.11.9
Archive:  https://github.com/XTLS/Xray-core/releases/download/v26.11.9/Xray-android-arm64-v8a.zip
SHA-256:  edcefc25b9b3195b11e18624c8269a969d6aabc39c6298a9a5ab29de15d46f3b
Source:   https://github.com/XTLS/Xray-core/tree/v26.11.9
```

Xray-core is licensed under [MPL-2.0](https://github.com/XTLS/Xray-core/blob/v26.11.9/LICENSE).
