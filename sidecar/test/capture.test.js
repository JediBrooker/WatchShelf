// DEBUG_CAPTURE_DIR: when set, the transcode chunks, the cover and the /files
// answer the sidecar hands the watch must be copied byte-for-byte into the
// directory, named after the request. Other JSON answers and the /login reply
// (a live credential) are not captured. When unset, capture must stay entirely
// off: no warning in the log and no file written anywhere. With no such files,
// the reviewer would have no answer to "what exactly did the watch receive?".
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

// Two small m4a/mjpeg sources generated locally; the mock ABS serves them.
const makeMedia = (work) => {
  const gen = (name, args) => {
    const out = join(work, name);
    const r = spawnSync('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-f', 'lavfi', ...args, out]);
    assert.equal(r.status, 0, r.stderr.toString());
    return readFileSync(out);
  };
  return {
    audio: gen('src.m4a', ['-i', 'sine=frequency=440:duration=12', '-c:a', 'aac', '-ar', '44100']),
    cover: gen('cover.jpg', ['-i', 'color=c=red:s=120x240', '-frames:v', '1', '-q:v', '6']),
  };
};

// A mock ABS serving login, the audio file, the cover image and item detail
// (for the codec hint that makes m4a3@100 a passthrough chunk).
const startAbsMock = (audio, cover) => new Promise((resolve, reject) => {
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
      // Accept-Ranges is what a real ABS serves: without it ffmpeg treats the
      // stream as non-seekable and silently decodes nothing from a
      // moov-at-end mp4 - header-only chunks that the capture compare would
      // then (correctly) catch.
      res.writeHead(from ? 206 : 200, { 'Content-Type': 'audio/mp4', 'Content-Length': body.length,
        'Accept-Ranges': 'bytes',
        ...(from ? { 'Content-Range': `bytes ${from}-${audio.length - 1}/${audio.length}` } : {}) });
      res.end(body);
      return;
    }
    if (req.method === 'GET' && req.url === '/api/items/book/cover?format=jpeg') {
      if (![`Bearer ${jwt}`, 'Bearer good-key'].includes(req.headers.authorization)) {
        res.writeHead(401).end();
        return;
      }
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
    // Library browse + a podcast show, for the metadata JSON routes below.
    if (req.method === 'GET' && req.url === '/api/libraries') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ libraries: [{ id: 'lib', name: 'Library', mediaType: 'book' }] }));
      return;
    }
    if (req.method === 'GET' && req.url === '/api/libraries/lib') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ library: { mediaType: 'book' } }));
      return;
    }
    if (req.method === 'GET' && req.url.startsWith('/api/libraries/lib/')) {
      const body = req.url.includes('/items')
        ? { results: [{ id: 'book', media: { metadata: { title: 'Book', authorName: 'A' }, numEpisodes: 1 } }] }
        : req.url.includes('/authors') ? { authors: [{ id: 'a1', name: 'Author A', numBooks: 2 }] }
        : req.url.includes('/series') ? { results: [{ id: 's1', name: 'Series One', books: [{}] }] }
        : { results: [{ id: 'c1', name: 'Collection One' }] };
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(body));
      return;
    }
    if (req.method === 'GET' && req.url === '/api/me/items-in-progress?limit=1000') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ libraryItems: [{ id: 'book', libraryId: 'lib', mediaType: 'book',
        media: { metadata: { title: 'Book', authorName: 'A' }, duration: 100 } }] }));
      return;
    }
    if (req.method === 'PATCH' && req.url.startsWith('/api/me/progress/')) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end('{}');
      return;
    }
    res.writeHead(404).end();
  });
  abs.once('error', reject);
  abs.listen(0, '127.0.0.1', () => resolve(abs));
});

// Spawn a sidecar (cwd defaults to the sidecar dir), wait for /health and
// expose its base URL and log. captureDir undefined = the env key is absent.
const startSidecar = ({ absPort, captureDir, cwd, env }) => new Promise((resolve, reject) => {
  const socket = new net.Server();
  socket.once('error', reject);
  socket.listen(0, '127.0.0.1', () => {
    const sidePort = socket.address().port;
    socket.close(() => {
      const sideTmp = sidecarTmpdir();
      const sidecar = spawn('node', [join(sidecarDir, 'server.js')], {
        cwd: cwd || sidecarDir,
        env: { ...process.env, ABS_URL: `http://127.0.0.1:${absPort}`, BIND: '127.0.0.1', PORT: String(sidePort),
          BASE_PATH: '', TMPDIR: sideTmp, ...(captureDir ? { DEBUG_CAPTURE_DIR: captureDir } : {}), ...(env || {}) },
        stdio: ['ignore', 'pipe', 'pipe'],
      });
      const sideLog = [];
      sidecar.stdout.on('data', (c) => sideLog.push(c));
      sidecar.stderr.on('data', (c) => sideLog.push(c));
      const finish = () => Buffer.concat(sideLog).toString();
      const ready = async () => {
        const base = `http://127.0.0.1:${sidePort}`;
        for (let attempt = 0; attempt < 50; attempt += 1) {
          try { if ((await fetch(`${base}/health`)).ok) { return { sidecar, base, sideTmp, finish }; } } catch {}
          await new Promise((resolveWait) => setTimeout(resolveWait, 100));
          if (attempt === 49) { throw new Error('sidecar did not become ready'); }
        }
      };
      ready().then(resolve, (e) => { sidecar.kill('SIGTERM'); reject(e); });
    });
  });
});

// Both tests talk to the same mock user 'test'.
const login = async (base) => ((await (await fetch(`${base}/login`, {
  method: 'POST', headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify({ username: 'test', password: 'test' }),
})).json())).user.token;

const issueCoverTicket = (base, token, item = 'book') => fetch(`${base}/cover-ticket`, {
  method: 'POST', headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify({ item, token }),
});

test('DEBUG_CAPTURE_DIR copies chunks, the cover and the /files answer byte-for-byte, and nothing else', { skip: !hasFfmpeg }, async () => {
  const work = mkdtempSync(join(tmpdir(), 'watchshelf-capture-test-'));
  const captureDir = mkdtempSync(join(tmpdir(), 'watchshelf-capture-out-'));
  const { audio, cover } = makeMedia(work);
  const abs = await startAbsMock(audio, cover);
  // CAPTURE_QUIET_MS is shortened so the post-transfer quiet log can be
  // observed without slowing the suite.
  const { sidecar, base, sideTmp, finish } = await startSidecar({
    absPort: abs.address().port, captureDir, env: { DEBUG_CAPTURE_QUIET_MS: '1000' },
  });
  const cleanup = async () => {
    sidecar.kill('SIGTERM');
    await new Promise((r) => abs.close(r));
    rmSync(work, { recursive: true, force: true });
    rmSync(captureDir, { recursive: true, force: true });
    rmSync(sideTmp, { recursive: true, force: true });
  };
  try {
    // The startup log says capture is active and names the dir.
    assert.ok(finish().includes(`Capture is ON: copying everything served to the watch into ${captureDir}.`), 'startup log names the capture dir');
    const sessionId = await login(base);
    // The capture write is fire-and-forget and not atomic, so accept a file
    // only after two identical reads in a row (a poll can otherwise see it
    // truncated at 0 bytes mid-write, or a partial tail that would later settle
    // and change the bytes).
    const captured = async (name) => {
      let prev = null;
      for (let i = 0; i < 50; ++i) {
        try {
          const b = readFileSync(join(captureDir, name));
          if (b.length && prev !== null && b.equals(prev)) { return b; }
          prev = b;
        } catch { prev = null; }
        await new Promise((resolveWait) => setTimeout(resolveWait, 50));
      }
      return null;
    };

    // The other 200 JSON answers are NOT captured: hit every one of them (like
    // a browsing watch would) so the closing directory check can prove only the
    // four expected files exist.
    const uncaptured = [
      `${base}/libraries?token=${sessionId}`,
      `${base}/list?lib=lib&token=${sessionId}`,
      `${base}/continue?lib=lib&token=${sessionId}`,
      `${base}/authors?lib=lib&token=${sessionId}`,
      `${base}/series?lib=lib&token=${sessionId}`,
      `${base}/collections?lib=lib&token=${sessionId}`,
      `${base}/progress?item=book&token=${sessionId}`,
    ];
    for (const url of uncaptured) {
      assert.equal((await fetch(url)).status, 200, url);
    }
    // Neither the ticket nor the JPEG should be captured before delivery.
    assert.equal((await issueCoverTicket(base, sessionId)).status, 200);
    // An over-long id is rejected up front (logField's bound): it can't be
    // logged and would push a capture filename past the filesystem's name limit.
    assert.equal((await fetch(`${base}/files?item=${'a'.repeat(129)}&token=${sessionId}`)).status, 400);
    const push = await fetch(`${base}/progress?token=${sessionId}`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ itemId: 'book', currentTime: 5, duration: 60 }),
    });
    assert.equal(push.status, 200);

    // /files before the sync, like the watch — the one JSON answer that is
    // captured, byte-for-byte, named after the validated item id.
    const files = await fetch(`${base}/files?item=book&token=${sessionId}`);
    assert.equal(files.status, 200);
    assert.deepEqual(await captured('files_book.json'), Buffer.from(await files.text()));

    const chunk = await fetch(`${base}/transcode?item=book&file=1&fmt=m4a3&start=2&end=6&speed=100&token=${sessionId}`);
    assert.equal(chunk.status, 200);
    assert.deepEqual(await captured('book_1_2-6_100_m4a3.m4a'), Buffer.from(await chunk.arrayBuffer()));
    const legacy = await fetch(`${base}/transcode?item=book&file=1&fmt=mp3&start=2&end=6&speed=100&token=${sessionId}`);
    assert.equal(legacy.status, 200);
    assert.deepEqual(await captured('book_1_2-6_100_mp3.mp3'), Buffer.from(await legacy.arrayBuffer()));
    const coverR = await fetch(`${base}/cover?item=book&w=96&token=${sessionId}`);
    assert.equal(coverR.status, 200);
    const jpeg = Buffer.from(await coverR.arrayBuffer());
    assert.deepEqual(await captured('cover_book_96.jpg'), jpeg);
    // The phone can scale images, but the original response must itself fit
    // the watch's requested box, including for tall audiobook covers.
    const decoded = spawnSync('ffmpeg', ['-v', 'error', '-i', 'pipe:0', '-pix_fmt', 'rgb24',
      '-f', 'rawvideo', 'pipe:1'], { input: jpeg });
    assert.equal(decoded.status, 0, decoded.stderr.toString());
    assert.equal(decoded.stdout.length, 48 * 96 * 3);

    const expected = ['book_1_2-6_100_m4a3.m4a', 'book_1_2-6_100_mp3.mp3', 'cover_book_96.jpg',
      'files_book.json'];
    const extra = readdirSync(captureDir).filter((n) => !expected.includes(n));
    assert.deepEqual(extra, [], 'exactly one capture per delivered payload');

    // After the last capture write the shortened quiet spell (1 s) expires with
    // no further traffic, and the sidecar reports the capture dir's size - its
    // best proxy for a completed sync. Only writes re-arm the timer, so this is
    // the one final report of the full directory (readdirSync above proved it
    // holds exactly the four expected files).
    // Poll the log instead of sleeping through the quiet spell: a fixed sleep
    // races slow runners, while the poll ends only on the line itself.
    let sizeLines = [];
    for (let attempt = 0; attempt < 50 && sizeLines.length === 0; attempt += 1) {
      await new Promise((resolveWait) => setTimeout(resolveWait, 100));
      sizeLines = [...finish().matchAll(/capture dir (\S+): (\d+) files?, ([\d.]+) MB/g)];
    }
    assert.ok(sizeLines.length >= 1, 'quiet spell logs the capture dir size');
    const lastSize = sizeLines[sizeLines.length - 1];
    assert.equal(lastSize[1], captureDir, 'size log names the capture dir');
    assert.ok(Number(lastSize[2]) >= expected.length, 'size log counts every captured file');
  } catch (e) {
    console.error('--- captureDir ---\n' + readdirSync(captureDir).join('\n') + '\n--- sidecar log ---\n' + finish());
    throw e;
  } finally {
    await cleanup();
  }
});

test('DEBUG_CAPTURE_DIR unset: capture stays off, serving unchanged, nothing written', { skip: !hasFfmpeg }, async () => {
  const work = mkdtempSync(join(tmpdir(), 'watchshelf-capture-test-'));
  const { audio, cover } = makeMedia(work);
  const abs = await startAbsMock(audio, cover);
  // cwd is a fresh, empty scratch dir: the regression this pins (capture live
  // while unset, e.g. a join() on the empty dir) would drop stray capture
  // files exactly here. The sidecar's own TMPDIR is kept separate so its temp
  // m4a files never land in the cwd under test.
  const off = sidecarTmpdir();
  const { sidecar, base, sideTmp, finish } = await startSidecar({ absPort: abs.address().port, cwd: off });
  const cleanup = async () => {
    sidecar.kill('SIGTERM');
    await new Promise((r) => abs.close(r));
    rmSync(work, { recursive: true, force: true });
    rmSync(off, { recursive: true, force: true });
    rmSync(sideTmp, { recursive: true, force: true });
  };
  try {
    const sessionId = await login(base);
    // The same payload routes the capture-on test verifies - all still 200
    // with capture off (the debug flag never touches the serving path).
    assert.equal((await fetch(`${base}/files?item=book&token=${sessionId}`)).status, 200);
    const chunk = await fetch(`${base}/transcode?item=book&file=1&fmt=m4a3&start=2&end=6&speed=100&token=${sessionId}`);
    assert.equal(chunk.status, 200);
    assert.equal((await fetch(`${base}/cover?item=book&w=96&token=${sessionId}`)).status, 200);
    // The capture write of a (buggy) chunk lands in the cwd just after the
    // responses above finish; give fire-and-forget writes a moment to settle.
    await new Promise((resolveWait) => setTimeout(resolveWait, 200));
    const log = finish();
    assert.ok(!log.includes('Capture is ON'), 'no capture warning when unset');
    assert.ok(!log.includes('capture failed'), 'no capture attempt when unset');
    assert.ok(!log.includes('capture dir '), 'no capture size report when unset');
    const stray = readdirSync(off).filter((n) => /^(files_|cover_|book_)/.test(n));
    assert.deepEqual(stray, [], 'unset DEBUG_CAPTURE_DIR wrote nothing into the cwd');
  } catch (e) {
    console.error('--- cwd ---\n' + readdirSync(off).join('\n') + '\n--- sidecar log ---\n' + finish());
    throw e;
  } finally {
    await cleanup();
  }
});

test('cover tickets serve only the prepared JPEG, expire, and never expose credentials', { skip: !hasFfmpeg }, async (t) => {
  const work = mkdtempSync(join(tmpdir(), 'watchshelf-ticket-test-'));
  const { audio, cover } = makeMedia(work);
  const abs = await startAbsMock(audio, cover);
  const { sidecar, base, sideTmp, finish } = await startSidecar({
    absPort: abs.address().port, env: { COVER_TICKET_TTL_MS: '1000' },
  });
  t.after(async () => {
    sidecar.kill('SIGTERM');
    await new Promise((r) => abs.close(r));
    rmSync(work, { recursive: true, force: true });
    rmSync(sideTmp, { recursive: true, force: true });
  });
  const session = await login(base);
  assert.equal((await issueCoverTicket(base, 'wrong-key')).status, 401);
  assert.equal((await issueCoverTicket(base, session, '../bad')).status, 400);
  assert.equal((await issueCoverTicket(base, session, 'missing')).status, 404);
  assert.equal((await fetch(`${base}/cover?ticket=unknown`)).status, 404);
  const tickets = [];
  for (const token of [session, 'good-key']) {
    const r = await issueCoverTicket(base, token);
    assert.equal(r.status, 200);
    assert.equal(r.headers.get('cache-control'), 'no-store');
    const body = await r.json();
    assert.deepEqual(Object.keys(body), ['ticket']);
    assert.match(body.ticket, /^[a-f0-9-]{36}$/);
    assert.notEqual(body.ticket, token);
    const url = `${base}/cover?ticket=${body.ticket}`;
    assert.equal((await fetch(url + '&item=other&w=200')).status, 400);
    assert.equal((await fetch(url + '&token=good-key')).status, 400);
    const image = await fetch(url);
    assert.equal(image.status, 200);
    assert.equal(image.headers.get('cache-control'), 'no-store');
    const jpeg = Buffer.from(await image.arrayBuffer());
    const decoded = spawnSync('ffmpeg', ['-v', 'error', '-i', 'pipe:0', '-pix_fmt', 'rgb24',
      '-f', 'rawvideo', 'pipe:1'], { input: jpeg });
    assert.equal(decoded.status, 0, decoded.stderr.toString());
    assert.equal(decoded.stdout.length, 40 * 80 * 3);
    tickets.push(body.ticket);
  }
  assert.notEqual(tickets[0], tickets[1]);
  await new Promise((resolve) => setTimeout(resolve, 1100));
  for (const ticket of tickets) {
    assert.equal((await fetch(`${base}/cover?ticket=${ticket}`)).status, 404);
  }
  for (const secret of [session, 'good-key', ...tickets]) { assert.ok(!finish().includes(secret)); }
});
