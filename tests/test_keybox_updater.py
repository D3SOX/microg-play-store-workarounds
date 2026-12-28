import base64
import codecs
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import unittest

from shells import command, path

MODULE = Path(__file__).resolve().parents[1] / 'modules/omk-keybox-updater'
YURIKEY = 'https://raw.githubusercontent.com/Yurii0307/yurikey/main/key'
INTEGRITYBOX = 'https://github.com/MeowDump/Integrity-Box/releases/download/archive/Megatron'
STATUS = 'https://android.googleapis.com/attestation/status'
DAY = 86400
DESCRIPTION = 'Installs the newest public keybox.'


def openssl(*args, cwd):
    subprocess.run(['openssl', *args], cwd=cwd, check=True, capture_output=True)


class Certs:
    """A fake attestation root and EC leaf keys signed by it."""

    def __init__(self, root):
        self.dir = root / 'pki'
        self.dir.mkdir()
        self.n = 0
        # Over 25 years, so notAfter is a GeneralizedTime.
        openssl('req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
                '-keyout', 'root.key', '-out', 'root.pem', '-days', '10000', '-subj', '/CN=Test root',
                cwd=self.dir)
        der = subprocess.run(['openssl', 'x509', '-in', 'root.pem', '-outform', 'DER'], cwd=self.dir,
                             check=True, capture_output=True).stdout
        self.root_pem = (self.dir / 'root.pem').read_text()
        self.root_sha256 = hashlib.sha256(der).hexdigest()

    def leaf(self, days, serial):
        self.n += 1
        name = f'leaf{self.n}'
        openssl('req', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
                '-keyout', f'{name}.key', '-out', f'{name}.csr', '-subj', f'/CN={name}', cwd=self.dir)
        openssl('x509', '-req', '-in', f'{name}.csr', '-CA', 'root.pem', '-CAkey', 'root.key',
                '-set_serial', serial, '-days', str(days), '-out', f'{name}.pem', cwd=self.dir)
        return (self.dir / f'{name}.key').read_text(), (self.dir / f'{name}.pem').read_text()

    def key(self, days, serial='0x1001', count=None, private=True, root=None, algorithm='ecdsa'):
        key, leaf = self.leaf(days, serial)
        chain = [leaf, root or self.root_pem]
        certs = ''.join(f'<Certificate format="pem">\n{c}</Certificate>\n' for c in chain)
        private_key = f'<PrivateKey format="pem">\n{key}</PrivateKey>\n' if private else ''
        return (f'<Key algorithm="{algorithm}">\n' + private_key +
                f'<CertificateChain>\n<NumberOfCertificates>{count or len(chain)}</NumberOfCertificates>\n'
                + certs + '</CertificateChain>\n</Key>\n')

    def keybox(self, days, serial='0x1001', extra='', **options):
        return ('<?xml version="1.0"?>\n<AndroidAttestation>\n<NumberOfKeyboxes>1</NumberOfKeyboxes>\n'
                '<Keybox DeviceID="test">\n' + self.key(days, serial, **options) + extra +
                '</Keybox>\n</AndroidAttestation>\n')


def integritybox(xml):
    """Encodes a keybox like the Integrity-Box Megatron file."""
    data = codecs.encode(xml, 'rot13').encode().hex().encode()
    for _ in range(10):
        data = base64.encodebytes(data)
    return data


class KeyboxUpdaterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        cls.certs = Certs(Path(cls.temp.name))

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.omk = self.root / 'omk'
        (self.omk / 'logs').mkdir(parents=True)
        self.log = self.omk / 'logs/keymint.log'
        self.log.write_text('')
        self.keybox = self.omk / 'keybox.xml'
        self.omk_module = self.root / 'omk_module'
        self.omk_module.mkdir()
        self.backups = self.root / 'state/backups'
        self.web = self.root / 'web'
        self.web.mkdir()
        self.urls = {}
        self.replies = self.root / 'replies'

        moddir = self.root / 'module'
        moddir.mkdir()
        self.prop = moddir / 'module.prop'
        self.prop.write_text(f'id=omk_keybox_updater\ndescription={DESCRIPTION}\n')
        self.pif_module = self.root / 'pif_module'
        self.pif_module.mkdir()
        for name in ('certinfo.awk', 'keybox.awk', 'common.sh', 'update.sh', 'patchlevels.sh', 'service.sh'):
            script = (MODULE / name).read_text()
            for old, new in (('/data/adb/modules/oh_my_keymint', self.omk_module),
                             ('/data/adb/modules/playintegrityfix', self.pif_module),
                             ('/data/adb/modules/playintegrityfork', self.root / 'new_pif_module'),
                             ('/data/misc/keystore/omk', self.omk),
                             ('/data/adb/omk_keybox_updater', self.root / 'state'),
                             ('WAIT_SECONDS=15', 'WAIT_SECONDS=3')):
                script = script.replace(old, str(new))
            script = re.sub(r'GOOGLE_ROOTS="[^"]*"', f'GOOGLE_ROOTS="{self.certs.root_sha256}"', script)
            (moddir / name).write_text(script)
        self.script = moddir / 'update.sh'
        self.patchlevels = moddir / 'patchlevels.sh'
        self.service = moddir / 'service.sh'

        self.mock('id', 'echo 0')
        self.mock('chown', f'echo "$*" >> "{self.root / "chown.log"}"')
        self.mock('chcon', f'echo "$*" >> "{self.root / "chcon.log"}"')
        # Each sleep plays OhMyKeymint's next reaction to a keybox change.
        self.mock('sleep', f'''f="{self.replies}"
[ -s "$f" ] || exit 0
head -n 1 "$f" >> "{self.log}"
tail -n +2 "$f" > "$f.next"; mv "$f.next" "$f"''')
        self.mock('curl', f'''echo "$*" >> "{self.root / 'curl.log'}"
out=""; url=""
while [ "$#" -gt 0 ]; do
  case "$1" in -o) out=$2; shift ;; https://*) url=$1 ;; esac
  shift
done
file=$(awk -v u="$url" '$1 == u {{ print $2 }}' "{self.root / 'urls'}")
[ -n "$file" ] && [ -f "$file" ] || exit 22
cp "$file" "$out"''')
        self.serve(STATUS, json.dumps({'entries': {}}))

    def mock(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o755)

    def serve(self, url, content):
        path = self.web / str(len(self.urls))
        path.write_bytes(content if isinstance(content, bytes) else content.encode())
        self.urls[url] = path
        (self.root / 'urls').write_text(''.join(f'{u} {p}\n' for u, p in self.urls.items()))

    def revoke(self, *serials):
        self.serve(STATUS, json.dumps({'entries': {s: {'status': 'REVOKED'} for s in serials}}))

    def omk_replies(self, *replies):
        lines = {'ok': '[INFO] keymint::keybox - active keybox identity updated from keybox.xml (fallback=false)\n'
                       '[INFO] keymint::keymaster::db - found 3 stale keybox-bound keys to retire',
                 'reject': '[WARN] keymint::keybox - invalid keybox.xml at keybox.xml: bad key; rewriting bundled template',
                 'config': '[INFO] keymint::config - config updated via watcher',
                 'config reject': '[ERROR] keymint::config - failed to resolve changed patch levels; keeping previous values'}
        self.replies.write_text(''.join(lines[r] + '\n' for r in replies))

    def run_update(self):
        env = dict(os.environ, PATH=path(self.bin), TMPDIR=str(self.root))
        return subprocess.run(command(self.script), env=env, capture_output=True, text=True)

    def run_service(self, checks, keyboxes=()):
        """Runs service.sh until it has checked the keybox the given number of times.

        keyboxes replace keybox.xml before the second, third, and later checks.
        """
        for n, xml in enumerate(keyboxes, 1):
            (self.root / f'keybox{n}.xml').write_text(xml)
        self.mock('getprop', f'''case "$1" in
 ro.vendor.build.security_patch) echo "{getattr(self, 'vendor_patch', '')}" ;;
 ro.build.version.security_patch) ;;
 *) echo 1 ;;
esac''')
        self.mock('sleep', f'''n=$(($(cat "{self.root / 'sleeps'}" 2>/dev/null || echo 0) + 1))
echo "$n" > "{self.root / 'sleeps'}"
[ "$n" -lt {checks} ] || kill -TERM "$PPID"
[ ! -f "{self.root}/keybox$n.xml" ] || cp "{self.root}/keybox$n.xml" "{self.keybox}"''')
        self.mock('su', f'''echo "$*" >> "{self.root / 'su.log'}"
[ "$1" = 2000 ] && [ "$2" = -c ] && exec sh -c "$3"''')
        self.mock('cmd', f'printf "%s\\n" "$@" >> "{self.root / "cmd.log"}"')
        env = dict(os.environ, PATH=path(self.bin))
        subprocess.run(command(self.service), env=env, capture_output=True, text=True, timeout=60)
        log = self.root / 'cmd.log'
        return log.read_text().splitlines() if log.exists() else []

    def days_later(self, days):
        shifted = int(time.time()) + days * DAY
        self.mock('date', f'''case "$*" in
*%Y%m%d%H%M%S*) /usr/bin/date -u -d @{shifted} +%Y%m%d%H%M%S ;;
+%s) echo {shifted} ;;
*) exec /usr/bin/date "$@" ;; esac''')

    def test_service_warns_before_keybox_expires(self):
        self.keybox.write_text(self.certs.keybox(1))
        posted = self.run_service(checks=2)
        self.assertEqual(posted[:5], ['notification', 'post', '-S', 'bigtext', '-t'])
        self.assertEqual(posted[5:7], ['Keybox expires soon', 'omk_keybox_updater'])
        expiry = time.strftime('%Y-%m-%d', time.gmtime(time.time() + DAY))
        self.assertIn(f'expires on {expiry}', posted[7])
        self.assertEqual(len(posted), 8, posted)

    def test_service_notifies_once_when_keybox_expired(self):
        self.keybox.write_text(self.certs.keybox(1))
        self.days_later(2)
        posted = self.run_service(checks=3)
        self.assertEqual(posted[:5], ['notification', 'post', '-S', 'bigtext', '-t'])
        self.assertEqual(posted[5:7], ['Keybox expired', 'omk_keybox_updater'])
        expiry = time.strftime('%Y-%m-%d', time.gmtime(time.time() + DAY))
        self.assertIn(f'expired on {expiry}', posted[7])
        self.assertEqual(len(posted), 8, posted)
        self.assertEqual((self.root / 'su.log').read_text().split()[0], '2000')

    def test_service_stays_quiet_while_keybox_is_valid(self):
        self.keybox.write_text(self.certs.keybox(10))
        self.days_later(2)
        self.assertEqual(self.run_service(checks=2), [])

    def test_service_notifies_when_keybox_is_revoked(self):
        self.keybox.write_text(self.certs.keybox(10, '0xdead01'))
        self.revoke('dead01')
        posted = self.run_service(checks=2)
        self.assertEqual(posted[5], 'Keybox revoked', posted)
        self.assertIn('Google revoked the OhMyKeymint keybox.', posted[7])
        self.assertEqual(len(posted), 8, posted)

    def test_service_notifies_again_when_revoked_keybox_returns(self):
        revoked = self.certs.keybox(10, '0xdead01')
        self.keybox.write_text(revoked)
        self.revoke('dead01')
        posted = self.run_service(checks=3, keyboxes=(self.certs.keybox(10, '0x2002'), revoked))
        self.assertEqual(posted.count('Keybox revoked'), 2, posted)

    def test_service_downloads_revocation_list_once_a_day(self):
        self.keybox.write_text(self.certs.keybox(10))
        self.run_service(checks=3)
        calls = (self.root / 'curl.log').read_text().splitlines()
        self.assertEqual(len(calls), 1, calls)
        self.assertTrue(calls[0].startswith('-q '), calls)
        self.assertIn(STATUS, calls[0])

    def test_service_retries_failed_download_and_keeps_old_list(self):
        self.keybox.write_text(self.certs.keybox(10, '0xdead01'))
        state = self.root / 'state'
        state.mkdir()
        (state / 'status.json').write_text(json.dumps({'entries': {'dead01': {'status': 'REVOKED'}}}))
        self.serve(STATUS, 'not the list')
        posted = self.run_service(checks=2)
        self.assertEqual(len((self.root / 'curl.log').read_text().splitlines()), 2)
        self.assertEqual(posted[5], 'Keybox revoked', posted)

    def test_service_stays_quiet_while_ohmykeymint_is_disabled(self):
        self.keybox.write_text(self.certs.keybox(1))
        self.days_later(2)
        (self.omk_module / 'disable').touch()
        self.assertEqual(self.run_service(checks=1), [])

    def profile(self, days):
        """Writes a Play Integrity Fork profile that expires in the given number of days."""
        expiry = time.strftime('%Y-%m-%d', time.gmtime(time.time() + days * DAY))
        (self.pif_module / 'custom.pif.prop').write_text(
            f'FINGERPRINT=google/husky_beta/husky:17/X/1:user/release-keys\n\n'
            f'# Canary Released: 2026-11-04\n# Estimated Expiry: {expiry}\n')
        return expiry

    def test_service_warns_before_profile_expires(self):
        self.keybox.write_text(self.certs.keybox(10))
        expiry = self.profile(2)
        posted = self.run_service(checks=2)
        self.assertEqual(posted[5:7], ['Play Integrity profile expires soon', 'omk_keybox_updater_pif'], posted)
        self.assertIn(f'expires on {expiry}.', posted[7])
        self.assertIn('Action button of Play Integrity Fork', posted[7])
        self.assertEqual(len(posted), 8, posted)

    def test_service_notifies_when_profile_expired(self):
        expiry = self.profile(-1)
        posted = self.run_service(checks=1)
        self.assertEqual(posted[5], 'Play Integrity profile expired', posted)
        self.assertIn(f'expired on {expiry}.', posted[7])

    def test_service_notifies_expired_on_profile_expiry_date(self):
        expiry = self.profile(0)
        posted = self.run_service(checks=1)
        self.assertEqual(posted[5], 'Play Integrity profile expired', posted)
        self.assertIn(f'expired on {expiry}.', posted[7])

    def test_service_warns_about_profile_without_ohmykeymint(self):
        self.profile(-1)
        (self.omk_module / 'disable').touch()
        self.assertEqual(self.run_service(checks=1)[5], 'Play Integrity profile expired')

    def test_service_notifies_about_keybox_and_profile_separately(self):
        self.keybox.write_text(self.certs.keybox(10, '0xdead01'))
        self.revoke('dead01')
        self.profile(1)
        posted = self.run_service(checks=2)
        self.assertEqual([posted[i] for i in (5, 13)], ['Keybox revoked', 'Play Integrity profile expires soon'])
        self.assertEqual(len(posted), 16, posted)

    def test_service_stays_quiet_about_current_or_unknown_profile(self):
        self.profile(10)
        self.assertEqual(self.run_service(checks=1), [])
        (self.pif_module / 'custom.pif.prop').write_text('# Estimated Expiry: Unknown\n')
        self.assertEqual(self.run_service(checks=1), [])

    def test_service_ignores_profile_while_play_integrity_fork_is_disabled(self):
        self.profile(-1)
        (self.pif_module / 'disable').touch()
        self.assertEqual(self.run_service(checks=1), [])

    def test_service_notifies_on_patch_level_mismatch(self):
        self.keybox.write_text(self.certs.keybox(10))
        expiry = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 10 * DAY))
        (self.pif_module / 'custom.pif.prop').write_text(
            f'ro.build.version.security_patch=2026-12-05\n# Estimated Expiry: {expiry}\n')
        (self.omk / 'config.toml').write_text(
            '[trust]\nboot_patchlevel = "2026-11-05"\nos_patchlevel = "2026-11-05"\n'
            'security_patch = "auto"\nvendor_patchlevel = "2026-11-05"\n')
        posted = self.run_service(checks=2)
        self.assertEqual(posted[5:7], ['OhMyKeymint patch level mismatch', 'omk_keybox_updater_patch'], posted)
        self.assertIn('2026-12-05', posted[7])
        self.assertEqual(len(posted), 8, posted)

    def test_service_stays_quiet_when_patch_levels_match_or_pif_commented(self):
        self.keybox.write_text(self.certs.keybox(10))
        expiry = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 10 * DAY))
        (self.pif_module / 'custom.pif.prop').write_text(
            f'ro.build.version.security_patch=2026-12-05\n# Estimated Expiry: {expiry}\n')
        (self.omk / 'config.toml').write_text(
            '[trust]\nboot_patchlevel = "2026-12-05"\nos_patchlevel = "auto"\n'
            'security_patch = "2026-12-05"\nvendor_patchlevel = "2026-12-05"\n')
        self.assertEqual(self.run_service(checks=1), [])

        (self.pif_module / 'custom.pif.prop').write_text(
            f'#ro.build.version.security_patch=2026-12-05\n# Estimated Expiry: {expiry}\n')
        (self.omk / 'config.toml').write_text(
            '[trust]\nboot_patchlevel = "2026-11-05"\nos_patchlevel = "2026-11-05"\n'
            'vendor_patchlevel = "2026-11-05"\n')
        self.assertEqual(self.run_service(checks=1), [])

    def description(self):
        return self.prop.read_text().split('description=', 1)[1].rstrip('\n')

    def test_description_shows_keybox_and_profile(self):
        self.keybox.write_text(self.certs.keybox(30))
        self.profile(20)
        self.run_service(checks=1)
        keybox = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 30 * DAY))
        profile = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 20 * DAY))
        self.assertEqual(self.description(),
                         f'[✅ Keybox valid until {keybox}. Profile valid until about {profile}] {DESCRIPTION}')

    def test_description_shows_the_worst_problem_first(self):
        self.keybox.write_text(self.certs.keybox(30, '0xdead01'))
        self.revoke('dead01')
        self.profile(2)
        self.run_service(checks=1)
        profile = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 2 * DAY))
        self.assertEqual(self.description(), f'[❌ Keybox revoked. Profile expires on {profile}] {DESCRIPTION}')

    def test_description_without_ohmykeymint_or_keybox(self):
        (self.omk_module / 'disable').touch()
        self.run_service(checks=1)
        self.assertEqual(self.description(), f'[⚠️ OhMyKeymint is disabled] {DESCRIPTION}')
        (self.omk_module / 'disable').unlink()
        (self.pif_module / 'custom.pif.prop').write_text('ro.build.version.security_patch=2026-11-05\n')
        (self.omk / 'config.toml').write_text('boot_patchlevel = "2026-10-05"\n')
        (self.root / 'sleeps').unlink()
        self.run_service(checks=1)
        self.assertEqual(self.description(),
                         f'[⚠️ No readable keybox. Patch levels differ from the profile] {DESCRIPTION}')

    def test_description_rejects_a_certificate_that_is_not_valid_yet(self):
        self.keybox.write_text(self.certs.keybox(30))
        self.days_later(-1)
        self.run_service(checks=1)
        self.assertEqual(self.description(),
                         f'[❌ Keybox has a certificate that is not valid yet or cannot be read] {DESCRIPTION}')

    def test_patch_levels_follow_ohmykeymint_auto_values(self):
        self.keybox.write_text(self.certs.keybox(10))
        expiry = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 10 * DAY))
        (self.pif_module / 'custom.pif.prop').write_text(
            f'ro.build.version.security_patch=2026-12-05\n# Estimated Expiry: {expiry}\n')
        # The vendor level follows the device; boot_patchlevel comes from vbmeta.
        (self.omk / 'config.toml').write_text(
            'boot_patchlevel = "auto"\nos_patchlevel = "2026-12-05"\nvendor_patchlevel = "auto"\n')
        self.vendor_patch = '2026-12-05'
        self.assertEqual(self.run_service(checks=1), [])
        (self.root / 'sleeps').unlink()
        self.vendor_patch = '2026-10-05'
        posted = self.run_service(checks=1)
        self.assertEqual(posted[5], 'OhMyKeymint patch level mismatch', posted)

    def test_update_shares_the_fresh_revocation_list(self):
        self.keybox.write_text(self.certs.keybox(30, '0xdead01'))
        state = self.root / 'state'
        state.mkdir()
        (state / 'status.json').write_text(json.dumps({'entries': {}}))
        self.revoke('dead01')
        self.run_update()
        self.assertIn('dead01', (state / 'status.json').read_text())
        self.assertEqual(self.description(), f'[❌ Keybox revoked] {DESCRIPTION}')

    def test_update_refreshes_the_description(self):
        self.keybox.write_text(self.certs.keybox(1))
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(40, '0x3003').encode()))
        self.omk_replies('ok')
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        expiry = time.strftime('%Y-%m-%d', time.gmtime(time.time() + 40 * DAY))
        self.assertEqual(self.description(), f'[✅ Keybox valid until {expiry}] {DESCRIPTION}')

    def test_certinfo_reads_serial_dates_and_state(self):
        _, leaf = self.certs.leaf(30, '0x00ff0001')
        der = subprocess.run(['openssl', 'x509', '-outform', 'DER'], input=leaf.encode(),
                             check=True, capture_output=True).stdout
        hexdump = subprocess.run(['od', '-An', '-v', '-tx1'], input=der, check=True, capture_output=True).stdout
        now = time.strftime('%Y%m%d%H%M%S', time.gmtime())
        out = subprocess.run(['awk', '-v', f'now={now}', '-f', str(MODULE / 'certinfo.awk')], input=hexdump,
                             check=True, capture_output=True).stdout.decode().split()
        self.assertEqual(out[:2], ['ff0001', str(0xff0001)])
        self.assertEqual(out[3][:8], time.strftime('%Y%m%d', time.gmtime(time.time() + 30 * DAY)))
        self.assertEqual(out[4], 'valid')
        root_der = subprocess.run(['openssl', 'x509', '-outform', 'DER'], input=self.certs.root_pem.encode(),
                                  check=True, capture_output=True).stdout
        hexdump = subprocess.run(['od', '-An', '-v', '-tx1'], input=root_der, check=True, capture_output=True).stdout
        out = subprocess.run(['awk', '-v', 'now=99991231000000', '-f', str(MODULE / 'certinfo.awk')],
                             input=hexdump, check=True, capture_output=True).stdout.decode().split()
        self.assertTrue(out[3].startswith('20'), out)  # GeneralizedTime
        self.assertEqual(out[4], 'expired')

    def test_installs_newer_keybox_with_backup(self):
        old = self.certs.keybox(10)
        self.keybox.write_text(old)
        self.keybox.chmod(0o640)
        new = self.certs.keybox(20, '0x2002')
        self.serve(YURIKEY, base64.b64encode(new.encode()))
        self.omk_replies('ok')
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.keybox.read_text(), new)
        self.assertEqual(self.keybox.stat().st_mode & 0o777, 0o640)
        self.assertIn(f'{os.getuid()}:{os.getgid()} ', (self.root / 'chown.log').read_text())
        self.assertEqual([p.read_text() for p in self.backups.iterdir()], [old])
        self.assertIn('u:object_r:keystore_data_file:s0', (self.root / 'chcon.log').read_text())
        self.assertIn('deleted 3 app keys', result.stdout)
        self.assertEqual([p.name for p in self.omk.iterdir() if p.name.startswith('.')], [])

    def test_downloads_ignore_curl_config_and_proxies(self):
        self.run_update()
        for line in (self.root / 'curl.log').read_text().splitlines():
            self.assertTrue(line.startswith('-q '), line)
            self.assertIn("--noproxy *", line)

    def test_keeps_current_ec_keybox_and_its_mode(self):
        current = self.certs.keybox(20, algorithm='ec')
        self.keybox.write_text(current)
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(10, '0x2002').encode()))
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Nothing changed', result.stdout)
        self.assertEqual(self.keybox.read_text(), current)

    def test_keybox_expires_with_its_first_certificate(self):
        self.keybox.write_text(self.certs.keybox(10))
        # The EC chain lasts 20 days, but the RSA entry expires in 5.
        short = self.certs.key(5, '0x3003', algorithm='rsa')
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(20, '0x2002', extra=short).encode()))
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Nothing changed', result.stdout)

    def test_keeps_current_keybox_that_expires_no_earlier(self):
        current = self.certs.keybox(20)
        self.keybox.write_text(current)
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(10, '0x2002').encode()))
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Nothing changed', result.stdout)
        self.assertEqual(self.keybox.read_text(), current)
        self.assertFalse(self.backups.exists())

    def test_replaces_revoked_current_keybox(self):
        self.keybox.write_text(self.certs.keybox(30, '0xdead01'))
        new = self.certs.keybox(10, '0x2002')
        self.serve(YURIKEY, base64.b64encode(new.encode()))
        self.revoke('dead01')
        self.omk_replies('ok')
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('is revoked', result.stdout)
        self.assertEqual(self.keybox.read_text(), new)

    def test_rejects_revoked_candidate_by_decimal_serial(self):
        current = self.certs.keybox(10)
        self.keybox.write_text(current)
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(20, '0x2002').encode()))
        self.revoke(str(0x2002))
        result = self.run_update()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('No source has a valid keybox', result.stdout)
        self.assertEqual(self.keybox.read_text(), current)

    def test_rejects_invalid_candidates(self):
        other = Certs(self.root)
        rsa = self.certs.key(20, '0x3003', algorithm='rsa')
        both = self.certs.keybox(20, extra=rsa)
        for xml, reason in ((both[:both.rindex('<CertificateChain>')], 'incomplete rsa key'),
                            (self.certs.keybox(20, algorithm='rsa'), 'no complete EC key'),
                            (self.certs.keybox(20, private=False), 'no private key'),
                            (self.certs.keybox(20, count=3), 'lists 3 certificates but has 2'),
                            (self.certs.keybox(20, root=other.root_pem), 'Google attestation root')):
            self.serve(YURIKEY, base64.b64encode(xml.encode()))
            result = self.run_update()
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertIn(reason, result.stdout)
            self.assertFalse(self.keybox.exists())

    def test_rejects_expired_candidate(self):
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(1).encode()))
        self.days_later(2)
        result = self.run_update()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('expired on', result.stdout)

    def test_picks_the_source_that_expires_last(self):
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(10).encode()))
        later = self.certs.keybox(20, '0x2002')
        self.serve(INTEGRITYBOX, integritybox(later))
        self.omk_replies('ok')
        result = self.run_update()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('Installing the integritybox keybox', result.stdout)
        self.assertEqual(self.keybox.read_text(), later)

    def test_restores_previous_keybox_when_omk_rejects_new_one(self):
        old = self.certs.keybox(10)
        self.keybox.write_text(old)
        self.serve(YURIKEY, base64.b64encode(self.certs.keybox(20, '0x2002').encode()))
        self.omk_replies('reject', 'ok')
        result = self.run_update()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('Restored the previous keybox', result.stdout)
        self.assertEqual(self.keybox.read_text(), old)

    def test_changes_nothing_without_revocation_list(self):
        del self.urls[STATUS]
        (self.root / 'urls').write_text(''.join(f'{u} {p}\n' for u, p in self.urls.items()))
        result = self.run_update()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('Could not download the revocation list', result.stdout)

    def run_patchlevels(self, pif_patch='2026-12-05', config=None):
        if pif_patch:
            (self.pif_module / 'custom.pif.prop').write_text(
                f'MODEL=Pixel 6a\nro.build.version.security_patch={pif_patch}\n')
        if config is not None:
            self.config.write_text(config)
        self.mock('getprop', 'echo 2026-10-05')
        env = dict(os.environ, PATH=path(self.bin), TMPDIR=str(self.root))
        return subprocess.run(command(self.patchlevels), env=env, capture_output=True, text=True)

    @property
    def config(self):
        return self.omk / 'config.toml'

    CONFIG = ('version = 3\n\n[crypto]\nroot_kek_seed = "secret"\n\n[trust]\nos_version = "auto"\n'
              'security_patch = "auto"\nos_patchlevel = "2026-11-05"\nvendor_patchlevel = "auto"\n'
              '  boot_patchlevel = "auto"  # from vbmeta\nvb_key = "auto"\n\n[device]\nmodel = "Pixel 8 Pro"\n')

    def test_patchlevels_match_the_profile(self):
        self.omk_replies('config')
        self.config.write_text(self.CONFIG)
        self.config.chmod(0o640)
        result = self.run_patchlevels()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.config.read_text(), self.CONFIG.replace(
            'os_patchlevel = "2026-11-05"', 'os_patchlevel = "2026-12-05"').replace(
            'vendor_patchlevel = "auto"', 'vendor_patchlevel = "2026-12-05"').replace(
            '  boot_patchlevel = "auto"  # from vbmeta', 'boot_patchlevel = "2026-12-05"'))
        self.assertEqual(self.config.stat().st_mode & 0o777, 0o640)
        self.assertIn(f'{os.getuid()}:{os.getgid()} ', (self.root / 'chown.log').read_text())
        self.assertIn('os_patchlevel: "2026-11-05" -> "2026-12-05"', result.stdout)
        self.assertIn('OhMyKeymint uses the profile\'s patch level 2026-12-05', result.stdout)
        self.assertEqual([p.read_text() for p in self.backups.glob('config-*.toml')], [self.CONFIG])
        self.assertEqual(self.backups.stat().st_mode & 0o777, 0o700)
        self.assertEqual([p.name for p in self.omk.iterdir() if p.name.startswith('.')], [])

    def test_patchlevels_change_nothing_when_they_match(self):
        config = ('[trust]\nos_patchlevel = "2026-12-05"\nvendor_patchlevel = "2026-12-05"\n'
                  'boot_patchlevel = "20261205"\n')
        result = self.run_patchlevels(config=config)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('They match the profile\'s 2026-12-05. Nothing changed.', result.stdout)
        self.assertEqual(self.config.read_text(), config)
        self.assertFalse(self.backups.exists())

    def test_patchlevels_restore_config_when_omk_rejects_it(self):
        self.omk_replies('config reject')
        result = self.run_patchlevels(config=self.CONFIG)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('Restored the previous config.toml', result.stdout)
        self.assertEqual(self.config.read_text(), self.CONFIG)

    def test_patchlevels_keep_five_backups_when_omk_rejects_the_change(self):
        self.backups.mkdir(parents=True)
        for n in range(5):
            (self.backups / f'config-20260101-00000{n}-1.toml').write_text('old')
        self.omk_replies('config reject')
        result = self.run_patchlevels(config=self.CONFIG)
        self.assertEqual(result.returncode, 1, result.stdout)
        backups = sorted(p.name for p in self.backups.glob('config-*.toml'))
        self.assertEqual(len(backups), 5, backups)
        self.assertNotIn('config-20260101-000000-1.toml', backups)
        self.assertEqual((self.backups / backups[-1]).read_text(), self.CONFIG)

    def test_patchlevels_change_nothing_without_a_trust_line(self):
        config = '[trust]\nos_patchlevel = "2026-11-05"\nvendor_patchlevel = "2026-12-05"\n'
        result = self.run_patchlevels(config=config)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('has no single boot_patchlevel line in [trust]', result.stdout)
        self.assertEqual(self.config.read_text(), config)
        self.assertFalse(self.backups.exists())

    def test_patchlevels_ignore_keys_outside_trust(self):
        config = '[device]\nos_patchlevel = "x"\n' + self.CONFIG
        result = self.run_patchlevels(config=config)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.config.read_text().startswith('[device]\nos_patchlevel = "x"\n'))

    def test_patchlevels_skip_without_profile_patch(self):
        (self.pif_module / 'custom.pif.prop').write_text('#ro.build.version.security_patch=2026-12-05\n')
        result = self.run_patchlevels(pif_patch=None, config=self.CONFIG)
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('sets no security patch', result.stdout)
        (self.pif_module / 'disable').touch()
        result = self.run_patchlevels(config=self.CONFIG)
        self.assertIn('Play Integrity Fork is not enabled', result.stdout)
        self.assertEqual(self.config.read_text(), self.CONFIG)

    def test_requires_enabled_ohmykeymint(self):
        (self.omk_module / 'disable').touch()
        result = self.run_update()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('not installed or not enabled', result.stdout)
        result = self.run_patchlevels(config=self.CONFIG)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn('not installed or not enabled', result.stdout)

    def test_knows_the_new_module_id_of_play_integrity_fork(self):
        new = self.root / 'new_pif_module'
        new.mkdir()
        (new / 'custom.pif.prop').write_text('ro.build.version.security_patch=2026-12-05\n')
        (self.pif_module / 'custom.pif.prop').write_text('ro.build.version.security_patch=2026-01-05\n')
        self.omk_replies('config')
        result = self.run_patchlevels(pif_patch=None, config=self.CONFIG)
        self.assertIn("the profile's patch level 2026-12-05", result.stdout)


if __name__ == '__main__':
    unittest.main()
