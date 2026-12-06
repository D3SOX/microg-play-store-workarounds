import hashlib
import io
import os
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
import zipfile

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
        for name in ('resetprop', 'chcon', 'sha256sum', 'ls'):
            self.mock(name, 'exit 0')
        self.env = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}')

    def mock(self, name, body):
        path = self.bin / name
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o755)

    def boot(self, mount_rc):
        self.mock('mount', f'echo "$4" >> {self.mounts}; exit {mount_rc}')
        return subprocess.run(['sh', str(self.script)], env=self.env, capture_output=True, text=True)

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


V2, V3 = 0x7109871a, 0xf05368c0


def lp(data):
    return struct.pack('<I', len(data)) + data


def signature_block(cert):
    # Signers > signer > signed data > (digests, certificates).
    signed_data = lp(lp(b'digest')) + lp(lp(cert) + lp(b'second certificate')) + b'attributes'
    return lp(lp(lp(signed_data) + lp(b'signatures') + lp(b'public key')))


def make_apk(path, schemes, comment=b''):
    """Writes a ZIP with an APK Signing Block that maps block IDs to certificates."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, 'w') as z:
        z.writestr('AndroidManifest.xml', 'manifest' * 100)
        z.comment = comment
    data = buf.getvalue()
    if schemes:
        eocd = data.rfind(b'PK\x05\x06')
        cd = struct.unpack('<I', data[eocd + 16:eocd + 20])[0]
        pairs = struct.pack('<QI', 4 + 40, 0x42726577) + bytes(40)
        for block_id, cert in schemes.items():
            value = signature_block(cert)
            pairs += struct.pack('<QI', 4 + len(value), block_id) + value
        size = len(pairs) + 24
        block = struct.pack('<Q', size) + pairs + struct.pack('<Q', size) + b'APK Sig Block 42'
        data = (data[:cd] + block + data[cd:eocd + 16] +
                struct.pack('<I', cd + len(block)) + data[eocd + 20:])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


GOOGLE_CERT = b'\x30\x82 Google test certificate \x00\x01\xff' * 20
OTHER_CERT = b'\x30\x82 microG test certificate' * 20


class CustomizeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.modpath = self.root / 'module'
        self.apps = self.modpath / 'system/product/priv-app'
        make_apk(self.apps / 'FakeStore/FakeStore.apk', {V3: GOOGLE_CERT})
        (self.apps / 'FakeStore/PUT_PLAYSTORE_APK_HERE.txt').write_text('placeholder')
        shutil.copy(SRC / 'apksig.awk', self.modpath / 'apksig.awk')
        self.gms_perms = self.modpath / 'system/product/etc/permissions/privapp-permissions-playstore-base-gmscore.xml'
        self.gms_perms.parent.mkdir(parents=True)
        self.gms_perms.write_text('<permissions/>')
        self.rom = self.root / 'rom'
        self.rom.mkdir()
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.installed = {}
        script = (SRC / 'customize.sh').read_text()
        script = script.replace('7ce83c1b71f3d572fed04c8d40c5cb10ff75e6d87d9df6fbd53f0468c2905053',
                                hashlib.sha256(GOOGLE_CERT).hexdigest())
        script = script.replace('9bd06727e62796c0130eb6dab39b73157451582cbd138e86c468acc395d14165',
                                hashlib.sha256(OTHER_CERT).hexdigest())
        script = script.replace('/data/adb/modules/playstore_base', str(self.root / 'old'))
        script = script.replace('/data/app/', str(self.root / 'data/app') + '/')
        script = script.replace('/product/priv-app/FakeStore/FakeStore.apk', str(self.rom / 'FakeStore.apk'))
        for part in ('system', 'product', 'system_ext'):
            script = script.replace(f'/{part}/priv-app/GmsCore', str(self.rom / f'{part}-GmsCore'))
        self.script = self.root / 'customize.sh'
        self.script.write_text(script)

    def install(self):
        cases = ''.join(f'  {pkg}) printf "package:%s\\n" {" ".join(map(str, paths))} ;;\n'
                        for pkg, paths in self.installed.items())
        pm = self.bin / 'pm'
        pm.write_text(f'#!/bin/sh\ncase "$2" in\n{cases}esac\n')
        pm.chmod(0o755)
        wrapper = ('ui_print() { echo "$1"; }\n'
                   'abort() { echo "$1"; exit 1; }\n'
                   f'MODPATH="{self.modpath}"\n'
                   f'. "{self.script}"\n')
        return subprocess.run(['sh', '-c', wrapper], capture_output=True, text=True,
                              env=dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}'))

    def install_app(self, pkg, *names, schemes=None):
        paths = []
        for name in names:
            path = self.root / 'data/app' / pkg / name
            make_apk(path, {V3: GOOGLE_CERT} if schemes is None else schemes)
            paths.append(path)
        self.installed[pkg] = paths
        return paths

    def layout(self):
        return sorted(str(p.relative_to(self.apps)) for p in self.apps.rglob('*'))

    def test_fakestore_rom_keeps_fakestore_path(self):
        (self.rom / 'FakeStore.apk').write_text('fakestore')
        self.assertEqual(self.install().returncode, 0)
        self.assertEqual(self.layout(), ['FakeStore', 'FakeStore/FakeStore.apk'])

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
        make_apk(self.apps / 'PrebuiltGmsCore/PrebuiltGmsCore.apk', {V3: OTHER_CERT})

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
        [gms] = self.install_app('com.google.android.gms', 'base.apk', schemes={V2: OTHER_CERT})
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

    def test_signer_comes_from_the_v3_block_or_else_the_v2_block(self):
        for schemes, comment in (({V2: GOOGLE_CERT}, b''),
                                 ({V2: OTHER_CERT, V3: GOOGLE_CERT}, b''),
                                 ({V3: GOOGLE_CERT}, b'zip comment')):
            with self.subTest(schemes=schemes, comment=comment):
                make_apk(self.apps / 'FakeStore/FakeStore.apk', schemes, comment)
                result = self.install()
                self.assertEqual(result.returncode, 0, result.stdout)
                shutil.rmtree(self.apps)

    def test_installed_play_store_with_another_signer_aborts(self):
        # microG Companion has the Play Store's package name.
        self.remove_bundled_play_store()
        for schemes in ({V3: OTHER_CERT}, {V3: OTHER_CERT, V2: GOOGLE_CERT}, {}):
            with self.subTest(schemes=schemes):
                self.install_app('com.android.vending', 'base.apk', schemes=schemes)
                result = self.install()
                self.assertEqual(result.returncode, 1)
                self.assertIn("not Google's Play Store", result.stdout)
                expected = hashlib.sha256(OTHER_CERT).hexdigest() if schemes else 'unreadable'
                self.assertIn(expected, result.stdout)
                # The root manager deletes the module after an abort.
                self.remove_bundled_play_store()

    def test_bundled_apk_with_another_signer_aborts(self):
        make_apk(self.apps / 'FakeStore/FakeStore.apk', {V3: OTHER_CERT})
        result = self.install()
        self.assertEqual(result.returncode, 1)
        self.assertIn('APK in this ZIP is not signed by Google', result.stdout)

    def test_gmscore_without_update_keeps_the_installed_module_copy(self):
        # GmsCore runs from the module's system copy when it has no update.
        old = self.root / 'old/system/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk'
        make_apk(old, {V3: OTHER_CERT})
        self.installed['com.google.android.gms'] = ['/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk']
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.apps / 'PrebuiltGmsCore/PrebuiltGmsCore.apk').read_bytes(), old.read_bytes())

    def test_installed_gmscore_not_signed_by_microg_is_skipped(self):
        # Google Play Services in GmsCore's place must not become privileged.
        self.install_app('com.google.android.gms', 'base.apk', schemes={V3: GOOGLE_CERT})
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('PrebuiltGmsCore', self.layout())
        self.assertFalse(self.gms_perms.exists())
        self.assertIn('not signed by microG', result.stdout)

    def test_gmscore_that_is_not_installed_is_skipped(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertNotIn('PrebuiltGmsCore', self.layout())
        self.assertIn('GmsCore is not installed as an app', result.stdout)


if __name__ == '__main__':
    unittest.main()
