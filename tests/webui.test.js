import { expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const html = readFileSync(new URL('../modules/play-provenance-repair/webroot/index.html', import.meta.url), 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/)[1];

function harness(exec, { ksu, now = Date.now } = {}) {
  const elements = new Map();
  const document = {
    getElementById(id) {
      if (!elements.has(id)) elements.set(id, {
        textContent: '', value: '', style: {}, classList: { add() {}, remove() {}, toggle() {} }, scrollIntoView() {},
      });
      return elements.get(id);
    },
    querySelector: () => ({ value: 'all' }),
  };
  const context = vm.createContext({ document, window: { ksu }, ksu,
    setInterval: () => 1, clearInterval() {}, Date: { now }, console });
  const end = script.indexOf('  let searchTimer;');
  vm.runInContext(script.slice(0, end) + `
    globalThis.api = { runLongBackend, repairSelected, clearEfuseSelected, repairPicked, statusFor, loadApps,
      apps: () => apps, picked, setUser(id) { currentUser = id; },
      configure(mock) { exec = mock; sleep = async () => {}; allowPaint = async () => {};
        askConfirm = async () => true; selected = { pkg: 'com.example.app' }; }
    };
  })();`, context);
  context.api.configure(exec);
  return { api: context.api, element: id => document.getElementById(id) };
}

const reply = (stdout = '', errno = 0) => ({ stdout, errno, stderr: '' });

// What one poll prints: whether the process is gone, its exit code, and its output.
const poll = (gone, rc, output = '') => reply(`${gone}:${rc}\n${output}`);

for (const invalid of ['', 'garbage', '-1', '0junk']) {
  test(`missing or invalid result ${JSON.stringify(invalid)} cannot report success`, async () => {
    let shown = '';
    const { api } = harness(async command => {
      if (command.includes('& echo $!')) return reply('123');
      return command.startsWith('kill -0') ? poll(1, invalid, 'partial transcript') : reply();
    });
    await expect(api.runLongBackend('repair', 'com.example.app', text => { shown = text; }))
      .rejects.toThrow('without returning a result');
    expect(shown).toBe('partial transcript');
  });
}

for (const [errno, transcript, expected] of [
  [0, 'SUCCESS\n', 'Repair succeeded; refresh failed'],
  [3, 'reinstallCompleted=true\n', 'Reinstall succeeded; verification failed'],
  [2, 'reinstallCompleted=true\n', 'Reinstall succeeded; verification failed'],
  [1, 'ERROR: install failed\n', 'Repair failed'],
]) {
  test(`repair outcome ${errno} shows ${expected}`, async () => {
    const { api, element } = harness(async command => {
      if (command.includes('& echo $!')) return reply('123');
      if (command.startsWith('kill -0')) return poll(1, errno, transcript);
      if (command.includes("'inspect'")) return reply('metadata unavailable', 1);
      return reply();
    });
    await api.repairSelected();
    expect(element('status').textContent).toBe(expected);
    expect(element('progressTitle').textContent).toBe(expected);
    expect(element('output').textContent).toContain(transcript.trim());
    expect(element('repairBtn').disabled).toBe(false);
  });
}

test('a cleanup that worked is not reported as failed when the refresh fails', async () => {
  const { api, element } = harness(async command => {
    if (command.includes('& echo $!')) return reply('123');
    if (command.startsWith('kill -0')) return poll(1, 0, 'SUCCESS\n');
    return reply('metadata unavailable', command.includes("'inspect'") ? 1 : 0);
  });
  await api.clearEfuseSelected();
  expect(element('status').textContent).toBe('Cleanup succeeded; refresh failed');
});

test('a repair or cleanup that is still running is not reported as failed', async () => {
  for (const [run, expected] of [['repairSelected', 'Repair still running'], ['clearEfuseSelected', 'Cleanup still running']]) {
    let time = 0;
    const { api, element } = harness(async command => {
      if (command.includes('& echo $!')) return reply('123');
      return command.startsWith('kill -0') ? poll(0, '') : reply();
    }, { now: () => (time += 60 * 1000) });
    await api[run]();
    expect(element('status').textContent).toBe(expected);
  }
});

test('an app without an installer is not attributed to Play', () => {
  const { api } = harness(async () => reply());
  expect(api.statusFor({ installerPackageName: 'null', initiatingPackageName: 'null' })[0])
    .toBe('Not Play-attributed');
});

test('lists apps with their installer and fills in names once the manager cache is ready', async () => {
  let calls = 0;
  const ksu = {
    listPackages: () => JSON.stringify(++calls < 3 ? [] : ['com.example.app']),
    getPackagesInfo: names => JSON.stringify(JSON.parse(names).map(packageName =>
      packageName === 'org.fdroid.basic' ? { packageName, appLabel: 'F-Droid' } :
        packageName === 'com.example.app' ? { packageName, appLabel: 'Ex<b>ample' } : { packageName, error: 'not found' })),
  };
  const commands = [];
  const { api, element } = harness(async command => {
    commands.push(command);
    return reply('com.example.app\tnull\nme.other.app\torg.fdroid.basic\n');
  }, { ksu });
  await api.loadApps();
  expect(commands).toEqual([`'sh' '/data/adb/modules/play_provenance_repair/playfix.sh' 'apps' '0'`]);
  expect(calls).toBe(3);
  expect(element('countOther').textContent).toBe(2);
  expect(element('results').innerHTML).toContain('>F-Droid</span>');
  expect(element('results').innerHTML).toContain('>No installer</span>');
  expect(element('results').innerHTML).toContain('>Ex&lt;b&gt;ample</span>');
  expect(element('results').innerHTML).not.toContain('<b>');
});

test('keeps package names when the manager cache stays empty', async () => {
  let time = 0;
  const ksu = { listPackages: () => '[]', getPackagesInfo: () => { throw new Error('not called'); } };
  const { api, element } = harness(async () => reply('com.example.app\tcom.android.vending\n'),
    { ksu, now: () => (time += 1000) });
  await api.loadApps();
  expect(api.apps().map(a => a.packageName)).toEqual(['com.example.app']);
  expect(element('countPlay').textContent).toBe(1);
  expect(element('loadState').textContent).toStartWith('1 apps.');
});

test('backend commands name the selected user', async () => {
  let launch = '';
  const { api } = harness(async command => {
    if (command.includes('& echo $!')) { launch = command; return reply('123'); }
    return command.startsWith('kill -0') ? poll(1, 0, 'SUCCESS\n') : reply();
  });
  api.setUser('10');
  await api.runLongBackend('repair', 'com.example.app', () => {});
  expect(launch).toContain(`'repair' 'com.example.app' '10'`);
});

test('a batch repairs every selected app, keeps going after a failure, and keeps failures selected', async () => {
  const rcs = { 'a.app': 0, 'b.app': 1, 'c.app': 2 };
  const launched = [];
  let current = '';
  const { api, element } = harness(async command => {
    if (command.includes('& echo $!')) {
      current = command.match(/'repair' '([^']+)'/)[1];
      launched.push(current);
      return reply('123');
    }
    if (command.startsWith('kill -0')) return poll(1, rcs[current], `transcript of ${current}\n`);
    return reply();
  });
  ['a.app', 'b.app', 'c.app'].forEach(p => api.picked.add(p));
  await api.repairPicked();
  expect(launched).toEqual(['a.app', 'b.app', 'c.app']);
  expect(['batchStatus0', 'batchStatus1', 'batchStatus2'].map(id => element(id).textContent))
    .toEqual(['Repaired', 'Failed', 'Check']);
  expect(element('batchOut1').textContent).toContain('transcript of b.app');
  expect(element('batchSummary').textContent).toStartWith('1 repaired, 1 need a check, 1 failed.');
  expect([...api.picked]).toEqual(['b.app', 'c.app']);
});

test('a batch stops when a repair is still running', async () => {
  const launched = [];
  let time = 0;
  const { api, element } = harness(async command => {
    if (command.includes('& echo $!')) { launched.push(command); return reply('123'); }
    if (command.startsWith('kill -0')) return poll(0, '');
    return reply();
  }, { now: () => (time += 60 * 1000) });
  ['a.app', 'b.app'].forEach(p => api.picked.add(p));
  await api.repairPicked();
  expect(launched.length).toBe(1);
  expect(element('batchStatus0').textContent).toBe('Still running');
  expect(element('batchStatus1').textContent).toBe('Skipped');
  expect(element('batchOut0').textContent).toContain('still running');
  expect(element('repairSelectedBtn').disabled).toBe(false);
});
