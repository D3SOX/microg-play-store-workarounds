import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
MODULE = 'modules/playstore-xray-privacy-filter'


def git(root, *args):
    subprocess.run(['git', '-C', str(root), '-c', 'user.name=t', '-c', 'user.email=t@t',
                    '-c', 'commit.gpgsign=false', '-c', 'tag.gpgsign=false', *args],
                   check=True, capture_output=True)


class UpdateXrayTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(work.cleanup)
        self.root = Path(work.name) / 'repo'
        shutil.copytree(ROOT / MODULE, self.root / MODULE)
        shutil.copytree(ROOT / 'scripts', self.root / 'scripts')
        git(self.root, 'init', '-q')
        git(self.root, 'add', '.')
        git(self.root, 'commit', '-qm', 'init')
        git(self.root, 'tag', 'v2026.11.30')
        self.module = self.root / MODULE
        self.pinned = self.read_pin()
        self.bin = Path(work.name) / 'bin'
        self.bin.mkdir()
        self.asset = Path(work.name) / 'Xray-android-arm64-v8a.zip'
        with zipfile.ZipFile(self.asset, 'w') as archive:
            archive.writestr('xray', 'binary')
            archive.writestr('geoip.dat', '')
        self.digest = 'sha256:' + hashlib.sha256(self.asset.read_bytes()).hexdigest()

    def read_pin(self):
        text = (self.module / 'customize.sh').read_text()
        return {key: next(line.split('"')[1] for line in text.splitlines() if line.startswith(key + '='))
                for key in ('XRAY_VERSION', 'XRAY_ZIP_SHA256')}

    def prop(self, key):
        return next(line.split('=', 1)[1] for line in (self.module / 'module.prop').read_text().splitlines()
                    if line.startswith(key + '='))

    def run_update(self, latest, digest=None):
        gh = self.bin / 'gh'
        gh.write_text(f'''#!/bin/sh
case "$*" in
  *tagName*) echo {latest} ;;
  *assets*) echo {digest or self.digest} ;;
  "release download {latest} "*) cp "{self.asset}" "$9" ;;
  *) exit 1 ;;
esac
''')
        gh.chmod(0o755)
        env = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}')
        return subprocess.run(['bash', str(self.root / 'scripts/update-xray.sh')],
                              env=env, capture_output=True, text=True)

    def unchanged(self):
        return subprocess.run(['git', '-C', str(self.root), 'diff', '--quiet']).returncode == 0

    def test_pins_newer_release_and_bumps_module_version(self):
        version, code = self.prop('version'), int(self.prop('versionCode'))
        result = self.run_update('v99.1.2')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'v99.1.2\n')
        self.assertEqual(self.read_pin(), {'XRAY_VERSION': 'v99.1.2',
                                           'XRAY_ZIP_SHA256': self.digest.removeprefix('sha256:')})
        for name in ('README.md', 'XRAY-NOTICE.txt'):
            text = (self.module / name).read_text()
            self.assertIn('v99.1.2', text, name)
            self.assertNotIn(self.pinned['XRAY_VERSION'], text, name)
        self.assertNotIn(self.pinned['XRAY_ZIP_SHA256'], (self.module / 'README.md').read_text())
        major, minor = version.rsplit('.', 1)
        self.assertEqual(self.prop('version'), f'{major}.{int(minor) + 1}')
        self.assertEqual(int(self.prop('versionCode')), code + 1)

    def test_keeps_module_version_already_bumped_since_last_release(self):
        prop = self.module / 'module.prop'
        prop.write_text(prop.read_text().replace('versionCode=', 'versionCode=1'))
        git(self.root, 'commit', '-qam', 'bump')
        version, code = self.prop('version'), self.prop('versionCode')
        self.assertEqual(self.run_update('v99.1.2').returncode, 0)
        self.assertEqual((self.prop('version'), self.prop('versionCode')), (version, code))

    def test_bumps_version_after_other_metadata_changes(self):
        prop = self.module / 'module.prop'
        prop.write_text(prop.read_text().replace('description=', 'description=New. '))
        git(self.root, 'commit', '-qam', 'describe')
        code = int(self.prop('versionCode'))
        self.assertEqual(self.run_update('v99.1.2').returncode, 0)
        self.assertEqual(int(self.prop('versionCode')), code + 1)

    def test_changes_nothing_when_current_or_older(self):
        for latest in (self.pinned['XRAY_VERSION'], 'v1.0.0'):
            result = self.run_update(latest)
            self.assertEqual((result.returncode, result.stdout), (0, ''), result.stderr)
            self.assertTrue(self.unchanged())

    def test_rejects_download_that_does_not_match_github_digest(self):
        result = self.run_update('v99.1.2', digest='sha256:' + '0' * 64)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not match', result.stderr)
        self.assertTrue(self.unchanged())


if __name__ == '__main__':
    unittest.main()
