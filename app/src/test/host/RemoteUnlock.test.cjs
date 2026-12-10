const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');
const ts = require(process.argv[2] || 'typescript');

const compiled = ts.transpileModule(fs.readFileSync('app/src/main/ets/helper/RemoteUnlockHelper.ets', 'utf8'), {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
}).outputText;
const mocks = {
  './Logger': { LoggerClientStream: { info() {}, warn() {} } },
  './ServerManager': {
    ServerManager: { buildRemoteLockStateCommand: () => 'probe', getRemoteLockStatePath: () => '/test/probe' }
  }
};
const helperExports = {};
new Function('require', 'exports', 'setTimeout', compiled)(name => {
  assert.ok(mocks[name], 'Unexpected import: ' + name);
  return mocks[name];
}, helperExports, callback => queueMicrotask(callback));

const { RemoteUnlockHelper, RemoteLockState, REMOTE_UNLOCK_CANCELLED_ERROR } = helperExports;
const probeData = new ArrayBuffer(4);

const compiledNativeStream = ts.transpileModule(
  fs.readFileSync('app/src/main/ets/client/tools/NativeStreamClient.ets', 'utf8'),
  { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 } }
).outputText;
const streamMocks = {
  './ClientStream': { ClientStream: class { close() {} } },
  './ControlPacket': {},
  'libscrcpy_native.so': { async nativeStopStreamsAsync() {} },
  '../../helper/ServerManager': {},
  '../../helper/Logger': { LoggerClientStream: { info() {}, error() {} } }
};
const streamExports = {};
new Function('require', 'exports', compiledNativeStream)(name => {
  assert.ok(streamMocks[name], 'Unexpected import: ' + name);
  return streamMocks[name];
}, streamExports);
const { NativeStreamClient } = streamExports;

test('ADB readiness is reported before the video tunnel is ready', async () => {
  const events = [];
  const client = new NativeStreamClient({}, {}, {
    onAdbReady: () => {
      assert.equal(client.isSessionActive(), true);
      events.push('ADB ready');
    },
    onFirstFrame: () => events.push('first frame')
  });
  client.clientStream.prepareServerForNative = async () => 1;
  let connectTunnel;
  const tunnel = new Promise(resolve => { connectTunnel = resolve; });
  client.tryStartReverse = () => {
    events.push('tunnel starting');
    return tunnel;
  };
  const starting = client.start(probeData, probeData, 'surface');
  await Promise.resolve();
  assert.deepEqual(events, ['ADB ready', 'tunnel starting']);
  connectTunnel(true);
  await starting;
  assert.deepEqual(events, ['ADB ready', 'tunnel starting']);
});

test('an ADB connection cancelled during preparation does not start lock detection', async () => {
  const client = new NativeStreamClient({}, {}, {
    onAdbReady: () => assert.fail('Cancelled connection reported ADB readiness')
  });
  let finishPreparing;
  client.clientStream.prepareServerForNative = () => new Promise(resolve => { finishPreparing = resolve; });
  const starting = client.start(probeData, probeData, 'surface');
  client.stop();
  finishPreparing(1);
  await assert.rejects(starting, { message: 'Session stopped' });
});

function fakeClient(lockedStates, focusedWindow = 'com.android.systemui/.keyguard.KeyguardViewMediator',
  initiallyInteractive = true, credentialExitCode = 0) {
  const calls = [];
  let interactive = initiallyInteractive;
  function result(stdout = '') {
    return { stdout, stderr: '', exitCode: 0, exitCodeReliable: true };
  }
  return {
    calls,
    getAdbId: () => 1,
    async uploadRemoteLockStateProbe(data) {
      assert.equal(data, probeData);
      calls.push('upload');
    },
    async execShell(command) {
      if (command === 'probe') {
        calls.push('probe');
        const locked = lockedStates.shift();
        assert.notEqual(locked, undefined, 'Unexpected extra probe');
        const flag = Number(locked);
        return result('SCRCPY_HMOS_LOCK_STATE_V1 interactive=' + Number(interactive) + ' deviceLocked=' + flag +
          ' keyguardShowing=' + flag + ' sdk=30');
      }
      if (command === 'input keyevent KEYCODE_WAKEUP') {
        calls.push('wake');
        interactive = true;
        return result();
      }
      if (command === 'input keyevent KEYCODE_BACK') {
        calls.push('back');
        return result();
      }
      if (command === 'wm size') return result('Physical size: 720x1600');
      if (command === 'dumpsys input') return result('SurfaceOrientation: 0');
      if (command === 'dumpsys window') {
        calls.push('focus');
        return result('mCurrentFocus=Window{42 u0 ' + focusedWindow + '}');
      }
      if (command.startsWith('input swipe ')) {
        calls.push('swipe');
        return result();
      }
      assert.equal(command, 'rm -f /test/probe');
      calls.push('cleanup');
      return result();
    },
    async execShellSensitive(command) {
      assert.match(command, /^input text '/);
      calls.push('sensitive input');
      return { ...result(), exitCode: credentialExitCode };
    }
  };
}

test('lock detection without a password makes no input calls', async () => {
  for (const locked of [true, false]) {
    const client = fakeClient([locked]);
    const state = await RemoteUnlockHelper.detectLockState(client, probeData);
    assert.equal(state, locked ? RemoteLockState.LOCKED : RemoteLockState.UNLOCKED);
    assert.deepEqual(client.calls, ['upload', 'probe', 'cleanup']);
  }
});

test('a disconnect while uploading the probe cancels detection before sampling', async () => {
  const client = fakeClient([]);
  let active = true;
  await assert.rejects(RemoteUnlockHelper.detectLockState(client, probeData, () => {
    if (client.calls.includes('upload')) active = false;
    return active;
  }), { message: REMOTE_UNLOCK_CANCELLED_ERROR });
  assert.deepEqual(client.calls, ['upload', 'cleanup']);
});

test('manual input rechecks current lock state and sends at most one credential', async () => {
  const client = fakeClient([true, true, false]);
  const result = await RemoteUnlockHelper.tryUnlock(client, 'dummy-value', { probeData });
  assert.equal(result.success, true);
  assert.deepEqual(client.calls, ['upload', 'probe', 'swipe', 'probe', 'focus', 'sensitive input', 'probe', 'cleanup']);
});

test('manual unlock wakes and swipes an asleep device before sending input', async () => {
  const client = fakeClient([true, true, false], undefined, false);
  const result = await RemoteUnlockHelper.tryUnlock(client, 'dummy-value', { probeData });
  assert.equal(result.success, true);
  assert.deepEqual(client.calls,
    ['upload', 'probe', 'wake', 'swipe', 'probe', 'focus', 'sensitive input', 'probe', 'cleanup']);
});

test('manual retry closes and reopens the PIN screen to restore focus', async () => {
  const client = fakeClient([true, true, true, false]);
  const result = await RemoteUnlockHelper.tryUnlock(client, 'dummy-value', { probeData, reopenPasswordScreen: true });
  assert.equal(result.success, true);
  assert.deepEqual(client.calls,
    ['upload', 'probe', 'focus', 'back', 'probe', 'swipe', 'probe', 'focus', 'sensitive input', 'probe', 'cleanup']);
});

test('manual retry leaves other windows alone and stops if the device unlocks after Back', async () => {
  const appFocusedClient = fakeClient([true], 'com.example.app/.MainActivity');
  const rejected = await RemoteUnlockHelper.tryUnlock(appFocusedClient, 'dummy-value',
    { probeData, reopenPasswordScreen: true });
  assert.equal(rejected.credentialSubmitted, false);
  assert.deepEqual(appFocusedClient.calls, ['upload', 'probe', 'focus', 'cleanup']);

  const unlockedClient = fakeClient([true, false]);
  const unlocked = await RemoteUnlockHelper.tryUnlock(unlockedClient, 'dummy-value',
    { probeData, reopenPasswordScreen: true });
  assert.equal(unlocked.success, true);
  assert.equal(unlocked.credentialSubmitted, false);
  assert.deepEqual(unlockedClient.calls, ['upload', 'probe', 'focus', 'back', 'probe', 'cleanup']);
});

test('a retry wakes and swipes again if the screen went to sleep', async () => {
  const client = fakeClient([true, true, false], undefined, false);
  const result = await RemoteUnlockHelper.tryUnlock(client, 'dummy-value', { probeData, reopenPasswordScreen: true });
  assert.equal(result.success, true);
  assert.deepEqual(client.calls,
    ['upload', 'probe', 'wake', 'swipe', 'probe', 'focus', 'sensitive input', 'probe', 'cleanup']);
});

test('a failed input command never sends Enter', async () => {
  const client = fakeClient([true, true], undefined, true, 1);
  const result = await RemoteUnlockHelper.tryUnlock(client, 'dummy-value', { probeData });
  assert.equal(result.success, false);
  assert.equal(result.credentialSubmitted, true);
  assert.deepEqual(client.calls, ['upload', 'probe', 'swipe', 'probe', 'focus', 'sensitive input', 'cleanup']);
});

test('manual input is skipped if the device unlocked or focus switched to an app', async () => {
  const unlockedClient = fakeClient([false]);
  const result = await RemoteUnlockHelper.tryUnlock(unlockedClient, 'dummy-value', { probeData });
  assert.equal(result.success, true);
  assert.deepEqual(unlockedClient.calls, ['upload', 'probe', 'cleanup']);

  const appFocusedClient = fakeClient([true, true], 'com.example.app/.MainActivity');
  const rejected = await RemoteUnlockHelper.tryUnlock(appFocusedClient, 'dummy-value', { probeData });
  assert.equal(rejected.credentialSubmitted, false);
  assert.deepEqual(appFocusedClient.calls, ['upload', 'probe', 'swipe', 'probe', 'focus', 'cleanup']);
});
