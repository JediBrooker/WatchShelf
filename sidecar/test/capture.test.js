// TRANSCODE_CAPTURE_DIR: when set, every payload the sidecar hands the watch (transcode
// chunks, covers) must be copied byte-for-byte into the directory, named after
// the request. With no such file, the reviewer would have no answer to "what
// exactly did the watch receive?".
import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import http from 'node:http';
import net from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { sidecarTmpdir } from './sidecar-tmpdir.js';

const sidecarDir = fileURLToPath(new URL('../', import.meta.url));

const hasFfmpeg = spawnSync('ffmpeg', ['-version']).status === 0;

test('TRANSCODE_CAPTURE_DIR copies transcode chunks and covers byte-for-byte', { skip: !hasFfmpeg }, async () => {
  const work = mkdtempSync(join(tmpdir(), 'watchshelf-capture-test-'));
  const captureDir = mkdtempSync(join(tmpdir(), 'watchshelf-capture-out-'));
  const gen = (name, args) => {
    const out = join(work, name);
    const r = spawnSync('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-f', 'lavfi', ...args, out]);
    assert.equal(r.status, 0, r.stderr.toString());
    return out;
  };
  const audio = readFileSync(gen('src.m4a', ['-i', 'sine=frequency=440:duration=12', '-c:a', 'aac', '-ar', '44100']));
  const cover = readFileSync(gen('cover.jpg', ['-i', 'color=c=red:s=16x16', '-frames:v', '1', '-q:v', '6']));

  // A mock ABS serving login, the audio file, the cover image and item detail
  // (for the codec hint that makes m4a3@100 a passthrough chunk).
  const jwt = [
    Buffer.from('{}').toString('base64url'),
    Buffer.from(JSON.stringify({ exp: Math.floor(Date.now() / 1000) + 3600 })).toString('base64url'),
    'sig',
  ].join('.');
  const abs = http.createServer((req, res) => {
    if (req.method === 'POST' && req.url === '/login') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ user: { accessToken: jwt, username: 'test' } }));
      return;
    }
    if (req.method === 'GET' && req.url.startsWith('/api/items/book/file/1/download')) {
      const from = Number(/bytes=(\d+)-/.exec(req.headers.range || '')?.[1] || 0);
      const body = audio.subarray(from);
      res.writeHead(from ? 206 : 200, { 'Content-Type': 'audio/mp4', 'Content-Length': body.length,
        ...(from ? { 'Content-Range': `bytes ${from}-${audio.length - 1}/${audio.length}` } : {}) });
      res.end(body);
      return;
    }
    if (req.method === 'GET' && req.url === '/api/items/book/cover?format=jpeg') {
      res.writeHead(200, { 'Content-Type': 'image/jpeg', 'Content-Length': cover.length });
      res.end(cover);
      return;
    }
    if (req.method === 'GET' && req.url === '/api/items/book?expanded=1&include=progress') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ id: 'book', mediaType: 'book', userMediaProgress: null,
        media: { metadata: { title: 'Book', authorName: 'A' },
          audioFiles: [{ ino: '1', duration: 10, codec: 'aac', bitRate: 128 }] } }));
      return;
    }
    res.writeHead(404).end();
  });
  await new Promise((resolveListen, reject) => {
    abs.once('error', reject);
    abs.listen(0, '127.0.0.1', resolveListen);
  });

  const socket = new net.Server();
  const sidePort = await new Promise((resolvePort, reject) => {
    socket.once('error', reject);
    socket.listen(0, '127.0.0.1', () => resolvePort(socket.address().port));
  });
  socket.close();
  const sideTmp = sidecarTmpdir();
  const sidecar = spawn('node', [join(sidecarDir, 'server.js')], {
    cwd: sidecarDir,
    env: { ...process.env, ABS_URL: `http://127.0.0.1:${abs.address().port}`,
      BIND: '127.0.0.1', PORT: String(sidePort), BASE_PATH: '', TMPDIR: sideTmp,
      TRANSCODE_CAPTURE_DIR: captureDir },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const sideLog = [];
  sidecar.stdout.on('data', (c) => sideLog.push(c));
  sidecar.stderr.on('data', (c) => sideLog.push(c));
  const base = `http://127.0.0.1:${sidePort}`;
  const finish = () => Buffer.concat(sideLog).toString();
  const cleanup = async () => {
    sidecar.kill('SIGTERM');
    await new Promise((r) => abs.close(r));
    rmSync(work, { recursive: true, force: true });
    rmSync(captureDir, { recursive: true, force: true });
    rmSync(sideTmp, { recursive: true, force: true });
  };
  try {
    for (let attempt = 0; attempt < 50; attempt += 1) {
      try { if ((await fetch(`${base}/health`)).ok) { break; } } catch {}
      await new Promise((resolveWait) => setTimeout(resolveWait, 100));
      if (attempt === 49) { throw new Error('sidecar did not become ready'); }
    }
    const sessionId = (await (await fetch(`${base}/login`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: 'test', password: 'test' }),
    })).json()).user.token;
    // The capture write is fire-and-forget, so poll for its file.
    const captured = async (name) => {
      for (let i = 0; i < 50; ++i) {
        try { return readFileSync(join(captureDir, name)); } catch {}
        await new Promise((resolveWait) => setTimeout(resolveWait, 50));
      }
      return null;
    };

    // /files before the sync, like the watch.
    assert.equal((await fetch(`${base}/files?item=book&token=${sessionId}`)).status, 200);
    const chunk = await fetch(`${base}/transcode?item=book&file=1&fmt=m4a3&start=2&end=6&speed=100&token=${sessionId}`);
    assert.equal(chunk.status, 200);
    const chunkBody = Buffer.from(await chunk.arrayBuffer());
    const legacy = await fetch(`${base}/transcode?item=book&file=1&fmt=mp3&start=2&end=6&speed=100&token=${sessionId}`);
    assert.equal(legacy.status, 200);
    const legacyBody = Buffer.from(await legacy.arrayBuffer());
    const coverR = await fetch(`${base}/cover?item=book&w=96&token=${sessionId}`);
    assert.equal(coverR.status, 200);
    const coverBody = Buffer.from(await coverR.arrayBuffer());

    assert.deepEqual(await captured('book_1_2-6_100_m4a3.m4a'), chunkBody);
    assert.deepEqual(await captured('book_1_2-6_100_mp3.mp3'), legacyBody);
    assert.deepEqual(await captured('cover_book_96.jpg'), coverBody);
    const extra = readdirSync(captureDir).filter((n) =>
      !['book_1_2-6_100_m4a3.m4a', 'book_1_2-6_100_mp3.mp3', 'cover_book_96.jpg'].includes(n));
    assert.deepEqual(extra, [], 'exactly one capture per delivered payload');
  } catch (e) {
    console.error('--- captureDir ---\n' + readdirSync(captureDir).join('\n') + '\n--- sidecar log ---\n' + finish());
    throw e;
  } finally {
    await cleanup();
  }
});
