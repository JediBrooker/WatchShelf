// /transcode must reject any fmt it does not serve. The check used to be a
// plain object lookup, so names inherited from Object.prototype (constructor,
// __proto__) passed validation and went on to ffmpeg and the Content-Type header.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import http from 'node:http';
import net from 'node:net';
import { rmSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { sidecarTmpdir } from './sidecar-tmpdir.js';

const sidecarDir = fileURLToPath(new URL('../', import.meta.url));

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

test('rejects fmt values that are only Object.prototype names', async () => {
  const jwt = [
    Buffer.from('{}').toString('base64url'),
    Buffer.from(JSON.stringify({ exp: Math.floor(Date.now() / 1000) + 3600 })).toString('base64url'),
    'sig',
  ].join('.');
  // The mock ABS only needs to log the watch in: a rejected fmt must never
  // reach the point of fetching audio.
  let audioRequests = 0;
  const abs = http.createServer((req, res) => {
    if (req.method === 'POST' && req.url === '/login') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ user: { accessToken: jwt, username: 'test' } }));
      return;
    }
    if (req.url.includes('/download')) { audioRequests += 1; }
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

    // fmt is lowercased by the sidecar, so the mixed-case form is the same request.
    for (const fmt of ['constructor', '__proto__', 'Constructor']) {
      const r = await fetch(`${base}/transcode?item=book&file=1&fmt=${fmt}&start=2&end=6&speed=100&token=${sessionId}`);
      assert.equal(r.status, 400, `fmt=${fmt}`);
      assert.equal(await r.text(), 'bad params', `fmt=${fmt}`);
    }
    assert.equal(audioRequests, 0, 'a rejected fmt must not fetch audio from ABS');
  } finally {
    sidecar.kill('SIGTERM');
    await new Promise((resolveClose) => abs.close(resolveClose));
    rmSync(sideTmp, { recursive: true, force: true });
  }
});
