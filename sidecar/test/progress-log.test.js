// One log line per /files and /progress request: issue #125 could not be
// diagnosed from the sidecar, because these requests left no trace in its log.
// Drives the real server against a mock Audiobookshelf.

import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { rmSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';
import { sidecarTmpdir } from './sidecar-tmpdir.js';

const SERVER = join(dirname(fileURLToPath(import.meta.url)), '..', 'server.js');
const TOKEN = 'secret-api-key';
const listen = (srv) => new Promise((r) => srv.listen(0, '127.0.0.1', () => r(srv.address().port)));

let abs, side, sideTmp, base, output = '';

before(async () => {
  abs = http.createServer((req, res) => {
    const send = (o) => res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify(o));
    const p = new URL(req.url, 'http://x').pathname;
    const item = { media: { metadata: { title: 'T' }, audioFiles: [{ ino: '1', duration: 60 }] } };
    if (p === '/api/items/book') {
      return send({ ...item, userMediaProgress: { currentTime: 38806.5, duration: 49500, lastUpdate: 1700000000999, isFinished: false } });
    }
    if (p === '/api/items/new') { return send(item); }
    if (p === '/api/me/progress/book') { return send({}); }
    res.writeHead(500).end();
  });
  const absPort = await listen(abs);
  const probe = http.createServer();
  const port = await listen(probe);
  await new Promise((r) => probe.close(r));
  base = `http://127.0.0.1:${port}`;
  sideTmp = sidecarTmpdir();
  side = spawn(process.execPath, [SERVER], {
    env: { ...process.env, ABS_URL: `http://127.0.0.1:${absPort}`, PORT: String(port), BIND: '127.0.0.1',
      BASE_PATH: '', SESSIONS_FILE: '', TMPDIR: sideTmp },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  side.stdout.on('data', (c) => { output += c; });
  side.stderr.on('data', (c) => { output += c; });
  await until(() => output.includes('WatchShelf sidecar'));
});

after(async () => {
  const stopped = new Promise((r) => side.once('exit', r));
  side.kill();
  await stopped;
  abs.close();
  rmSync(sideTmp, { recursive: true, force: true });
});

async function until(check) {
  for (let i = 0; i < 200 && !check(); i++) { await new Promise((r) => setTimeout(r, 25)); }
}

// The log line that one request adds.
async function lineOf(path, options) {
  const from = output.length;
  await (await fetch(base + path, options)).text();
  await until(() => output.slice(from).includes('\n'));
  return output.slice(from).trim();
}
const post = (body) => ({ method: 'POST', body: JSON.stringify(body) });

test('a position read logs what the watch was told', async () => {
  assert.match(await lineOf(`/progress?item=book&token=${TOKEN}`),
    /^progress-read status=200 ms=\d+ item=book pos=38806\.5 lastUpdate=1700000000 finished=false$/);
});

test('a book without progress and a failed read look different', async () => {
  assert.match(await lineOf(`/progress?item=new&token=${TOKEN}`), /^progress-read status=200 ms=\d+ item=new pos=-$/);
  assert.match(await lineOf(`/progress?item=broken&token=${TOKEN}`), /^progress-read status=502 ms=\d+ item=broken$/);
});

test('a position write logs what the watch sent', async () => {
  assert.match(await lineOf(`/progress?token=${TOKEN}`, post({ itemId: 'book', currentTime: 31538, duration: 49500, lastUpdateSec: 1700000100 })),
    /^progress-write status=200 ms=\d+ item=book pos=31538 lastUpdate=1700000100 finished=false$/);
});

test('/files logs the position it carries', async () => {
  assert.match(await lineOf(`/files?item=book&token=${TOKEN}`),
    /^files status=200 ms=\d+ item=book pos=38806\.5 lastUpdate=1700000000 finished=false$/);
});

test('rejected values and the token never reach the log', async () => {
  assert.match(await lineOf(`/progress?item=a%0Ab&token=${TOKEN}`), /^progress-read status=400 ms=\d+ item=-$/);
  assert.match(await lineOf(`/progress?token=${TOKEN}`, post({ itemId: 'a\nb', currentTime: 'x\ny' })), /^progress-write status=400 ms=\d+ item=-$/);
  assert.ok(!output.includes(TOKEN));
});
