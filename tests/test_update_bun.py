import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class UpdateBunTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(work.cleanup)
        self.root = Path(work.name) / 'repo'
        shutil.copytree(ROOT / 'scripts', self.root / 'scripts')
        self.pin = self.root / '.bun-version'
        self.pin.write_text('1.5.0\n')
        self.bin = Path(work.name) / 'bin'
        self.bin.mkdir()

    def run_update(self, tag):
        gh = self.bin / 'gh'
        gh.write_text(f'#!/bin/sh\n[ "$*" = "release view -R oven-sh/bun --json tagName -q .tagName" ] && echo {tag}\n')
        gh.chmod(0o755)
        env = dict(os.environ, PATH=f'{self.bin}:{os.environ["PATH"]}')
        return subprocess.run(['bash', str(self.root / 'scripts/update-bun.sh')],
                              env=env, capture_output=True, text=True)

    def test_pins_newer_release(self):
        result = self.run_update('bun-v1.10.2')
        self.assertEqual((result.returncode, result.stdout), (0, '1.10.2\n'), result.stderr)
        self.assertEqual(self.pin.read_text(), '1.10.2\n')

    def test_changes_nothing_when_current_or_older(self):
        for tag in ('bun-v1.5.0', 'bun-v1.4.5'):
            result = self.run_update(tag)
            self.assertEqual((result.returncode, result.stdout), (0, ''), result.stderr)
            self.assertEqual(self.pin.read_text(), '1.5.0\n')

    def test_rejects_unexpected_tag(self):
        for tag in ('canary', 'v1.6.0'):
            result = self.run_update(tag)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('Unexpected Bun tag', result.stderr)
            self.assertEqual(self.pin.read_text(), '1.5.0\n')


if __name__ == '__main__':
    unittest.main()
