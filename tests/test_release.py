import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]


def set_prop(root, module, key, value):
    prop = root / 'modules' / module / 'module.prop'
    lines = prop.read_text().splitlines()
    prop.write_text('\n'.join(f'{key}={value}' if line.startswith(f'{key}=') else line
                              for line in lines) + '\n')


def git(root, *args):
    subprocess.run(['git', '-c', 'user.name=Test', '-c', 'user.email=test@example.com', '-c', 'commit.gpgsign=false',
                    '-c', 'tag.gpgsign=false', *args], cwd=root, check=True, capture_output=True)


def build(root, **env):
    return subprocess.run(['bash', str(root / 'scripts/build-release.sh')],
                          capture_output=True, text=True, env=dict(os.environ, **env))


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        shutil.copytree(ROOT / 'modules', self.root / 'modules')
        shutil.copytree(ROOT / 'scripts', self.root / 'scripts')

    def release(self):
        """Tags the copy as v2026.12.0, changes play-provenance-repair, and tags v2026.12.1."""
        git(self.root, 'init', '-q')
        git(self.root, 'add', '.')
        git(self.root, 'commit', '-qm', 'feat: first release')
        git(self.root, 'tag', 'v2026.12.0')
        set_prop(self.root, 'play-provenance-repair', 'version', '9.8.7')
        set_prop(self.root, 'play-provenance-repair', 'versionCode', '987')
        git(self.root, 'commit', '-qam', 'feat(play-provenance-repair): repair faster (#20)')
        readme = self.root / 'modules/omk-keybox-updater/README.md'
        readme.write_text(readme.read_text() + '\nMore docs.\n')
        git(self.root, 'commit', '-qam', 'docs: explain the keybox updater')
        git(self.root, 'tag', 'v2026.12.1')
        return build(self.root, RELEASE_TAG='v2026.12.1', GITHUB_REPOSITORY='owner/repo')

    def test_writes_update_json_for_each_prebuilt_module(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        url = 'https://github.com/owner/repo/releases/download/v2026.12.1'
        branch = 'https://raw.githubusercontent.com/D3SOX/microg-play-store-workarounds/update'
        update = json.loads((self.root / 'dist/update/play_provenance_repair.json').read_text())
        self.assertEqual(update, {'version': '9.8.7', 'versionCode': 987,
                                  'zipUrl': f'{url}/play_provenance_repair-v9.8.7.zip',
                                  'changelog': f'{branch}/play_provenance_repair-changelog.md'})
        xray = json.loads((self.root / 'dist/update/playstore_xray_privacy_filter.json').read_text())
        self.assertTrue(xray['zipUrl'].endswith('-arm64.zip'))
        self.assertTrue((self.root / 'dist/update/omk_keybox_updater.json').exists())
        base = json.loads((self.root / 'dist/update/playstore_base.json').read_text())
        self.assertRegex(base['zipUrl'], r'/playstore_base-v[0-9.]+\.zip$')
        for module in ('play-provenance-repair', 'playstore-xray-privacy-filter', 'omk-keybox-updater',
                       'playstore-base/module-src'):
            prop = (ROOT / 'modules' / module / 'module.prop').read_text()
            update_json = next(line.split('=', 1)[1] for line in prop.splitlines() if line.startswith('updateJson='))
            self.assertTrue(update_json.startswith(f'{branch}/'), module)

    def test_changelog_lists_the_module_commits_since_the_last_release(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        notes = 'https://github.com/owner/repo/releases/tag/v2026.12.1'
        self.assertEqual((self.root / 'dist/update/play_provenance_repair-changelog.md').read_text(),
                         '## Play Install Provenance Repair 9.8.7\n\n'
                         '- feat(play-provenance-repair): repair faster (#20)\n\n'
                         f'[All changes in v2026.12.1]({notes})\n')
        # README changes are not in the changelog.
        self.assertIn('- No changes since v2026.12.0.\n',
                      (self.root / 'dist/update/omk_keybox_updater-changelog.md').read_text())

    def test_rejects_inconsistent_metadata(self):
        for key, value in (('version', 'v1.2'), ('versionCode', 'x'), ('versionCode', '07'),
                           ('updateJson', 'https://raw.githubusercontent.com/owner/repo/update/other.json'),
                           ('updateJson', 'https://example.com/releases/latest/download/play_provenance_repair.json')):
            with self.subTest(key=key):
                shutil.copy(ROOT / 'modules/play-provenance-repair/module.prop',
                            self.root / 'modules/play-provenance-repair/module.prop')
                set_prop(self.root, 'play-provenance-repair', key, value)
                result = build(self.root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('Invalid module metadata: play-provenance-repair', result.stderr)

    def test_archive_names_follow_metadata_and_only_zips_are_emitted(self):
        set_prop(self.root, 'play-provenance-repair', 'version', '9.8.7')
        def version(module):
            prop = (self.root / 'modules' / module / 'module.prop').read_text()
            return next(line.split('=', 1)[1] for line in prop.splitlines()
                        if line.startswith('version='))
        omk_version = version('omk-keybox-updater')
        xray_version = version('playstore-xray-privacy-filter')
        base_version = version('playstore-base/module-src')
        # Local build output must never reach release archives.
        (self.root / 'modules/playstore-base/playstore_base.zip').write_text('apk inside')
        (self.root / 'modules/playstore-base/module-src/system/product/priv-app/FakeStore/FakeStore.apk').write_text('apk')
        (self.root / 'modules/playstore-xray-privacy-filter/bin/xray').write_text('binary')
        result = build(self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        files = sorted(p.name for p in (self.root / 'dist').iterdir())
        self.assertEqual(files, [f'omk_keybox_updater-v{omk_version}.zip',
                                'play_provenance_repair-v9.8.7.zip',
                                f'playstore_base-v{base_version}.zip',
                                'playstore_base_module_source.zip',
                                f'playstore_xray_privacy_filter-v{xray_version}-arm64.zip'])
        for name in files:
            with zipfile.ZipFile(self.root / 'dist' / name) as archive:
                self.assertIsNone(archive.testzip())
                names = archive.namelist()
                self.assertFalse([n for n in names if n.endswith(('.zip', '.apk', 'bin/xray'))], name)
                if name.startswith('playstore_base-v'):
                    self.assertIn('module.prop', names)
                    self.assertIn('customize.sh', names)
                if name.startswith('play_provenance_repair'):
                    self.assertIn('version=9.8.7', archive.read('module.prop').decode())
                    self.assertIn('webroot/index.html', archive.namelist())
