import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { sidecarTmpdir } from './sidecar-tmpdir.js';

// Issue #99: TRANSCODE_AUDIO_BITRATE_KBPS / TRANSCODE_AUDIO_CHANNELS reach
// ffmpeg for every format, and bad values fall back to 96 kbps mono.

const sidecarDir = fileURLToPath(new URL('../', import.meta.url));

const hasFfmpeg = spawnSync('ffmpeg', ['-version']).status === 0
  && spawnSync('ffprobe', ['-version']).status === 0;

function freePort() {
  return new Promise((resolvePort, reject) => {
    const socket = net.createServer();
    socket.once('error', reject);
    socket.listen(0, '127.0.0.1', () => {
      const { port } = socket.address();
      socket.close((error) => error ? reject(error) : resolvePort(port));
    });
  });
}

function listen(server) {
  return new Promise((resolveListen, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolveListen);
  });
}

function close(server) {
  return new Promise((resolveClose) => server.close(resolveClose));
}

async function waitForHealth(port) {
  for (let attempt = 0; attempt < 50; attempt += 1) {
    try {
      const response = await fetch(`http://127.0.0.1:${port}/health`);
      if (response.ok && await response.text() === 'ok') return;
    } catch {}
    await new Promise((resolveWait) => setTimeout(resolveWait, 100));
  }
  throw new Error('sidecar did not become ready');
}

// Starts a mock ABS serving `audio` and a sidecar with `audioEnv`, logs in,
// and hands `run` a function that transcodes one 8 s span and ffprobes it.
async function withSidecar(audio, audioEnv, run) {
  const work = mkdtempSync(join(tmpdir(), 'watchshelf-quality-test-'));
  const jwt = [
    Buffer.from('{}').toString('base64url'),
    Buffer.from(JSON.stringify({ exp: Math.floor(Date.now() / 1000) + 3600 })).toString('base64url'),
    'sig',
  ].join('.');
  const absServer = http.createServer((req, res) => {
    if (req.method === 'POST' && req.url === '/login') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ user: { accessToken: jwt, username: 'test' } }));
      return;
    }
    if (req.method === 'GET' && req.url === '/api/items/book/file/1/download') {
      res.writeHead(200, { 'Content-Type': 'audio/wav', 'Content-Length': audio.length });
      res.end(audio);
      return;
    }
    res.writeHead(404).end();
  });
  await listen(absServer);
  const sidecarPort = await freePort();
  const sideTmp = sidecarTmpdir();
  const env = { ...process.env, ABS_URL: `http://127.0.0.1:${absServer.address().port}`,
    BIND: '127.0.0.1', PORT: String(sidecarPort), BASE_PATH: '', TMPDIR: sideTmp };
  delete env.TRANSCODE_AUDIO_BITRATE_KBPS;
  delete env.TRANSCODE_AUDIO_CHANNELS;
  Object.assign(env, audioEnv);
  const sidecar = spawn('node', [join(sidecarDir, 'server.js')], {
    cwd: sidecarDir, env, stdio: ['ignore', 'pipe', 'pipe'],
  });
  let logs = '';
  sidecar.stdout.on('data', (chunk) => { logs += chunk; });
  sidecar.stderr.on('data', (chunk) => { logs += chunk; });
  try {
    await waitForHealth(sidecarPort);
    const login = await fetch(`http://127.0.0.1:${sidecarPort}/login`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: 'test', password: 'test' }),
    });
    assert.equal(login.status, 200);
    const sessionId = (await login.json()).user.token;
    let n = 0;
    const probe = async (fmt) => {
      const res = await fetch(`http://127.0.0.1:${sidecarPort}/transcode?item=book&file=1&fmt=${fmt}&start=1&end=9&token=${sessionId}`);
      assert.equal(res.status, 200, `${fmt} transcode`);
      const output = join(work, `out${n += 1}.${fmt === 'mp3' ? 'mp3' : 'm4a'}`);
      writeFileSync(output, Buffer.from(await res.arrayBuffer()));
      const p = spawnSync('ffprobe', ['-v', 'error', '-select_streams', 'a:0',
        '-show_entries', 'stream=channels,bit_rate:format=bit_rate', '-of', 'json', output]);
      assert.equal(p.status, 0, p.stderr.toString());
      const info = JSON.parse(p.stdout.toString());
      // ADTS has no stream bit_rate; fall back to the format-level estimate.
      const kbps = Number(info.streams[0].bit_rate || info.format.bit_rate) / 1000;
      return { channels: info.streams[0].channels, kbps };
    };
    await run(probe, () => logs);
  } finally {
    sidecar.kill('SIGTERM');
    await close(absServer);
    rmSync(work, { recursive: true, force: true });
    rmSync(sideTmp, { recursive: true, force: true });
  }
}

function makeNoise() {
  // Stereo noise keeps the encoders near their target bitrate (a pure tone
  // would undershoot and make the bitrate check meaningless).
  const work = mkdtempSync(join(tmpdir(), 'watchshelf-quality-src-'));
  const input = join(work, 'input.wav');
  const generated = spawnSync('ffmpeg', [
    '-hide_banner', '-loglevel', 'error', '-f', 'lavfi',
    '-i', 'anoisesrc=duration=10:color=pink:amplitude=0.5', '-ac', '2', '-ar', '44100', input,
  ]);
  assert.equal(generated.status, 0, generated.stderr.toString());
  const audio = readFileSync(input);
  rmSync(work, { recursive: true, force: true });
  return audio;
}

const near = (kbps, target) => Math.abs(kbps - target) / target < 0.25;

test('defaults stay 96 kbps mono in every format', { skip: !hasFfmpeg }, async () => {
  await withSidecar(makeNoise(), {}, async (probe, logs) => {
    for (const fmt of ['m4a3', 'm4a', 'mp3']) {
      const { channels, kbps } = await probe(fmt);
      assert.equal(channels, 1, `${fmt} channels`);
      assert.ok(near(kbps, 96), `${fmt} expected ~96 kbps, got ${kbps}`);
    }
    assert.match(logs(), /audio 96 kbps, 1 channel\)/);
  });
});

test('configured bitrate and stereo reach every format', { skip: !hasFfmpeg }, async () => {
  await withSidecar(makeNoise(), { TRANSCODE_AUDIO_BITRATE_KBPS: '192', TRANSCODE_AUDIO_CHANNELS: '2' },
    async (probe, logs) => {
      for (const fmt of ['m4a3', 'm4a', 'mp3']) {
        const { channels, kbps } = await probe(fmt);
        assert.equal(channels, 2, `${fmt} channels`);
        assert.ok(near(kbps, 192), `${fmt} expected ~192 kbps, got ${kbps}`);
      }
      assert.match(logs(), /audio 192 kbps, 2 channels\)/);
    });
});

test('out-of-range or non-integer values warn and fall back to 96 kbps mono', { skip: !hasFfmpeg }, async () => {
  for (const env of [
    { TRANSCODE_AUDIO_BITRATE_KBPS: '999', TRANSCODE_AUDIO_CHANNELS: '6' },
    { TRANSCODE_AUDIO_BITRATE_KBPS: '128.5', TRANSCODE_AUDIO_CHANNELS: 'stereo' },
    { TRANSCODE_AUDIO_BITRATE_KBPS: '31', TRANSCODE_AUDIO_CHANNELS: '0' },
  ]) {
    await withSidecar(makeNoise(), env, async (probe, logs) => {
      const { channels, kbps } = await probe('m4a3');
      assert.equal(channels, 1, JSON.stringify(env));
      assert.ok(near(kbps, 96), `${JSON.stringify(env)} expected ~96 kbps, got ${kbps}`);
      assert.match(logs(), /TRANSCODE_AUDIO_BITRATE_KBPS must be an integer from 32 to 320; using 96/);
      assert.match(logs(), /TRANSCODE_AUDIO_CHANNELS must be an integer from 1 to 2; using 1/);
    });
  }
});
