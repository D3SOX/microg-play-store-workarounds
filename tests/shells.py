"""Shells and tools that run the module scripts.

By default the tests run the scripts with the host's sh and its tools. With
ANDROID_SHELLS=1 they use the ones a phone has, so that a script cannot rely on
something only the host provides:

- Root managers run module scripts, such as service.sh and action.sh, with
  their BusyBox: `busybox sh`.
- A root terminal and the WebUI run playfix.sh with Android's mksh, toybox,
  and the original awk.

The tools come first in PATH, after the tests' mocks. A tool that BusyBox or
toybox lacks still comes from the host. Root managers run BusyBox
in standalone mode, where applets also win over mocks, so the tests run it
without that mode.
"""

import atexit
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ANDROID = os.environ.get('ANDROID_SHELLS') == '1'
_tools = {}


def _applets(kind):
    if kind in _tools:
        return _tools[kind]
    temp = tempfile.TemporaryDirectory()
    atexit.register(temp.cleanup)
    tools = Path(temp.name)
    if kind == 'module':
        binary = shutil.which('busybox')
        names = subprocess.run([binary, '--list'], check=True, capture_output=True, text=True).stdout.split()
    else:
        binary = shutil.which('toybox')
        names = subprocess.run([binary], check=True, capture_output=True, text=True).stdout.split()
        (tools / 'awk').symlink_to(shutil.which('original-awk'))
    for name in names:
        if not (tools / name).exists():
            (tools / name).symlink_to(binary)
    _tools[kind] = str(tools)
    return _tools[kind]


def command(script, *args, kind='module'):
    """The command that runs a script: kind is 'module' or 'terminal'."""
    args = [str(script), *map(str, args)]
    if not ANDROID:
        return ['sh' if kind == 'module' else 'bash', *args]
    if kind == 'module':
        # BusyBox ash has a sleep builtin, which would win over the mocks. The
        # function runs the first sleep in PATH instead.
        return ['busybox', 'sh', '-c', 'sleep() { env sleep "$@"; }; . "$0"', *args]
    return ['mksh', *args]


def path(*dirs, kind='module'):
    """PATH with the given mock directories first."""
    tools = [_applets(kind)] if ANDROID else []
    return os.pathsep.join([*map(str, dirs), *tools, os.environ['PATH']])


class ScriptTestCase(unittest.TestCase):
    """A temporary folder with a folder of mock commands for PATH."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()

    def mock(self, name, body):
        """Writes a mock command. An absolute path puts it outside of bin."""
        path = self.bin / name
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o755)
