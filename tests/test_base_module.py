import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest

from shells import command, path

SRC = Path(__file__).resolve().parents[1] / 'modules/playstore-base/module-src'
SCRIPT = SRC / 'post-fs-data.sh'


class PostFsDataTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        moddir = self.root / 'module'
        self.apk = moddir / 'system/product/priv-app/FakeStore/FakeStore.apk'
        self.apk.parent.mkdir(parents=True)
        self.apk.write_text('apk')
        self.perms = moddir / 'system/product/etc/permissions/privapp-permissions-com.android.vending.xml'
        self.perms.parent.mkdir(parents=True)
        self.perms.write_text('<permissions/>')
        self.mounts = self.root / 'mounts'
        self.state = self.root / 'initialized'
        self.mounted = self.root / 'mounted'
        self.cache = self.root / 'package_cache'
        self.cache.mkdir()
        (self.cache / 'entry').write_text('cached parse')
        script = SCRIPT.read_text()
        for old, new in (('/data/adb/playstore_base_initialized_v2', self.state),
                         ('/data/adb/playstore_base-postfs.log', self.root / 'log'),
                         ('/dev/playstore_base.mounted', self.mounted),
                         ('/data/system/package_cache', self.cache)):
            script = script.replace(old, str(new))
        self.script = moddir / 'post-fs-data.sh'
        self.script.write_text(script)
        for name in ('resetprop', 'chcon', 'ls'):
            self.mock(name, 'exit 0')
        self.env = dict(os.environ, PATH=path(self.bin))

    def mock(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o755)

    def boot(self, mount_rc):
        self.mock('mount', f'echo "$4" >> {self.mounts}; exit {mount_rc}')
        return subprocess.run(command(self.script), env=self.env, capture_output=True, text=True)

    def test_initialized_mount_keeps_cache(self):
        self.state.touch()
        self.assertEqual(self.boot(0).returncode, 0)
        self.assertTrue(self.mounted.exists())
        self.assertTrue((self.cache / 'entry').exists())

    def test_failed_mount_drops_cache_and_marker(self):
        self.state.touch()
        self.assertEqual(self.boot(1).returncode, 1)
        self.assertFalse(self.mounted.exists())
        self.assertFalse(self.state.exists())
        self.assertEqual(list(self.cache.iterdir()), [])

    def mounted_targets(self):
        return self.mounts.read_text().split() if self.mounts.exists() else []

    def test_mounts_allowlist_before_apk(self):
        self.assertEqual(self.boot(0).returncode, 0)
        self.assertEqual(self.mounted_targets(), [
            '/product/etc/permissions/privapp-permissions-com.android.vending.xml',
            '/product/priv-app/FakeStore/FakeStore.apk',
        ])
        # The first boot must not reuse what PackageManager parsed from FakeStore.
        self.assertEqual(list(self.cache.iterdir()), [])

    def test_missing_allowlist_skips_apk(self):
        # Mounting the APK without its allowlist makes system_server crash on boot.
        self.perms.unlink()
        self.assertEqual(self.boot(0).returncode, 1)
        self.assertEqual(self.mounted_targets(), [])
        self.assertFalse(self.mounted.exists())

    def test_phonesky_layout_skips_mounts_and_cache(self):
        # customize.sh moves the APK here on ROMs without FakeStore.
        phonesky = self.apk.parent.parent / 'Phonesky/Phonesky.apk'
        phonesky.parent.mkdir()
        self.apk.rename(phonesky)
        self.apk.parent.rmdir()
        for _ in range(2):
            self.assertEqual(self.boot(0).returncode, 0)
        self.assertEqual(self.mounted_targets(), [])
        self.assertTrue((self.cache / 'entry').exists())
        self.assertFalse(self.state.exists())


class ServiceTests(unittest.TestCase):
    def test_marks_only_boots_with_the_play_store_mounted(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / 'bin').mkdir()
            for name, body in (('getprop', 'echo 1'), ('dumpsys', f'echo "$*" >> "{root / "dumpsys.log"}"')):
                (root / 'bin' / name).write_text(f'#!/bin/sh\n{body}\n')
                (root / 'bin' / name).chmod(0o755)
            script = (SRC / 'service.sh').read_text()
            for old, new in (('/data/adb/playstore_base_initialized_v2', 'initialized'),
                             ('/dev/playstore_base.mounted', 'mounted'),
                             ('/data/adb/modules/playstore_xray_privacy_filter', 'filter')):
                script = script.replace(old, str(root / new))
            (root / 'service.sh').write_text(script)

            def boot():
                subprocess.run(command(root / 'service.sh'), env=dict(os.environ, PATH=path(root / 'bin')), check=False)
                return (root / 'initialized').exists()

            # The filter removes the device-idle exemption, so it must stay out.
            (root / 'filter').mkdir()
            self.assertFalse(boot())
            self.assertFalse((root / 'dumpsys.log').exists())
            (root / 'filter/disable').touch()
            (root / 'mounted').touch()
            self.assertTrue(boot())
            self.assertIn('+com.android.vending', (root / 'dumpsys.log').read_text())


GOOGLE = '7C:E8:3C:1B:71:F3:D5:72:FE:D0:4C:8D:40:C5:CB:10:FF:75:E6:D8:7D:9D:F6:FB:D5:3F:04:68:C2:90:50:53'
MICROG = '9B:D0:67:27:E6:27:96:C0:13:0E:B6:DA:B3:9B:73:15:74:51:58:2C:BD:13:8E:86:C4:68:AC:C3:95:D1:41:65'


class CustomizeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.modpath = self.root / 'module'
        self.apps = self.modpath / 'system/product/priv-app'
        (self.apps / 'FakeStore').mkdir(parents=True)
        (self.apps / 'FakeStore/FakeStore.apk').write_text('bundled play store')
        (self.apps / 'FakeStore/PUT_PLAYSTORE_APK_HERE.txt').write_text('placeholder')
        self.gms_perms = self.modpath / 'system/product/etc/permissions/privapp-permissions-playstore-base-gmscore.xml'
        self.gms_perms.parent.mkdir(parents=True)
        self.gms_perms.write_text('<permissions/>')
        self.rom = self.root / 'rom'
        self.rom.mkdir()
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.installed = {}
        self.signers = {}
        script = (SRC / 'customize.sh').read_text()
        script = script.replace('/data/adb/modules/playstore_base', str(self.root / 'old'))
        script = script.replace('/data/adb/playstore_base_initialized_v2', str(self.root / 'initialized'))
        script = script.replace('/data/app/', str(self.root / 'data/app') + '/')
        script = script.replace('/product/priv-app/FakeStore/FakeStore.apk', str(self.rom / 'FakeStore.apk'))
        for part in ('system', 'product', 'system_ext'):
            script = script.replace(f'/{part}/priv-app/GmsCore', str(self.rom / f'{part}-GmsCore'))
        self.script = self.root / 'customize.sh'
        self.script.write_text(script)
        shutil.copy(SRC / 'common.sh', self.modpath / 'common.sh')

    def install(self):
        cases = ''.join(f'  {pkg}) printf "package:%s\\n" {" ".join(map(str, paths))} ;;\n'
                        for pkg, paths in self.installed.items())
        pm = self.bin / 'pm'
        pm.write_text(f'#!/bin/sh\ncase "$2" in\n{cases}esac\n')
        pm.chmod(0o755)
        # PackageManager prints the verified signer under "Domain verification status".
        cases = ''.join(f'  {pkg}) echo "Domain verification status:"; echo "    Signatures: [{signer}]" ;;\n'
                        for pkg, signer in self.signers.items())
        dumpsys = self.bin / 'dumpsys'
        dumpsys.write_text(f'#!/bin/sh\necho "  Package [$2] (1):"\ncase "$2" in\n{cases}esac\n')
        dumpsys.chmod(0o755)
        wrapper = ('ui_print() { echo "$1"; }\n'
                   'abort() { echo "$1"; exit 1; }\n'
                   f'MODPATH="{self.modpath}"\n'
                   f'. "{self.script}"\n')
        (self.root / 'install.sh').write_text(wrapper)
        return subprocess.run(command(self.root / 'install.sh'), capture_output=True, text=True,
                              env=dict(os.environ, PATH=path(self.bin)))

    def install_app(self, pkg, *names, signer=None):
        paths = []
        for name in names:
            path = self.root / 'data/app' / pkg / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f'{pkg} {name}')
            paths.append(path)
        self.installed[pkg] = paths
        self.signers[pkg] = signer or (GOOGLE if pkg == 'com.android.vending' else MICROG)
        return paths

    def layout(self):
        return sorted(str(p.relative_to(self.apps)) for p in self.apps.rglob('*'))

    def test_fakestore_rom_keeps_fakestore_path(self):
        (self.rom / 'FakeStore.apk').write_text('fakestore')
        (self.root / 'initialized').touch()
        self.assertEqual(self.install().returncode, 0)
        self.assertEqual(self.layout(), ['FakeStore', 'FakeStore/FakeStore.apk'])
        # The next boot has to drop the cached parse of the previous APK.
        self.assertFalse((self.root / 'initialized').exists())

    def test_rom_without_fakestore_uses_phonesky_path(self):
        apk = (self.apps / 'FakeStore/FakeStore.apk').read_bytes()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.layout(), ['Phonesky', 'Phonesky/Phonesky.apk'])
        self.assertEqual((self.apps / 'Phonesky/Phonesky.apk').read_bytes(), apk)

    def test_without_gmscore_apk_drops_gmscore_allowlist(self):
        self.assertEqual(self.install().returncode, 0)
        self.assertFalse(self.gms_perms.exists())

    def add_gmscore(self):
        (self.apps / 'PrebuiltGmsCore').mkdir()
        (self.apps / 'PrebuiltGmsCore/PrebuiltGmsCore.apk').write_text('bundled gmscore')

    def test_gmscore_is_added_when_the_rom_has_none(self):
        self.add_gmscore()
        self.assertEqual(self.install().returncode, 0)
        self.assertIn('PrebuiltGmsCore/PrebuiltGmsCore.apk', self.layout())
        self.assertTrue(self.gms_perms.exists())

    def test_gmscore_is_skipped_when_the_rom_ships_it(self):
        # A second system copy would collide with the ROM's microG.
        self.add_gmscore()
        self.install_app('com.google.android.gms', 'base.apk')
        (self.rom / 'product-GmsCore').mkdir()
        result = self.install()
        self.assertEqual(result.returncode, 0)
        self.assertNotIn('PrebuiltGmsCore', self.layout())
        self.assertFalse(self.gms_perms.exists())
        self.assertIn('Skipping the GmsCore APK', result.stdout)

    def remove_bundled_play_store(self):
        (self.apps / 'FakeStore/FakeStore.apk').unlink()

    def test_without_apk_or_installed_play_store_aborts(self):
        self.remove_bundled_play_store()
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn('The Play Store is not installed', result.stdout)

    def test_copies_the_installed_play_store_and_gmscore(self):
        self.remove_bundled_play_store()
        [play] = self.install_app('com.android.vending', 'base.apk')
        [gms] = self.install_app('com.google.android.gms', 'base.apk')
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual(self.layout(), ['Phonesky', 'Phonesky/Phonesky.apk',
                                         'PrebuiltGmsCore', 'PrebuiltGmsCore/PrebuiltGmsCore.apk'])
        self.assertEqual((self.apps / 'Phonesky/Phonesky.apk').read_bytes(), play.read_bytes())
        self.assertEqual((self.apps / 'PrebuiltGmsCore/PrebuiltGmsCore.apk').read_bytes(), gms.read_bytes())
        self.assertTrue(self.gms_perms.exists())

    def test_installed_play_store_with_splits_aborts(self):
        self.remove_bundled_play_store()
        self.install_app('com.android.vending', 'base.apk', 'split_config.arm64_v8a.apk')
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn('split APKs', result.stdout)

    def test_installed_play_store_with_another_signer_aborts(self):
        # microG Companion has the Play Store's package name.
        self.remove_bundled_play_store()
        for signer in (MICROG, f'{GOOGLE}, {MICROG}', ''):
            with self.subTest(signer=signer):
                self.install_app('com.android.vending', 'base.apk', signer=signer or 'none')
                if not signer:
                    del self.signers['com.android.vending']
                result = self.install()
                self.assertEqual(result.returncode, 1)
                self.assertIn("not Google's Play Store", result.stdout)
                self.assertIn(MICROG.replace(':', '').lower() if signer == MICROG else 'SHA-256 unknown', result.stdout)
                self.assertFalse((self.apps / 'FakeStore/FakeStore.apk').exists())

    def test_gmscore_without_update_keeps_the_installed_module_copy(self):
        # GmsCore runs from the module's system copy when it has no update.
        old = self.root / 'old/system/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk'
        old.parent.mkdir(parents=True)
        old.write_text('old module gmscore')
        self.installed['com.google.android.gms'] = ['/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk']
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.apps / 'PrebuiltGmsCore/PrebuiltGmsCore.apk').read_bytes(), old.read_bytes())

    def test_installed_gmscore_not_signed_by_microg_is_skipped(self):
        # Google Play Services in GmsCore's place must not become privileged.
        self.install_app('com.google.android.gms', 'base.apk', signer=GOOGLE)
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('PrebuiltGmsCore', self.layout())
        self.assertFalse(self.gms_perms.exists())
        self.assertIn('not signed by microG', result.stdout)

    def test_split_gmscore_keeps_the_installed_module_copy(self):
        old = self.root / 'old/system/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk'
        old.parent.mkdir(parents=True)
        old.write_text('old module gmscore')
        self.install_app('com.google.android.gms', 'base.apk', 'split_config.arm64_v8a.apk')
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn('split APKs, so it cannot be copied', result.stdout)
        self.assertIn('Keeping the GmsCore copy of the installed module', result.stdout)
        self.assertEqual((self.apps / 'PrebuiltGmsCore/PrebuiltGmsCore.apk').read_text(), 'old module gmscore')

    def test_gmscore_that_is_not_installed_is_skipped(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('PrebuiltGmsCore', self.layout())
        self.assertIn('GmsCore is not installed as a single APK', result.stdout)


PLAY_DUMP = f'''Packages:
  Package [com.android.vending] (1):
    codePath=/data/app/~~a==/com.android.vending-b==
    versionName=54.1.11-34 [0] [PR] 1016840738
    privateFlags=[ HAS_DOMAIN_URLS PRIVILEGED PRODUCT ]
    Signatures: [{GOOGLE}]
      android.permission.INSTALL_PACKAGES: granted=true
      android.permission.GET_ROLE_HOLDERS: granted=true
      android.permission.GET_ACCOUNTS_PRIVILEGED: granted=true
      android.permission.WRITE_SECURE_SETTINGS: granted=true
      android.permission.FOREGROUND_SERVICE_SYSTEM_EXEMPTED: granted=true
      android.permission.MANAGE_USERS: granted=true
Hidden system packages:
  Package [com.android.vending] (2):
    codePath=/product/priv-app/Phonesky
'''
GMS_DUMP = f'''Packages:
  Package [com.google.android.gms] (1):
    codePath=/data/app/~~c==/com.google.android.gms-d==
    versionName=0.3.18.252432
    privateFlags=[ HAS_DOMAIN_URLS PARTIALLY_DIRECT_BOOT_AWARE PRIVILEGED PRODUCT ]
    Signatures: [{MICROG}]
Hidden system packages:
  Package [com.google.android.gms] (2):
    codePath=/product/priv-app/PrebuiltGmsCore
'''


class DoctorTests(unittest.TestCase):
    """doctor.sh on the tested setup, and with each problem it names."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.modules = self.root / 'modules'
        self.omk = self.root / 'omk'
        self.omk.mkdir()
        self.prefs = self.root / 'prefs.xml'
        moddir = self.modules / 'playstore_base'
        moddir.mkdir(parents=True)
        shutil.copy(SRC / 'common.sh', moddir / 'common.sh')
        script = (SRC / 'doctor.sh').read_text()
        self.mounted = self.root / 'mounted'
        for old, new in (('/data/adb/modules', self.modules), ('/data/misc/keystore/omk', self.omk),
                         ('/dev/playstore_base.mounted', self.mounted),
                         ('/data/data/com.google.android.gms/shared_prefs/com.google.android.gms_preferences.xml',
                          self.prefs)):
            script = script.replace(old, str(new))
        self.script = moddir / 'doctor.sh'
        self.script.write_text(script)
        for name in ('zygisksu', 'playintegrityfix', 'oh_my_keymint'):
            self.module(name)
        (self.modules / 'playintegrityfix/custom.pif.prop').write_text(
            'MODEL=Pixel 6a\nro.build.version.security_patch=2026-12-05\n# Estimated Expiry: 2999-01-26\n')
        (self.omk / 'injector.toml').write_text(
            'scoop = [\n  "com.google.android.gsf",\n  "com.google.android.gms",\n  "com.android.vending",\n]\n')
        (self.omk / 'config.toml').write_text(
            'boot_patchlevel = "2026-12-05"\nos_patchlevel = "auto"\nsecurity_patch = "2026-12-05"\n'
            'vendor_patchlevel = "2026-12-05"\n')
        (self.omk / 'keybox.xml').write_text('<AndroidAttestation/>')
        self.prefs.write_text('<boolean name="droidguard_block_hw_attestation" value="false" />\n')
        self.dumps = {'com.android.vending': PLAY_DUMP, 'com.google.android.gms': GMS_DUMP}
        self.processes = 'u:r:gmscore_app:s0:c512,c768 u0_a230 4834 1183 0 0 S com.google.android.gms\n'
        self.mock('id', 'echo 0')
        self.props = {}

    def mock(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o755)

    def module(self, name, description=None):
        (self.modules / name).mkdir(exist_ok=True)
        if description:
            (self.modules / name / 'module.prop').write_text(f'id={name}\ndescription={description}\n')

    def run_doctor(self):
        for pkg, dump in self.dumps.items():
            (self.root / pkg).write_text(dump)
        self.mock('dumpsys', f'cat "{self.root}/$2" 2>/dev/null')
        (self.root / 'ps').write_text(self.processes)
        self.mock('ps', f'cat "{self.root / "ps"}"')
        self.mock('getprop', 'case "$1" in\n' + ''.join(f'  {k}) echo {v} ;;\n' for k, v in self.props.items()) + 'esac')
        return subprocess.run(command(self.script), capture_output=True, text=True,
                              env=dict(os.environ, PATH=path(self.bin)))

    def test_tested_setup_passes(self):
        self.module('omk_keybox_updater', '[✅ Keybox valid until 2027-01-03] Installs keyboxes.')
        self.module('playstore_xray_privacy_filter', '[✅ Filtering] Filters the Play Store.')
        result = self.run_doctor()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('[FAIL]', result.stdout)
        self.assertNotIn('[WARN]', result.stdout)
        for line in ("[ OK ] Google's Play Store 54.1.11-34",
                     '[ OK ] Privileged system copy in /product/priv-app/Phonesky',
                     '[ OK ] Play Integrity Fork profile for Pixel 6a, valid until about 2999-01-26',
                     "[ OK ] OhMyKeymint's patch levels match the profile (2026-12-05)",
                     '[ OK ] Keybox updater: Keybox valid until 2027-01-03',
                     '[ OK ] Filtering',
                     'Problems: 0. Warnings: 0.'):
            self.assertIn(line, result.stdout)

    def test_names_each_problem(self):
        self.dumps['com.android.vending'] = (PLAY_DUMP.replace(GOOGLE, MICROG)
                                             .replace('    codePath=/product/priv-app/Phonesky\n', '')
                                             .replace('MANAGE_USERS: granted=true', 'MANAGE_USERS: granted=false'))
        self.dumps['com.google.android.gms'] = GMS_DUMP.replace(' PRIVILEGED', '')
        self.processes = self.processes.replace('gmscore_app', 'untrusted_app')
        self.prefs.write_text('<boolean name="droidguard_block_hw_attestation" value="true" />\n')
        (self.modules / 'zygisksu/disable').touch()
        (self.modules / 'playintegrityfix/custom.pif.prop').write_text(
            'ro.build.version.security_patch=2026-12-05\n# Estimated Expiry: 2026-01-01\n')
        self.module('tricky_store')
        (self.omk / 'injector.toml').write_text('scoop = ["com.google.android.gms"]\n')
        (self.omk / 'config.toml').write_text('boot_patchlevel = "2026-11-05"\nos_patchlevel = "2026-12-05"\n')
        self.module('omk_keybox_updater', '[❌ Keybox revoked] Installs keyboxes.')
        self.module('playstore_xray_privacy_filter', '[⚠️ Some firewall rules are missing, see boot.log] Filters.')
        result = self.run_doctor()
        self.assertEqual(result.returncode, 1)
        out = result.stdout
        for line in ('[FAIL] com.android.vending 54.1.11-34 is not signed by Google.',
                     '[FAIL] The Play Store has no privileged system copy.',
                     '[FAIL] Not granted: MANAGE_USERS',
                     '[FAIL] GmsCore is a normal app',
                     '[FAIL] GmsCore runs in the untrusted_app SELinux domain.',
                     '[FAIL] microG blocks hardware attestation.',
                     '[WARN] No Zygisk implementation found.',
                     '[FAIL] The Play Integrity Fork profile expired on about 2026-01-01.',
                     '[FAIL] Several keystore modules are enabled: oh_my_keymint tricky_store.',
                     "[FAIL] OhMyKeymint's injector.toml does not list: com.google.android.gsf com.android.vending",
                     # vendor_patchlevel is missing, so it follows os_patchlevel.
                     "[FAIL] Set boot_patchlevel in OhMyKeymint's config.toml to 2026-12-05,",
                     '[FAIL] Keybox updater: Keybox revoked',
                     '[WARN] Some firewall rules are missing, see boot.log',
                     'Problems: 11. Warnings: 2.'):
            self.assertIn(line, out)

    def test_reads_active_targets_and_resolves_patch_levels(self):
        (self.omk / 'injector.toml').write_text(
            'scoop = [\n  "com.google.android.gsf",\n  "com.google.android.gms",\n  # "com.android.vending",\n]\n'
            'deny_packages = ["com.android.vending"]\n')
        (self.omk / 'config.toml').write_text(
            'boot_patchlevel = "auto"\nos_patchlevel = "auto"\nsecurity_patch = "auto"\nvendor_patchlevel = "auto"\n')
        self.props = {'ro.build.version.security_patch': '2026-12-05', 'ro.vendor.build.security_patch': '2026-12-05'}
        (self.omk / 'keybox.xml').unlink()
        self.module('omk_keybox_updater', '[✅ Keybox valid until 2027-01-03] Installs keyboxes.')
        out = self.run_doctor().stdout
        self.assertIn("[FAIL] OhMyKeymint's injector.toml does not list: com.android.vending", out)
        self.assertIn("[ OK ] OhMyKeymint's patch levels match the profile (2026-12-05)", out)
        self.assertIn('Not checked, because OhMyKeymint reads it from the boot image: boot_patchlevel', out)
        self.assertIn('[FAIL] OhMyKeymint has no keybox.xml.', out)

        latest = time.strftime('%Y-%m-05')
        (self.modules / 'playintegrityfix/custom.pif.prop').write_text(f'ro.build.version.security_patch={latest}\n')
        (self.omk / 'config.toml').write_text(
            f'boot_patchlevel = "{latest.replace("-", "")}"\nos_patchlevel = "latest"\nvendor_patchlevel = "2020-01-05"\n')
        out = self.run_doctor().stdout
        self.assertIn(f"[FAIL] Set vendor_patchlevel in OhMyKeymint's config.toml to {latest},", out)

    def test_never_reports_patch_levels_it_cannot_compare(self):
        # OhMyKeymint needs a full date.
        (self.omk / 'config.toml').write_text(
            'boot_patchlevel = "auto"\nos_patchlevel = "2026-12"\nvendor_patchlevel = "2026-12-05"\n')
        self.assertIn("[FAIL] Set os_patchlevel in OhMyKeymint's config.toml", self.run_doctor().stdout)
        # autopif4.sh comments the line out when it finds no keystore module.
        profile = self.modules / 'playintegrityfix/custom.pif.prop'
        profile.write_text('#' + profile.read_text().split('\n', 1)[1])
        out = self.run_doctor().stdout
        self.assertIn('[WARN] The Play Integrity Fork profile sets no security patch', out)
        self.assertNotIn("patch levels match", out)
        (self.omk / 'config.toml').unlink()
        self.assertIn('[FAIL] OhMyKeymint has no config.toml.', self.run_doctor().stdout)

    def test_knows_the_new_module_id_of_play_integrity_fork(self):
        (self.modules / 'playintegrityfix').rename(self.modules / 'playintegrityfork')
        self.assertIn('[ OK ] Play Integrity Fork profile for Pixel 6a', self.run_doctor().stdout)

    def test_unmounted_fakestore_is_not_the_play_store(self):
        self.dumps['com.android.vending'] = PLAY_DUMP.replace('priv-app/Phonesky', 'priv-app/FakeStore')
        self.assertIn('[FAIL] The Play Store has no privileged system copy.', self.run_doctor().stdout)
        self.mounted.touch()
        self.assertIn('[ OK ] Privileged system copy in /product/priv-app/FakeStore', self.run_doctor().stdout)

    def test_missing_apps_and_modules(self):
        self.dumps = {}
        for name in ('playintegrityfix', 'oh_my_keymint'):
            shutil.rmtree(self.modules / name)
        result = self.run_doctor()
        self.assertEqual(result.returncode, 1)
        for line in ('[FAIL] The Play Store is not installed.', '[FAIL] GmsCore is not installed.',
                     '[FAIL] Play Integrity Fork is not enabled.', '[FAIL] No keystore module is enabled'):
            self.assertIn(line, result.stdout)
        self.assertNotIn('Privacy filter', result.stdout)


if __name__ == '__main__':
    unittest.main()
