import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

from shells import command, path

def uptime():
    return int(float(Path('/proc/uptime').read_text().split()[0]))


DESCRIPTION = 'Root-only per-UID default-deny network filter.'
PROP = f'id=playstore_xray_privacy_filter\nversion=1.8\ndescription={DESCRIPTION}\nupdateJson=x\n'
MODULE = Path(__file__).resolve().parents[1] / 'modules/playstore-xray-privacy-filter'
UID = '10144'


class PrivacyFilterTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR'))
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        self.state = self.root / 'state'
        self.moddir = self.root / 'module'
        (self.moddir / 'bin').mkdir(parents=True)
        (self.moddir / 'module.prop').write_text(PROP)
        self.paused = self.root / 'paused'
        for name in ('common.sh', 'service.sh', 'uninstall.sh', 'toggle.sh'):
            script = (MODULE / name).read_text()
            for old, new in (('/data/adb/playstore_xray_privacy_filter', self.state),
                             ('/dev/playstore_xray_privacy_filter.xray.pid', self.root / 'xray.pid'),
                             ('/dev/playstore_xray_privacy_filter.watchdog.pid', self.root / 'watchdog.pid'),
                             ('/dev/playstore_xray_privacy_filter.paused', self.paused),
                             ('/dev/playstore_xray_privacy_filter.lock', self.root / 'lock'),
                             ('/dev/playstore_xray_privacy_filter.problem', self.root / 'problem'),
                             ('/data/system/packages.list', self.root / 'packages.list'),
                             ('/data/system/users', self.root / 'users'),
                             # Fewer ticks until the restart delay stops growing.
                             ('WATCH_MAX_SECONDS=3600', 'WATCH_MAX_SECONDS=240')):
                script = script.replace(old, str(new))
            (self.moddir / name).write_text(script)
        # Boot waits return at once. The watchdog's 30-second ticks are
        # recorded, also in the boot log, and the one after watch_limit ends
        # its loop.
        self.mock(self.bin / 'sleep', f'''[ "$1" -lt 30 ] && exit 0
echo "$1" >> "{self.root / 'watch'}"
echo tick >> "{self.state / 'boot.log'}"
[ "$(wc -l < "{self.root / 'watch'}")" -le "$(cat "{self.root / 'watch_limit'}" 2>/dev/null || echo 0)" ]''')
        self.env = dict(os.environ, PATH=path(self.bin))
        self.mock(self.moddir / 'bin/xray', 'exit 0')
        for name in ('iptables', 'ip6tables'):
            self.mock(self.bin / name, f'''echo "{name} $*" >> "{self.root / 'rules'}"
case "$*" in *" -C OUTPUT "*) [ -f "{self.root / 'hooked'}" ] || exit 1 ;; *" -C "*|*" -D "*) exit 1 ;;
 *" -S "*) [ ! -f "{self.root / 'hooked'}" ] || echo "-A playstore_xray -j REJECT" ;; esac
[ -f "{self.root / 'fail'}" ] && echo "$*" | grep -qf "{self.root / 'fail'}" && exit 1
exit 0''')
        self.mock(self.bin / 'ss', f'cat "{self.root / "listening"}" 2>/dev/null')
        self.mock(self.bin / 'cmd', f'''case "$*" in
 *list\\ packages*) cat "{self.root / 'pm_uid'}" 2>/dev/null ;;
 *query-services*) echo com.android.vending/com.google.android.finsky.downloadservice.DownloadService ;;
esac''')
        self.mock(self.bin / 'pm', f'echo "$*" >> "{self.root / "pm.log"}"')
        self.mock(self.bin / 'getprop', 'echo 1')
        self.mock(self.bin / 'dumpsys', f'echo "$*" >> "{self.root / "dumpsys.log"}"; echo false')
        (self.root / 'packages.list').write_text(f'com.android.vending {UID} 0 /data/user/0/x platform 3003 0 1\n')

    def mock(self, path, body):
        path.write_text('#!/bin/sh\n' + body + '\n')
        path.chmod(0o755)

    def run_script(self, name):
        return subprocess.run(command(self.moddir / name), env=self.env,
                              capture_output=True, text=True)

    def rules(self):
        return (self.root / 'rules').read_text()

    def bootlog(self):
        return (self.state / 'boot.log').read_text()

    def test_blocks_play_store_even_if_xray_and_package_manager_never_come_up(self):
        result = self.run_script('service.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        rules = self.rules()
        for rule in (f'iptables -w -t filter -A playstore_xray -m owner --uid-owner {UID} -j REJECT',
                     f'ip6tables -w -t filter -A playstore_xray -m owner --uid-owner {UID} -j REJECT',
                     f'iptables -w -t nat -A playstore_xray -m owner --uid-owner {UID} -p tcp -j REDIRECT --to-ports 12345',
                     'iptables -w -t filter -I OUTPUT 1 -j playstore_xray',
                     'iptables -w -t nat -I OUTPUT 1 -j playstore_xray'):
            self.assertIn(rule + '\n', rules)
        self.assertIn('Play Store traffic stays blocked', self.bootlog())
        self.assertIn('rules installed', self.bootlog())

    def watch_delays(self):
        return [int(n) for n in (self.root / 'watch').read_text().split()]

    def test_restarts_xray_with_growing_delays(self):
        self.mock(self.moddir / 'bin/xray', f'echo started >> "{self.root / "starts"}"')
        (self.root / 'watch_limit').write_text('23')
        result = self.run_script('service.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(set(self.watch_delays()), {30})
        # Ticks of 30 seconds between restarts: 30 seconds doubling up to the limit.
        log = self.bootlog().split('rules installed', 1)[1]
        gaps = [part.count('tick') for part in log.split('is not running; restarting')[:-1]]
        self.assertEqual(gaps, [1, 2, 4, 8, 8])
        starts = self.root / 'starts'
        for _ in range(100):
            if starts.exists() and len(starts.read_text().split()) == 6:
                break
            time.sleep(0.05)
        self.assertEqual(len((self.root / 'starts').read_text().split()), 6)

    def test_watchdog_leaves_running_xray_alone(self):
        # A copy of bash waits in its read builtin, so /proc/PID/exe stays the
        # copy. Multi-call binaries such as coreutils refuse to run renamed.
        xray = self.moddir / 'bin/xray'
        xray.write_bytes(Path(shutil.which('bash')).resolve().read_bytes())
        xray.chmod(0o755)
        running = subprocess.Popen([str(xray), '-c', 'read -t 60 _'], stdin=subprocess.PIPE)
        self.addCleanup(running.wait)
        self.addCleanup(running.kill)
        (self.root / 'xray.pid').write_text(f'{running.pid}\n')
        (self.root / 'watch_limit').write_text('3')
        self.run_script('service.sh')
        self.assertEqual(self.watch_delays(), [30, 30, 30, 30])
        self.assertIn(f'xray already running pid={running.pid}', self.bootlog())
        self.assertNotIn('restarting', self.bootlog())

    def test_rules_precede_xray_start(self):
        self.mock(self.moddir / 'bin/xray', f'cp "{self.root / "rules"}" "{self.root / "rules_at_start"}"')
        (self.root / 'listening').write_text('LISTEN 0 4096 127.0.0.1:12345 0.0.0.0:*\n')
        self.run_script('service.sh')
        for _ in range(100):
            if (self.root / 'rules_at_start').exists():
                break
            time.sleep(0.05)
        self.assertIn('-j REJECT', (self.root / 'rules_at_start').read_text())

    def test_failed_rule_is_reported(self):
        (self.root / 'fail').write_text('REJECT\n')
        self.run_script('service.sh')
        self.assertIn('filtering is incomplete', self.bootlog())
        self.assertNotIn('rules installed', self.bootlog())

    def test_package_manager_uid_change_is_also_blocked(self):
        (self.root / 'pm_uid').write_text('package:com.android.vending uid:10200\n')
        self.run_script('service.sh')
        rules = self.rules()
        self.assertIn(f'--uid-owner {UID} -j REJECT', rules)
        self.assertIn('--uid-owner 10200 -j REJECT', rules)
        self.assertIn('UID=10200 of user 0 from PackageManager', self.bootlog())

    def add_users(self, *ids):
        users = self.root / 'users'
        users.mkdir(exist_ok=True)
        for name in ('userlist.xml', 'user.list', '0.xml.reservecopy'):
            (users / name).touch()
        for i in ids:
            (users / f'{i}.xml').touch()

    def test_blocks_the_play_store_of_every_user(self):
        self.add_users(0, 10, 11)
        self.run_script('service.sh')
        rules = self.rules()
        for uid in (UID, f'10{UID}', f'11{UID}'):
            self.assertIn(f'iptables -w -t filter -A playstore_xray -m owner --uid-owner {uid} -j REJECT\n', rules)
            self.assertIn(f'ip6tables -w -t filter -A playstore_xray -m owner --uid-owner {uid} -j REJECT\n', rules)
            self.assertIn(f'-A playstore_xray -m owner --uid-owner {uid} -p tcp -j REDIRECT', rules)
        self.assertEqual(rules.count('-A playstore_xray -m owner --uid-owner'), 9)
        self.assertEqual(rules.count('-I playstore_xray -m owner --uid-owner'), 3)
        self.assertIn('UID=1010144 of user 10 from packages.list', self.bootlog())
        pm = (self.root / 'pm.log').read_text()
        for user in (0, 10, 11):
            self.assertIn(f'disable --user {user} com.android.vending/', pm)
        self.assertEqual((self.state / 'downloadservice_disabled_by_module').read_text(), '0\n10\n11\n')

    def test_watchdog_blocks_users_created_after_boot(self):
        self.add_users(0)
        self.hook_by_table()
        (self.root / 'watch_limit').write_text('2')
        self.mock(self.bin / 'cmd', 'exit 0')

        self.on_tick(f'touch "{self.root / "users/12.xml"}"')
        self.run_script('service.sh')
        rules = self.rules()
        self.assertEqual(rules.count(f'iptables -w -t filter -A playstore_xray -m owner --uid-owner 12{UID} -j REJECT'), 1)
        log = self.bootlog()
        self.assertLess(log.index('tick'), log.index(f'UID=12{UID} of user 12'))

    def test_watchdog_retries_only_the_rules_that_failed(self):
        self.add_users(0)
        (self.root / 'watch_limit').write_text('1')
        # The IPv6 rule fails until the first watchdog tick.
        self.mock(self.bin / 'ip6tables', f'''echo "ip6tables $*" >> "{self.root / 'rules'}"
case "$*" in *" -C "*|*" -D "*) exit 1 ;; esac
case "$*" in *"-A playstore_xray"*) [ -f "{self.root / 'watch'}" ] || exit 1 ;; esac
exit 0''')
        # IPv4 -C finds the rules that were added before, by -A or -I.
        self.mock(self.bin / 'iptables', f'''echo "iptables $*" >> "{self.root / 'rules'}"
case "$*" in *" -C OUTPUT "*|*" -D "*) exit 1 ;; esac
case "$*" in *" -C "*) grep -qxF -e "$(echo "$*" | sed 's/ -C / X /')" "{self.root / 'added'}"; exit ;; esac
echo "$*" | sed 's/ -[AI] / X /' >> "{self.root / 'added'}"''')
        self.run_script('service.sh')
        log = self.bootlog()
        self.assertIn(f'rules for Play Store UID={UID} of user 0 are incomplete', log)
        self.assertIn('filtering is incomplete', log)
        self.assertLess(log.index('tick'), log.index(f'blocking Play Store UID={UID} of user 0'))
        rules = self.rules()
        self.assertEqual(rules.count(f'ip6tables -w -t filter -A playstore_xray -m owner --uid-owner {UID} -j REJECT'), 2)
        self.assertEqual(rules.count(f'iptables -w -t filter -A playstore_xray -m owner --uid-owner {UID} -j REJECT'), 1)
        self.assertEqual(rules.count(f'-I playstore_xray -m owner --uid-owner {UID} '), 1)

    def test_retried_listener_exception_stays_before_reject(self):
        # The TCP exception fails until the first watchdog tick, while REJECT
        # succeeds. The retry must not put the exception after REJECT.
        self.add_users(0)
        (self.root / 'watch_limit').write_text('1')
        # -C finds the rules that were added successfully before.
        self.mock(self.bin / 'iptables', f'''echo "iptables $*" >> "{self.root / 'rules'}"
case "$*" in *" -C OUTPUT "*|*" -D "*) exit 1 ;; esac
case "$*" in *" -C "*) grep -qxF -e "$(echo "$*" | sed 's/ -C / X /')" "{self.root / 'added'}"; exit ;; esac
case "$*" in *"-I playstore_xray"*"--dport 12345 -j RETURN"*) [ -f "{self.root / 'watch'}" ] || exit 1 ;; esac
echo "$*" | sed 's/ -[AI] / X /' >> "{self.root / 'added'}"''')
        self.run_script('service.sh')
        rules = self.rules()
        tcp = f'iptables -w -t filter -I playstore_xray -m owner --uid-owner {UID} -p tcp -d 127.0.0.1 --dport 12345 -j RETURN'
        self.assertEqual(rules.count(tcp), 2)
        self.assertNotIn('-A playstore_xray -m owner --uid-owner 10144 -p tcp -d 127.0.0.1', rules)
        self.assertEqual(rules.count(f'iptables -w -t filter -A playstore_xray -m owner --uid-owner {UID} -j REJECT'), 1)
        self.assertIn(f'blocking Play Store UID={UID} of user 0', self.bootlog())

    def hook_by_table(self):
        """iptables that keeps each table's OUTPUT jump and this module's chain."""
        for name in ('iptables', 'ip6tables'):
            self.mock(self.bin / name, f'''echo "{name} $*" >> "{self.root / 'rules'}"
table=$(echo "$*" | sed -n 's/.*-t \\([a-z]*\\).*/\\1/p')
hook="{self.root}/hook-{name}-${{table:-filter}}"
chain="{self.root}/chain-{name}-${{table:-filter}}"
rule=$(echo "$*" | sed 's/.* -[ACI] playstore_xray //')
case "$*" in
 *" -C OUTPUT "*) [ -f "$hook" ] ;;
 *" -I OUTPUT "*) if [ -f "$chain" ]; then touch "$hook"; else echo "no such target" >&2; exit 2; fi ;;
 *" -D OUTPUT "*) [ -f "$hook" ] && rm "$hook" ;;
 *" -N "*) [ ! -f "$chain" ] && touch "$chain" ;;
 *" -F "*) : > "$chain" ;;
 *" -X "*) rm "$chain" ;;
 *" -S "*) cat "$chain" ;;
 *" -C "*) grep -qxF -e "$rule" "$chain" ;;
 *" -A "*|*" -I "*) [ -f "$chain" ] && echo "$rule" >> "$chain" ;;
esac''')

    def chain(self, table):
        return (self.root / f'chain-{table}').read_text()

    def on_tick(self, body):
        """Runs shell code on every tick of the watchdog but the last, which ends it."""
        sleep = self.bin / 'sleep'
        sleep.write_text(sleep.read_text() + f'status=$?\n[ "$status" != 0 ] || {{\n{body}\n}}\nexit "$status"\n')

    def description(self):
        return (self.moddir / 'module.prop').read_text().split('description=', 1)[1].split('\n', 1)[0]

    def test_watchdog_restores_a_removed_jump(self):
        self.hook_by_table()
        (self.root / 'watch_limit').write_text('2')
        # netd rebuilds the nat table's OUTPUT on the first tick.
        self.on_tick(f'[ "$(wc -l < "{self.root / "watch"}")" != 1 ] || rm "{self.root}/hook-iptables-nat"')
        self.run_script('service.sh')
        rules = self.rules()
        self.assertEqual(rules.count('iptables -w -t nat -I OUTPUT 1 -j playstore_xray'), 2)
        self.assertEqual(rules.count('iptables -w -t filter -I OUTPUT 1 -j playstore_xray'), 1)
        self.assertEqual(self.bootlog().count('iptables nat OUTPUT lost its jump to playstore_xray; restored it'), 1)
        self.assertTrue((self.root / 'hook-iptables-nat').exists())

    def test_watchdog_puts_back_rules_that_something_else_removed(self):
        # `iptables -F` empties the chain and keeps it, so the jump alone must
        # not count as a working filter.
        for change in (': > "$chain"', 'rm "$chain"'):
            with self.subTest(change=change):
                self.setUp()
                self.hook_by_table()
                (self.root / 'watch_limit').write_text('1')
                self.on_tick(f'''for table in iptables-filter ip6tables-filter; do
 chain="{self.root}/chain-$table"; {change}; rm -f "{self.root}/hook-$table"
done''')
                self.run_script('service.sh')
                self.assertIn('OUTPUT lost its jump', self.bootlog())
                for table in ('iptables-filter', 'ip6tables-filter'):
                    self.assertIn(f'-m owner --uid-owner {UID} -j REJECT\n', self.chain(table))
                self.assertIn('--dport 12345 -j RETURN', self.chain('iptables-filter'))

    def test_watchdog_rebuilds_rules_without_packages_list(self):
        # Boot finds the Play Store only through PackageManager.
        self.hook_by_table()
        (self.root / 'packages.list').write_text('')
        (self.root / 'pm_uid').write_text('package:com.android.vending uid:10200\n')
        (self.root / 'watch_limit').write_text('1')
        self.on_tick(f'rm -f "{self.root}/hook-ip6tables-filter" "{self.root}/chain-ip6tables-filter"')
        self.run_script('service.sh')
        self.assertIn('--uid-owner 10200 -j REJECT', self.chain('ip6tables-filter'))

    def test_pause_ends_only_with_complete_rules(self):
        # Something else deletes the chains during a pause. The filter must not
        # claim to be on until the watchdog has filled them again.
        self.hook_by_table()
        toggle, out = self.moddir / 'toggle.sh', self.root / 'out'
        (self.root / 'watch_limit').write_text('2')
        self.on_tick(f'''if [ "$(wc -l < "{self.root / 'watch'}")" = 1 ]; then
 sh "{toggle}" >/dev/null; rm "{self.root}"/chain-*; sh "{toggle}" > "{out}" 2>&1; cp "{self.paused}" "{self.root}/still"
else
 cp "{self.root}/chain-ip6tables-filter" "{self.root}/refilled"; sh "{toggle}" >> "{out}"
fi''')
        self.run_script('service.sh')
        self.assertTrue((self.root / 'still').exists())
        self.assertRegex(out.read_text(), r'^Could not turn the filter back on.*\nPrivacy filter is on again')
        self.assertIn(f'--uid-owner {UID} -j REJECT', (self.root / 'refilled').read_text())
        self.assertEqual(len(list(self.root.glob('hook-*'))), 3)

    def test_pause_cannot_end_while_a_new_chain_is_empty(self):
        # Someone taps the Action button before the watchdog adds the first rule.
        self.hook_by_table()
        toggle = f'sh "{self.moddir / "toggle.sh"}"'
        ipt = self.bin / 'iptables'
        ipt.write_text(ipt.read_text().replace(' *" -C "*)', f''' *" -C "*)
 [ ! -f "{self.paused}" ] || [ -s "$chain" ] || timeout 1 {toggle} >> "{self.root / 'out'}";'''))
        (self.root / 'watch_limit').write_text('1')
        self.on_tick(f'{toggle} >/dev/null; rm "{self.root}"/chain-*')
        self.run_script('service.sh')
        self.assertEqual((self.root / 'out').read_text(), '')
        self.assertIn('-j REJECT', self.chain('iptables-filter'))

    def test_action_refuses_to_pause_before_the_play_store_was_found(self):
        self.hook_by_table()
        (self.root / 'packages.list').write_text('')
        self.run_script('service.sh')
        self.assertIn('not active', self.run_toggle().stdout)
        self.assertFalse(self.paused.exists())

    def test_filters_a_play_store_installed_after_boot(self):
        self.hook_by_table()
        packages = self.root / 'packages.list'
        line = packages.read_text()
        packages.write_text('')
        (self.root / 'watch_limit').write_text('2')
        self.on_tick(f"echo '{line.strip()}' > '{packages}'")
        self.run_script('service.sh')
        self.assertIn(f'--uid-owner {UID} -j REJECT', self.chain('ip6tables-filter'))
        self.assertIn('rules installed', self.bootlog())

    def test_removal_without_a_full_reboot_stops_the_watchdog(self):
        # KernelSU's soft restart runs uninstall.sh while the watchdog lives.
        self.hook_by_table()
        # No DownloadService to restore, which uninstall.sh does in the background.
        self.mock(self.bin / 'cmd', 'exit 0')
        (self.root / 'watch_limit').write_text('3')
        self.on_tick(f'sh "{self.moddir / "uninstall.sh"}"; mkdir -p "{self.state}"')
        self.run_script('service.sh')
        self.assertEqual(self.watch_delays(), [30])
        self.assertEqual(list(self.root.glob('chain-*')) + list(self.root.glob('hook-*')), [])

    def test_resume_keeps_a_problem_that_service_found(self):
        self.hook_by_table()
        xray = self.moddir / 'bin/xray'
        xray.write_bytes(Path(shutil.which('bash')).resolve().read_bytes())
        xray.chmod(0o755)
        running = subprocess.Popen([str(xray), '-c', 'read -t 60 _'], stdin=subprocess.PIPE)
        self.addCleanup(running.wait)
        self.addCleanup(running.kill)
        (self.root / 'xray.pid').write_text(f'{running.pid}\n')
        self.mock(self.bin / 'iptables', (self.bin / 'iptables').read_text().replace(
            'case "$*" in', 'echo "$*" | grep -q REJECT && exit 1\ncase "$*" in', 1))
        self.run_script('service.sh')
        warning = f'[⚠️ Some firewall rules are missing, see boot.log] {DESCRIPTION}'
        self.assertEqual(self.description(), warning)
        self.run_toggle()
        self.run_toggle()
        self.assertEqual(self.description(), warning)

    def test_watchdog_leaves_jumps_out_while_paused(self):
        self.hook_by_table()
        self.paused.write_text(f'{uptime() + 600}\n')
        (self.root / 'watch_limit').write_text('2')
        self.on_tick(f'rm -f "{self.root}"/hook-*')
        self.run_script('service.sh')
        self.assertNotIn('lost its jump', self.bootlog())
        self.assertFalse(list(self.root.glob('hook-*')))

    def test_description_shows_the_state(self):
        self.hook_by_table()
        self.run_script('service.sh')
        self.assertEqual(self.description(), f'[❌ Xray is not running, so the Play Store has no network] {DESCRIPTION}')

        xray = self.moddir / 'bin/xray'
        xray.write_bytes(Path(shutil.which('bash')).resolve().read_bytes())
        xray.chmod(0o755)
        running = subprocess.Popen([str(xray), '-c', 'read -t 60 _'], stdin=subprocess.PIPE)
        self.addCleanup(running.wait)
        self.addCleanup(running.kill)
        (self.root / 'xray.pid').write_text(f'{running.pid}\n')
        self.run_script('service.sh')
        self.assertEqual(self.description(), f'[✅ Filtering] {DESCRIPTION}')

        result = self.run_toggle()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertRegex(self.description(), rf'^\[⏸️ Paused until \d\d:\d\d\] {DESCRIPTION}$')
        self.run_toggle()
        self.assertEqual(self.description(), f'[✅ Filtering] {DESCRIPTION}')

        (self.root / 'fail').write_text('REJECT\n')
        self.mock(self.bin / 'iptables', (self.bin / 'iptables').read_text().replace(
            'case "$*" in', f'echo "$*" | grep -q REJECT && exit 1\ncase "$*" in', 1))
        self.run_script('service.sh')
        self.assertEqual(self.description(), f'[⚠️ Some firewall rules are missing, see boot.log] {DESCRIPTION}')

        for f in self.root.glob('hook-*'):
            f.unlink()
        self.mock(self.bin / 'iptables', 'echo "$*" >> /dev/null; case "$*" in *" -C OUTPUT "*|*" -I OUTPUT "*) exit 1 ;; esac')
        self.run_script('service.sh')
        self.assertEqual(self.description(), f'[❌ Off: firewall rules are missing, see boot.log] {DESCRIPTION}')

    def test_description_without_play_store(self):
        (self.root / 'packages.list').write_text('')
        self.run_script('service.sh')
        self.assertEqual(self.description(), f'[❌ Off: the Play Store was not found, see boot.log] {DESCRIPTION}')

    def test_marked_users_get_download_service_back(self):
        self.mark_download_service('0\n10\n')
        (self.root / 'hooked').touch()
        self.run_toggle()
        self.assertEqual((self.root / 'pm.log').read_text().split('\n')[:2],
                         [f'enable --user {u} com.android.vending/com.google.android.finsky.downloadservice.DownloadService'
                          for u in (0, 10)])
        (self.root / 'pm.log').unlink()
        self.run_toggle()
        self.assertEqual((self.root / 'pm.log').read_text().count('disable --user'), 2)
        (self.root / 'pm.log').unlink()
        self.run_script('uninstall.sh')
        for _ in range(100):
            if not self.state.exists():
                break
            time.sleep(0.05)
        self.assertFalse(self.state.exists())
        self.assertIn('enable --user 10 com.android.vending/', (self.root / 'pm.log').read_text())

    def test_pause_rolls_back_when_one_user_fails(self):
        self.mark_download_service('0\n10\n')
        (self.root / 'hooked').touch()
        self.mock(self.bin / 'pm', f'''echo "$*" >> "{self.root / 'pm.log'}"
case "$*" in "enable --user 10 "*) exit 1 ;; esac''')
        result = self.run_toggle()
        self.assertIn('filter stays on', result.stdout)
        self.assertFalse(self.paused.exists())
        pm = (self.root / 'pm.log').read_text()
        self.assertIn('disable --user 0 ', pm)
        self.assertIn('disable --user 10 ', pm)

    def test_uninstall_keeps_marker_until_download_service_is_enabled(self):
        self.state.mkdir()
        (self.state / 'downloadservice_disabled_by_module').touch()
        self.mock(self.bin / 'pm', 'exit 1')
        self.run_script('uninstall.sh')
        time.sleep(0.5)
        self.assertTrue((self.state / 'downloadservice_disabled_by_module').exists())

        self.mock(self.bin / 'pm', f'echo "$*" >> "{self.root / "pm.log"}"')
        self.run_script('uninstall.sh')
        for _ in range(100):
            if not self.state.exists():
                break
            time.sleep(0.05)
        self.assertFalse(self.state.exists())
        self.assertIn('enable --user 0 com.android.vending/', (self.root / 'pm.log').read_text())

    def test_disables_download_service_while_user_is_locked(self):
        # A locked user hides components that are not direct-boot aware unless
        # the query asks for them.
        self.mock(self.bin / 'cmd', '''case "$*" in
 *query-services*--query-flags\\ 786432*) echo com.android.vending/com.google.android.finsky.downloadservice.DownloadService ;;
esac''')
        self.run_script('service.sh')
        self.assertIn('disable --user 0 com.android.vending/com.google.android.finsky.downloadservice.DownloadService',
                      (self.root / 'pm.log').read_text())
        self.assertTrue((self.state / 'downloadservice_disabled_by_module').exists())

    def test_failed_download_service_query_is_not_reported_as_disabled(self):
        self.mock(self.bin / 'cmd', 'case "$*" in *query-services*) exit 1 ;; esac')
        self.run_script('service.sh')
        self.assertNotIn('already disabled', self.bootlog())
        self.assertIn('could not query Play Store DownloadService', self.bootlog())
        self.assertFalse((self.root / 'pm.log').exists())


    def run_toggle(self, *args):
        return subprocess.run(command(self.moddir / 'toggle.sh', *args), env=self.env,
                              capture_output=True, text=True)

    def mark_download_service(self, users=''):
        self.state.mkdir(exist_ok=True)
        (self.state / 'downloadservice_disabled_by_module').write_text(users)

    def test_action_pauses_active_filter(self):
        (self.root / 'hooked').touch()
        self.mark_download_service()
        result = self.run_toggle()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Privacy filter paused', result.stdout)
        self.assertAlmostEqual(int(self.paused.read_text()), uptime() + 600, delta=10)
        rules = self.rules()
        for rule in ('iptables -w -t filter -D OUTPUT -j playstore_xray',
                     'ip6tables -w -t filter -D OUTPUT -j playstore_xray',
                     'iptables -w -t nat -D OUTPUT -j playstore_xray'):
            self.assertIn(rule + '\n', rules)
        self.assertNotIn('-I OUTPUT', rules)
        self.assertIn('enable --user 0 com.android.vending/', (self.root / 'pm.log').read_text())
        self.assertIn('whitelist +com.android.vending', (self.root / 'dumpsys.log').read_text())
        self.assertIn('paused for 600 seconds', self.bootlog())

    def test_pause_leaves_download_service_alone_if_module_did_not_disable_it(self):
        (self.root / 'hooked').touch()
        self.run_toggle()
        self.assertTrue(self.paused.exists())
        self.assertFalse((self.root / 'pm.log').exists())

    def test_action_refuses_to_pause_inactive_filter(self):
        result = self.run_toggle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('not active', result.stdout)
        self.assertFalse(self.paused.exists())
        self.assertFalse((self.root / 'pm.log').exists())

    def test_action_resumes_paused_filter(self):
        self.mark_download_service()
        self.paused.write_text(f'{uptime() + 600}\n')
        result = self.run_toggle()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('on again', result.stdout)
        self.assertFalse(self.paused.exists())
        rules = self.rules()
        for rule in ('iptables -w -t filter -I OUTPUT 1 -j playstore_xray',
                     'ip6tables -w -t filter -I OUTPUT 1 -j playstore_xray',
                     'iptables -w -t nat -I OUTPUT 1 -j playstore_xray'):
            self.assertIn(rule + '\n', rules)
        self.assertIn('disable --user 0 com.android.vending/', (self.root / 'pm.log').read_text())
        self.assertIn('whitelist -com.android.vending', (self.root / 'dumpsys.log').read_text())

    def test_failed_download_service_enable_keeps_filter_on(self):
        (self.root / 'hooked').touch()
        self.mark_download_service()
        self.mock(self.bin / 'pm', 'exit 1')
        result = self.run_toggle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('filter stays on', result.stdout)
        self.assertFalse(self.paused.exists())
        self.assertFalse((self.root / 'rules').read_text().count(' -D '))

    def test_changes_nothing_without_lock(self):
        (self.root / 'hooked').touch()
        self.mock(self.bin / 'flock', 'exit 1')
        result = self.run_toggle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('nothing changed', result.stdout)
        self.assertFalse(self.paused.exists())

        self.paused.write_text('0\n')
        for args in ((), ('resume',)):
            result = self.run_toggle(*args)
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(self.paused.exists())
        self.assertFalse((self.root / 'rules').exists())

    def test_unreadable_resume_time_ends_pause(self):
        self.state.mkdir()
        self.paused.write_text('')
        self.run_toggle('resume')
        self.assertFalse(self.paused.exists())
        self.assertIn('resumed', self.bootlog())

    def test_failed_resume_stays_paused(self):
        self.paused.write_text(f'{uptime() + 600}\n')
        (self.root / 'fail').write_text('-I OUTPUT\n')
        result = self.run_toggle()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Could not turn the filter back on', result.stdout)
        self.assertTrue(self.paused.exists())

    def test_resume_command_does_nothing_unless_paused(self):
        result = self.run_toggle('resume')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / 'rules').exists())

    def test_watchdog_resumes_when_pause_ends(self):
        self.mark_download_service()
        self.paused.write_text(f'{uptime() + 600}\n')
        (self.root / 'watch_limit').write_text('2')
        self.run_script('service.sh')
        self.assertTrue(self.paused.exists())
        self.assertNotIn('resumed', self.bootlog())
        # The start does not take the download settings from a pause.
        self.assertFalse((self.root / 'pm.log').exists())
        self.assertFalse((self.root / 'dumpsys.log').exists())

        self.paused.write_text(f'{uptime() - 1}\n')
        (self.root / 'watch').unlink()
        self.run_script('service.sh')
        self.assertFalse(self.paused.exists())
        self.assertIn('resumed', self.bootlog())
        self.assertIn('disable --user 0 ', (self.root / 'pm.log').read_text())
        self.assertIn('whitelist -com.android.vending', (self.root / 'dumpsys.log').read_text())

    def test_watchdog_disables_download_service_for_user_created_after_boot(self):
        users = self.root / 'users'
        users.mkdir()
        (users / '0.xml').write_text('')
        (self.root / 'watch_limit').write_text('2')
        self.mock(self.bin / 'sleep', f'''[ "$1" -lt 30 ] && exit 0
n=$(($(wc -l < "{self.root / 'watch'}" 2>/dev/null || echo 0) + 1))
echo "$1" >> "{self.root / 'watch'}"
[ "$n" -eq 1 ] && : > "{users / '10.xml'}"
[ "$n" -le 2 ]''')
        self.run_script('service.sh')
        pm = (self.root / 'pm.log').read_text()
        self.assertIn('disable --user 0 com.android.vending/', pm)
        self.assertIn('disable --user 10 com.android.vending/', pm)
        self.assertEqual(set((self.state / 'downloadservice_disabled_by_module').read_text().splitlines()), {'0', '10'})

if __name__ == '__main__':
    unittest.main()
