// Chunks must not carry the source's chapter list. ffmpeg copies chapters to
// the output by default, so a chunk cut from a chaptered book (most .m4b files)
// used to ship empty chapter markers plus a reference to a chapter track that
// is not in the file ("Referenced QT chapter track not found"), while a chunk
// from an unchaptered book did not. The watch needs neither.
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

test('chunks cut from a chaptered book carry no chapter markers', { skip: !hasFfmpeg }, async () => {
  const work = mkdtempSync(join(tmpdir(), 'watchshelf-chapters-test-'));
  // A 30s book with two chapters, the first boundary inside the requested range.
  const meta = join(work, 'meta.txt');
  writeFileSync(meta, ';FFMETADATA1\ntitle=Book\n'
    + '[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=10000\ntitle=Chapter 1\n'
    + '[CHAPTER]\nTIMEBASE=1/1000\nSTART=10000\nEND=30000\ntitle=Chapter 2\n');
  const source = join(work, 'src.m4b');
  const generated = spawnSync('ffmpeg', ['-hide_banner', '-loglevel', 'error',
    '-f', 'lavfi', '-i', 'sine=frequency=440:duration=30', '-i', meta,
    '-map_metadata', '1', '-map_chapters', '1', '-c:a', 'aac', '-movflags', '+faststart', '-f', 'ipod', source]);
  assert.equal(generated.status, 0, generated.stderr.toString());
  const probe = (path) => {
    const r = spawnSync('ffprobe', ['-v', 'warning', '-show_chapters', '-of', 'json', path]);
    assert.equal(r.status, 0, r.stderr.toString());
    return { chapters: JSON.parse(r.stdout.toString()).chapters, warnings: r.stderr.toString() };
  };
  // Guard the fixture: without chapters in the source the test proves nothing.
  assert.equal(probe(source).chapters.length, 2, 'fixture must be chaptered');
  const audio = readFileSync(source);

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
    if (req.method === 'GET' && req.url === '/api/items/book/file/1/download') {
      const from = Number(/bytes=(\d+)-/.exec(req.headers.range || '')?.[1] || 0);
      const body = audio.subarray(from);
      res.writeHead(from ? 206 : 200, { 'Content-Type': 'audio/mp4', 'Content-Length': body.length,
        ...(from ? { 'Content-Range': `bytes ${from}-${audio.length - 1}/${audio.length}` } : {}) });
      res.end(body);
      return;
    }
    res.writeHead(404).end();
  });
  await new Promise((resolveListen, reject) => {
    abs.once('error', reject);
    abs.listen(0, '127.0.0.1', resolveListen);
  });
  const port = await freePort();
  const sideTmp = sidecarTmpdir();
  const sidecar = spawn('node', [join(sidecarDir, 'server.js')], {
    cwd: sidecarDir,
    env: { ...process.env, ABS_URL: `http://127.0.0.1:${abs.address().port}`,
      BIND: '127.0.0.1', PORT: String(port), BASE_PATH: '', TMPDIR: sideTmp },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  const base = `http://127.0.0.1:${port}`;
  try {
    for (let attempt = 0; attempt < 50; attempt += 1) {
      try { if ((await fetch(`${base}/health`)).ok) { break; } } catch {}
      await new Promise((resolveWait) => setTimeout(resolveWait, 100));
      if (attempt === 49) { throw new Error('sidecar did not become ready'); }
    }
    const login = await fetch(`${base}/login`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ username: 'test', password: 'test' }),
    });
    assert.equal(login.status, 200);
    const sessionId = (await login.json()).user.token;

    // The two MP4 chunk formats; ADTS and tagless MP3 cannot hold chapters.
    for (const fmt of ['m4a3', 'm4a2']) {
      const r = await fetch(`${base}/transcode?item=book&file=1&fmt=${fmt}&start=2&end=14&speed=100&token=${sessionId}`);
      assert.equal(r.status, 200, `fmt=${fmt}`);
      const chunk = join(work, `chunk-${fmt}.m4a`);
      writeFileSync(chunk, Buffer.from(await r.arrayBuffer()));
      const { chapters, warnings } = probe(chunk);
      assert.deepEqual(chapters, [], `fmt=${fmt} chunk must carry no chapters`);
      assert.doesNotMatch(warnings, /chapter/i, `fmt=${fmt} chunk must not reference a chapter track`);
    }
  } finally {
    sidecar.kill('SIGTERM');
    await new Promise((resolveClose) => abs.close(resolveClose));
    rmSync(work, { recursive: true, force: true });
    rmSync(sideTmp, { recursive: true, force: true });
  }
});
