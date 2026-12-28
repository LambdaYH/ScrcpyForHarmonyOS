const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');
const ts = require(process.argv[2] || 'typescript');

function load(path, mocks) {
  const code = ts.transpileModule(fs.readFileSync('app/src/main/ets/' + path + '.ets', 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }
  }).outputText;
  const exports = {};
  new Function('require', 'exports', code)(name => {
    assert.ok(name in mocks, 'Unexpected import: ' + name);
    return mocks[name];
  }, exports);
  return exports;
}

const arkUtil = {
  TextEncoder: { create: () => ({ encodeInto: text => {
    if (!text.length) return undefined;
    // Exercise a nonzero offset and ensure the shell never receives adjacent bytes.
    const bytes = Buffer.from(text);
    const storage = new Uint8Array(bytes.length + 8).fill(0xff);
    storage.set(bytes, 4);
    return storage.subarray(4, 4 + bytes.length);
  } }) },
  TextDecoder: { create: () => ({ decodeToString: data => Buffer.from(data).toString() }) }
};
const { ControlPacket: packet } = load('client/tools/ControlPacket', { '@kit.ArkTS': { util: arkUtil } });
const { Device } = load('entity/Device', {});
const { ServerManager } = load('helper/ServerManager', { './Logger': {} });

test('saved capture orientation reaches the server after reloading device preferences', async () => {
  const store = new Map([['devices', JSON.stringify([{ uuid: 'legacy', type: 0 }])]]);
  const preferences = {
    get: async (key, fallback) => store.get(key) ?? fallback,
    put: async (key, value) => store.set(key, value),
    flush: async () => {}
  };
  async function reload() {
    const { PreferencesHelper } = load('helper/PreferencesHelper', {
      '@ohos.data.preferences': { default: { getPreferences: async () => preferences } },
      '../entity/Device': { Device },
      './Logger': {}
    });
    const helper = PreferencesHelper.getInstance();
    await helper.init({});
    return helper;
  }

  const original = await reload();
  assert.equal(original.getByUUID('legacy').captureOrientation, -1);
  const angles = [-1, 0, 90, 180, 270];
  for (const angle of angles) {
    const device = new Device(String(angle), 0);
    device.captureOrientation = angle;
    await original.insert(device);
  }
  const restored = await reload();
  for (const angle of angles) {
    const device = restored.getByUUID(String(angle));
    assert.equal(device.captureOrientation, angle);
    const args = ServerManager.buildServerArgs(device).split(' ');
    assert.deepEqual(args.filter(arg => arg.startsWith('capture_orientation=')),
      angle === -1 ? [] : ['capture_orientation=' + angle]);
  }
});

test('forward and reverse retain required 5.2 framing and channel layout', () => {
  const device = new Device('', 0);
  device.extraParams = ['video', 'audio', 'control', 'send-device-meta', 'send_dummy_byte',
    'send_stream_meta', 'send_frame_meta'].map(key => ({ key, value: 'false' }));
  device.extraParams.push({ key: 'raw-stream', value: 'true' }, { key: 'tunnel-forward', value: 'true' },
    { key: 'video-encoder', value: 'sample' });
  for (const codec of ['h264', 'h265', 'av1', 'vp8', 'vp9']) {
    device.videoCodec = codec;
    for (const forward of [false, true]) {
      const args = ServerManager.buildServerArgs(device, forward).split(' ');
      assert.ok(args.includes('video_codec=' + codec));
      assert.ok(args.includes('video_encoder=sample'));
      assert.ok(args.includes('control=true'));
      assert.ok(!args.some(s => /^(video=|audio=|control=false|send_|raw_stream=)/.test(s)));
      assert.equal(args.filter(s => s === 'tunnel_forward=true').length, Number(forward));
    }
  }
  device.isAudio = false;
  assert.ok(ServerManager.buildServerArgs(device).includes('audio=false'));
  assert.equal(ServerManager.getVersion(), '5.2');
  assert.ok(fs.existsSync('app/src/main/resources/rawfile/scrcpy-server-v' + ServerManager.getVersion()));
});

test('key, touch and scroll fields match the big-endian server reader', () => {
  assert.equal(Buffer.from(packet.createInjectKeycode(1, 4, 2, 16)).toString('hex'),
    '0001000000040000000200000010');
  assert.equal(Buffer.from(packet.createInjectTouchEvent(2, -1n, 1, 2, 720, 1600, 0.75, 4, 8)).toString('hex'),
    '0202ffffffffffffffff000000010000000202d00640c0000000000400000008');
  assert.equal(Buffer.from(packet.createInjectScrollEvent(1, 2, 720, 1600, -16, 32)).toString('hex'),
    '03000000010000000202d0064080007fff00000000');
});

test('UTF-8 lengths exclude pooled buffer bytes and truncate at code point boundaries', () => {
  assert.equal(Buffer.from(packet.createInjectText('')).toString('hex'), '0100000000');
  assert.equal(packet.createSetClipboard('', 0n, false).byteLength, 14);
  assert.equal(Buffer.from(packet.createInjectText('中')).toString('hex'), '0100000003e4b8ad');
  const text = Buffer.from(packet.createInjectText('x'.repeat(299) + '中'));
  assert.equal(text.readUInt32BE(1), 299);
  assert.equal(text.length, 304);
  const clip = Buffer.from(packet.createSetClipboard('你好', 8n, true));
  assert.equal(clip.toString('hex'), '0900000000000000080100000006e4bda0e5a5bd');
  const long = Buffer.from(packet.createSetClipboard('x'.repeat(262129) + '中'));
  assert.equal(long.readUInt32BE(10), 262129);
  assert.equal(long.length, 262143);
});

test('UHID lengths and offsets remain aligned', () => {
  const bytes = Uint8Array.of(8, 9);
  assert.equal(Buffer.from(packet.createUhidCreate(1, 2, 3, '中', bytes)).toString('hex'),
    '0c00010002000303e4b8ad00020809');
  assert.equal(Buffer.from(packet.createUhidInput(1, bytes)).toString('hex'), '0d000100020809');
  assert.equal(Buffer.from(packet.createUhidDestroy(1)).toString('hex'), '0e0001');
  assert.throws(() => packet.createUhidInput(1, new Uint8Array(65536)), RangeError);
});

test('server launch writes exactly one UTF-8 command and filters split shell echoes', async () => {
  const logs = [];
  const log = line => logs.push(line);
  const chunks = ['prompt $ CLASSPATH=/data/', 'local/tmp/app\r\n[server] INFO: device\n[ser',
    'ver] WARN: test\r\n[server] ERROR: failed'];
  const { ClientStream } = load('client/tools/ClientStream', {
    '../../helper/Logger': { LoggerClientStream: { info: log, debug: log, warn: log, error: log } },
    '../../helper/ServerManager': { ServerManager },
    '../../helper/AdbKeyManager': {},
    '@ohos.file.fs': {},
    '@kit.ArkTS': { util: arkUtil },
    'libscrcpy_native.so': {
      adbGetShell: async () => 2,
      adbStreamWrite: async (adbId, streamId, data) => {
        assert.equal(adbId, 1);
        assert.equal(streamId, 2);
        writes.push(Buffer.from(data).toString('utf8'));
      },
      adbIsStreamClosed: () => !chunks.length,
      adbStreamRead: () => Uint8Array.from(Buffer.from(chunks.shift())).buffer
    }
  });
  const writes = [];
  const client = new ClientStream(new Device('', 0));
  client.adbId = 1;
  await client.startServer('scid=12345678 video_codec=h265');
  assert.deepEqual(writes, ['CLASSPATH=/data/local/tmp/scrcpy-server-5.2 app_process / ' +
    'com.genymobile.scrcpy.Server 5.2 scid=12345678 video_codec=h265 2>&1\n']);
  assert.deepEqual(logs, ['[server] WARN: test', '[server] ERROR: failed']);
});
