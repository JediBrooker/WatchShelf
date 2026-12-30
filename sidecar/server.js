// WatchShelf sidecar. The watch can't download giant audiobook files whole, so
// this cuts small on-demand chunks with ffmpeg (via HTTP Range - it never pulls
// the whole file), and serves lean lists (books, authors, series, collections,
// per-book files) so nothing overflows the watch. Auth: the watch logs in once
// and stores an opaque sessionId; the sidecar holds each user's ABS refresh
// token and silently renews their access token, so nobody has to re-login and
// each user keeps their own identity (see the session block below). Only
// required env: ABS_URL.
//
// Routes:
//   GET /health
//   POST /login?  {username,password}   -> {user:{token}} (proxied to ABS /login)
//   GET /libraries?token                -> {libraries:[{id,name}]}
//   GET /list?lib&token[&author=id|&series=id|&collection=id]  -> {books:[{id,title,author}]}
//   GET /continue?lib&token     -> {books:[{id,title,author}]} (started, unfinished)
//   GET /authors?lib&token       -> {authors:[{id,name,count}]}
//   GET /series?lib&token        -> {series:[{id,name,count}]}
//   GET /collections?lib&token   -> {collections:[{id,name}]}
//   GET /files?item&token        -> {title,author,files:[{ino,duration}],progress,kbps}
//                                   (or {..,files:[],fileCount,tooManyFiles:true}
//                                    when the book has > MAX_FILES audio files)
//   GET /podcasts/candidates?show&limit&order&token -> bounded latest unfinished episodes
//   GET /transcode?item&file&fmt&start&end&speed&token -> a small audio chunk
//   POST /cover-ticket {item,token} -> {ticket} for one prepared 80px JPEG
//   GET /cover?ticket             -> the JPEG, no account credentials
//   GET /cover?item&token[&w]     -> legacy clients only
//   GET  /progress?item&token -> {currentTime,duration,lastUpdate,isFinished}
//                                (seconds) or {} - saved position for resume
//   POST /progress?token  {itemId,currentTime,duration,lastUpdateSec,isFinished}
//                                -> real PATCH to ABS (lastUpdateSec -> ms)

import http from 'node:http';
import { spawn } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { mkdir, readFile, readdir, stat, unlink, writeFile } from 'node:fs/promises';
import { readFileSync, writeFileSync } from 'node:fs';

const ABS  = (process.env.ABS_URL || '').replace(/\/+$/, '');
const PORT = Number(process.env.PORT || 8081);
// Mount prefix. cloudflared (and some proxies) forward it unchanged; we strip it so
// routes match. A prefix-stripping proxy (Caddy handle_path) sends bare /list, which
// also works. Set BASE_PATH='' to disable if your proxy already strips.
const BASE_PATH = (process.env.BASE_PATH ?? '/watchshelf-transcode').replace(/\/+$/, '');
const UA   = 'WatchShelf-sidecar';
// Hard ceiling on every ABS round-trip. A healthy ABS answers in well under a
// second, so this never trips legitimately - it exists so a stale/slow token
// refresh (or a wedged ABS) can't HANG a watch request. Without it, a bad
// refresh left the watch's makeWebRequest to time out on its own (-300, "could
// not load libraries") instead of getting a fast answer it can act on. Every ABS
// fetch below passes `signal: AbortSignal.timeout(ABS_TIMEOUT_MS)`.
const ABS_TIMEOUT_MS = 8000;
const posIntEnv = (name, fallback) => {
  const v = Number(process.env[name]);
  return Number.isInteger(v) && v > 0 ? Math.min(v, 2147483647) : fallback;
};
const boundedIntEnv = (name, fallback, min, max) => {
  const raw = process.env[name];
  if (raw == null || raw === '') { return fallback; }
  const v = Number(raw);
  if (Number.isInteger(v) && v >= min && v <= max) { return v; }
  console.warn(`${name} must be an integer from ${min} to ${max}; using ${fallback}`);
  return fallback;
};
const oneOfEnv = (name, fallback, allowed) => {
  const raw = process.env[name];
  if (raw == null || raw === '') { return fallback; }
  const v = allowed.find((a) => String(a) === raw.trim().toLowerCase());
  if (v !== undefined) { return v; }
  console.warn(`${name} must be one of ${allowed.join(', ')}; using ${fallback}`);
  return fallback;
};
// Audio quality is configured once for the sidecar, and applies to every
// supported transcode format. These defaults preserve existing chunk output.
const TRANSCODE_AUDIO_BITRATE_KBPS = boundedIntEnv('TRANSCODE_AUDIO_BITRATE_KBPS', 96, 32, 320);
const TRANSCODE_AUDIO_CHANNELS = boundedIntEnv('TRANSCODE_AUDIO_CHANNELS', 1, 1, 2);
// Output sample rate (issue #104). 22050 halves the AAC encoder's work, which
// matters on a slow host: the watch drops a chunk request after about 30 s
// (its own limit, not one the sidecar or app can raise), so a chunk must encode
// faster than that. Rates every format here (AAC and MP3) supports.
const TRANSCODE_AUDIO_SAMPLE_RATE = oneOfEnv('TRANSCODE_AUDIO_SAMPLE_RATE', 44100, [16000, 22050, 24000, 32000, 44100, 48000]);
// ffmpeg's native AAC coder: 'twoloop' (ffmpeg's default) or 'fast', which
// encodes about 2.5x faster for nearly the same size and little audible
// difference in speech. MP3 output ignores it.
const TRANSCODE_AAC_CODER = oneOfEnv('TRANSCODE_AAC_CODER', 'twoloop', ['twoloop', 'fast']);
// Bounds on an m4a chunk (issue #44). The response is buffered, so a proxy sees
// no bytes until ffmpeg finishes, and Cloudflare gives up after 100s with no
// response. The wall-clock limit runs from the request's arrival, queue wait
// included, and answers a 5xx (retryable on the watch) before that happens. Raise
// it for a slow host with no such proxy in front.
const TRANSCODE_TIMEOUT_MS = posIntEnv('TRANSCODE_TIMEOUT_MS', 90000);
// One network read or connect with no progress. ffmpeg's reconnect then retries,
// so a source stalled for good takes about 3x this plus backoff to fail (63s by
// default, inside the wall-clock limit) and a passing blip just resumes.
const FFMPEG_RW_TIMEOUT_MS = posIntEnv('FFMPEG_RW_TIMEOUT_MS', 20000);
// Flaggable troubleshooting capture: either false or a directory path. When
// set, every audio chunk and cover the sidecar serves to the watch is copied
// there byte-for-byte, mirroring every transfer in full. This is what the
// sidecar sent, not proof of what the watch received. Unset/off writes nothing.
const CAPTURE = process.env.DEBUG_CAPTURE_DIR || false;
// How long transfers to the watch must stay quiet before the capture dir's
// total size is logged (see captureDirSize). The tests shorten this.
const CAPTURE_QUIET_MS = boundedIntEnv('DEBUG_CAPTURE_QUIET_MS', 600000, 1000, 2147483647);
// ffmpeg processes for m4a chunks at once; further requests wait their turn.
const TRANSCODE_CONCURRENCY = posIntEnv('TRANSCODE_CONCURRENCY', 3);
// STOP PERIODIC RE-LOGIN - per user, keeping each user's own identity.
// ABS >= 2.26 hands out a SHORT-LIVED (~1h) accessToken + a LONG-LIVED (~30d,
// rotating) refreshToken at login; once the accessToken expires every watch
// call fails (surfaces as -400) until the user logs in again. So we keep EACH
// user's refreshToken HERE and silently renew THAT user's accessToken. The
// watch stores an opaque sessionId (never an ABS token); progress etc. still go
// out under each user's OWN token, so multiple users on the same ABS server
// keep separate identities. The sessionId is unguessable, so it also gates the
// URL (unknown session -> passed to ABS as an API key, which 401s if it isn't one). Set SESSIONS_FILE (on a mounted volume) to
// persist sessions across container restarts so a redeploy doesn't force
// everyone to log in again; unset = in-memory (survives token expiry, not a
// full restart).
const SESSIONS_FILE = process.env.SESSIONS_FILE || '';
let sessions = {};   // sessionId -> { access, refresh, user }
if (SESSIONS_FILE) { try { sessions = JSON.parse(readFileSync(SESSIONS_FILE, 'utf8')); } catch (e) { /* first run / unreadable - start empty */ } }
function saveSessions() {
  if (!SESSIONS_FILE) { return; }
  try { writeFileSync(SESSIONS_FILE, JSON.stringify(sessions)); } catch (e) { console.error('session persist failed:', e.message); }
}
// exp (unix seconds) from a JWT's payload, or 0 if not decodable.
const jwtExp = (t) => { try { return JSON.parse(Buffer.from(String(t).split('.')[1], 'base64url').toString()).exp || 0; } catch (e) { return 0; } };
if (!ABS) { console.error('ABS_URL is required (e.g. http://127.0.0.1:13378)'); process.exit(1); }

// fmt=m4a2/m4a3 are protocol guards; m4a3 additionally carries playback speed.
// 'm4a' keeps the legacy ADTS behavior for older watch builds.
const CT   = { mp3: 'audio/mpeg', m4a: 'audio/aac', m4a2: 'audio/mp4', m4a3: 'audio/mp4' };
// Capture filename extension per fmt (m4a chunks are ADTS, so .aac is honest).
const EXT = { mp3: '.mp3', m4a: '.aac', m4a2: '.m4a', m4a3: '.m4a' };
const IDRE = /^[A-Za-z0-9_\-]+$/, NUM = /^[0-9]+$/;
// ABS file ids are filesystem inodes as decimal strings. Node reports a 64-bit
// inode above 2^63 as negative (seen on rclone/FUSE mounts), and ABS keeps that
// string as the file's id, so the sign is part of the id. Only inodes may be
// negative: start/end/speed stay on NUM.
const INO = /^-?[0-9]{1,20}$/;
const SPEEDS = new Set([100, 125, 150, 175, 200]);
const b64  = (s) => Buffer.from(String(s)).toString('base64');
const bearer = (t) => ({ Authorization: `Bearer ${t}`, 'User-Agent': UA });
// Renew one session's accessToken using its (rotating) refreshToken. ABS
// invalidates the old refreshToken and returns a NEW pair, so we MUST keep the
// new one or the next refresh 401s.
// true = renewed. false = definitively dead: there is no refresh token, or ABS
// rejected it (ABS answers every invalid/expired refresh token with 401).
// THROWS when the outcome is unknown - ABS unreachable or timed out, a 5xx or
// rate-limit 429, a proxy's status or page in place of ABS. Those must not reach
// the watch as 401, which tells the user their session expired. The stored
// tokens are left alone so the next attempt can still succeed.
async function refreshSession(sid, budget = null) {
  const s = sessions[sid];
  if (!s || !s.refresh) { return false; }
  const r = await absFetch('/auth/refresh', { method: 'POST', headers: { 'x-refresh-token': s.refresh, 'x-return-tokens': 'true', 'User-Agent': UA } }, budget);
  if (r.status === 401) { await r.body?.cancel(); return false; }
  if (!r.ok) { await r.body?.cancel(); throw new Error('ABS refresh ' + r.status); }
  const u = (((await absResponseJson(r, budget, 65536)) || {}).user || {});
  if (!u.accessToken) { throw new Error('ABS refresh returned no token'); }
  s.access = u.accessToken;
  if (u.refreshToken) { s.refresh = u.refreshToken; }   // rotation - keep the NEW one
  saveSessions();
  return true;
}
// A currently-valid accessToken for this session, refreshing PROACTIVELY when
// the current one is within 60s of expiry (or already gone). null => malformed
// credential or a stored session that cannot refresh (log in again). THROWS when
// a refresh failed without a verdict and there is no usable token to fall back
// on: an access token still inside its lifetime carries on through a blip.
// Podcast discovery (budget) fails closed instead, never spending further budget.
// A token that is NOT one of our sessions is an ABS API key from the phone
// settings (absApiKey, issue #80): pass it through and let ABS validate it.
async function freshAccess(sid, budget = null) {
  // Both fetch() and ffmpeg receive this as a Bearer credential. Reject invalid
  // token characters first: CR/LF can inject ffmpeg HTTP headers and NUL makes
  // spawn() throw before a child exists to report an error.
  if (typeof sid !== 'string' || !/^[A-Za-z0-9._~+/-]+=*$/.test(sid)) { return null; }
  const s = sessions[sid];
  if (!s) { return sid || null; }
  const secondsLeft = jwtExp(s.access) - Math.floor(Date.now() / 1000);
  if (secondsLeft < 60) {
    try {
      if (!(await refreshSession(sid, budget))) { return null; }
    } catch (e) {
      if (budget || secondsLeft <= 0) { throw e; }
      console.error(`token refresh failed, using current token (${secondsLeft}s left):`, e.message);
    }
  }
  return sessions[sid] ? sessions[sid].access : null;
}
// freshAccess for the routes that use the token themselves rather than through
// absJson. With no token it answers via reply(status, message) and returns null:
// 401 only for a dead credential, 503 when ABS gave no verdict, so the watch
// retries instead of treating the session as expired.
async function accessOrReply(token, reply) {
  try {
    const access = await freshAccess(token);
    if (!access) { reply(401, 'unauthorized'); }
    return access;
  } catch (e) {
    console.error('token refresh failed:', e.message);
    reply(503, 'ABS unreachable');
    return null;
  }
}
const replyText = (res) => (code, msg) => { res.writeHead(code, { 'Content-Type': 'text/plain', 'Cache-Control': 'no-store' }).end(msg); };
const jsonHead = { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' };
// Error responses on JSON endpoints must BE JSON: the watch declares a JSON
// responseType, and a plain-text/HTML error body surfaces on-device as the
// opaque parse error -400 (INVALID_HTTP_BODY_IN_NETWORK_RESPONSE) instead of
// the real HTTP status - which masked an ABS 401 as "-400" in the field.
const fail = (res, code, msg) => { res.writeHead(code, jsonHead).end(JSON.stringify({ error: msg })); };

function ffArgs(srcUrl, token, fmt, start, end, out, speed) {
  const a = ['-hide_banner', '-loglevel', 'error', '-user_agent', UA,
    '-headers', `Authorization: Bearer ${token}\r\n`,
    '-reconnect', '1', '-reconnect_streamed', '1', '-reconnect_delay_max', '2'];
  // m4a path only (`out`): the other formats have no check for the truncated
  // output a read timeout can leave behind - see sourceReadFailed.
  if (out) { a.push('-rw_timeout', String(FFMPEG_RW_TIMEOUT_MS * 1000)); }
  if (start != null) { a.push('-ss', String(start)); }
  // Bound the INPUT before changing tempo. An output-side -t is measured after
  // atempo, so a 180s chunk at 1.5x would consume 270s and overlap the next
  // chunk by 90s.
  if (start != null && end != null) { a.push('-t', String(Math.max(0, Number(end) - Number(start)))); }
  else if (end != null)            { a.push('-to', String(end)); }
  a.push('-i', srcUrl);
  // Strip every inherited metadata field (title/author/comments/cover art/etc.) -
  // WatchShelf doesn't need it embedded (book metadata lives server-side), and a
  // Garmin-confirmed bug (certain characters, e.g. (c) or curly quotes, in MP3
  // ID3 text frames) silently breaks native playback on real hardware with no
  // error surfaced to the app. -id3v2_version 0 additionally suppresses ffmpeg's
  // own default encoder tag, so the mp3 output carries no ID3 tag at all.
  // -map_chapters -1: ffmpeg copies the source's chapter list by default, so a
  // chunk cut from a chaptered book (most .m4b files) carried empty chapter
  // markers and a reference to a chapter track that is not in the file. The
  // watch uses neither, and every chunk should have the same layout.
  a.push('-map_metadata', '-1', '-map_chapters', '-1', '-id3v2_version', '0');
  if (speed !== 100) { a.push('-filter:a', `atempo=${speed / 100}`); }
  // Always TRANSCODE to AAC (not stream-copy) regardless of source codec -
  // "always re-encode to a known-good target", so any book (mp3-sourced or
  // aac-sourced) lands in the same format. m4a2 is a REAL M4A/MP4 container
  // (-f ipod), NOT raw ADTS: Connect IQ has no API for an app to tell the
  // native player a track's duration - the player derives it by parsing the
  // cached file, and a bare ADTS frame stream carries no total-duration field
  // anywhere, which is exactly why the player showed no elapsed/total time
  // indicator. The MP4 moov atom carries exact duration + sample tables, so
  // the position bar works. The mp4 muxer needs seekable output (moov is
  // finalized at the end; +faststart then rewrites it to the front), so this
  // branch writes to a temp file (`out`) instead of pipe:1 - transcode()
  // already buffers fully anyway.
  const aac = ['-map', '0:a:0', '-c:a', 'aac', '-aac_coder', TRANSCODE_AAC_CODER, '-b:a', `${TRANSCODE_AUDIO_BITRATE_KBPS}k`,
    '-ac', String(TRANSCODE_AUDIO_CHANNELS), '-ar', String(TRANSCODE_AUDIO_SAMPLE_RATE)];
  if (fmt === 'm4a2' || fmt === 'm4a3') { a.push(...aac, '-movflags', '+faststart', '-f', 'ipod', out); }
  // Legacy ADTS for watch builds <= b28, which cache this as ENCODING_ADTS.
  else if (fmt === 'm4a') { a.push(...aac, '-f', 'adts', 'pipe:1'); }
  // 44100Hz and configurable bitrate (96kbps by default) instead of the
  // original 22050Hz/64kbps: the file itself was independently verified valid,
  // complete, standard MP3 (clean full decode, correct headers) - but 22050Hz
  // mono is a much less common combination than typical commercial audio, a
  // plausible edge case for Garmin's specific hardware decoder to not handle
  // even though it's fully spec-compliant.
  // Apply the same configurable bitrate/channel settings to this legacy MP3
  // output so the sidecar's quality options behave consistently across formats.
  else { a.push('-map', '0:a:0', '-c:a', 'libmp3lame', '-b:a', `${TRANSCODE_AUDIO_BITRATE_KBPS}k`, '-ac', String(TRANSCODE_AUDIO_CHANNELS), '-ar', String(TRANSCODE_AUDIO_SAMPLE_RATE), '-f', 'mp3', 'pipe:1'); }
  return a;
}

// ffmpeg is the HTTP client for audio files, so an ABS authorization failure
// reaches us through its stderr rather than as a fetch() response. Preserve a
// small diagnostic tail (while still writing the full output to container
// logs) so the watch can receive the actionable upstream status instead of an
// opaque 502 "transcode failed". Keep the match deliberately specific: audio
// inode values are numeric and may themselves contain strings like "403".
function captureFfmpegStderr(ff) {
  let stderr = '';
  ff.stderr.on('data', (chunk) => {
    process.stderr.write(chunk);
    stderr = (stderr + chunk.toString()).slice(-4096);
  });
  return () => stderr;
}

function ffmpegHttpStatus(stderr) {
  if (/\b(?:Server returned 403 Forbidden|HTTP error 403)\b/i.test(stderr)) { return 403; }
  if (/\b(?:Server returned 401 Unauthorized|HTTP error 401)\b/i.test(stderr)) { return 401; }
  if (/\b(?:Server returned 404 Not Found|HTTP error 404)\b/i.test(stderr)) { return 404; }
  return 502;
}

function failTranscode(res, stderr) {
  if (res.headersSent) { return; }
  const status = ffmpegHttpStatus(stderr);
  const message = status === 403 ? 'download permission denied'
    : status === 401 ? 'audio authorization failed'
    : status === 404 ? 'audio file not found'
    : 'transcode failed';
  res.writeHead(status, { 'Content-Type': 'text/plain', 'Cache-Control': 'no-store' }).end(message);
}

// ffmpeg treats a source that dies mid-read like the end of the input: it finishes
// the output with what it has and exits 0, so this message is the only sign that
// the chunk is short. Serving it would leave a silent hole in the book. Corrupt
// data is excluded because retrying can't fix it and ffmpeg decodes around it.
const sourceReadFailed = (stderr) => /Error during demuxing(?!: Invalid data)/.test(stderr);

let ffmpegRunning = 0;
const ffmpegQueue = [];
function pumpFfmpegQueue() {
  while (ffmpegRunning < TRANSCODE_CONCURRENCY && ffmpegQueue.length) {
    ffmpegRunning += 1;
    let released = false;
    ffmpegQueue.shift()(() => {
      if (released) { return; }
      released = true;
      ffmpegRunning -= 1;
      pumpFfmpegQueue();
    });
  }
}
// Calls start(release) when a slot is free, in arrival order. Returns a function
// that takes the request back out of the queue (a no-op once it has started).
function queueFfmpeg(start) {
  ffmpegQueue.push(start);
  pumpFfmpegQueue();
  return () => {
    const i = ffmpegQueue.indexOf(start);
    if (i >= 0) { ffmpegQueue.splice(i, 1); }
  };
}

// Only ever log validated fields here, never req.url or the whole query string:
// the watch's token is a query parameter. Rejected requests log '-' for anything
// that failed validation, which also keeps a crafted value out of the log.
const ID_MAX = 128;

const logField = (value, pattern) => (value != null && value.length <= ID_MAX && pattern.test(value) ? value : '-');

// Request ids get the same bound logField applies: a longer id logs as '-'
// anyway, and on the capture routes it would push a filename past the
// filesystem's name limit.
const validId = (id) => !!id && id.length <= ID_MAX && IDRE.test(id);

// No request marks "the sync ended" - the watch only ever stops asking. Each
// capture write re-arms a quiet timer, and when nothing has been delivered for
// CAPTURE_QUIET_MS one line reports the capture dir's accumulated size, so the
// growth stays visible without a log line per served payload.
let captureSizeTimer = null;
const captureDirSize = () => {
  captureSizeTimer = null;
  readdir(CAPTURE, { withFileTypes: true }).then((entries) => Promise.all(
    entries.filter((e) => e.isFile()).map((e) => stat(join(CAPTURE, e.name)).then((s) => s.size, () => 0)),
  )).then((sizes) => {
    const bytes = sizes.reduce((a, b) => a + b, 0);
    if (bytes > 0) {
      console.log(`capture dir ${CAPTURE}: ${sizes.length} file${sizes.length === 1 ? '' : 's'}`
        + `, ${(bytes / 1048576).toFixed(1)} MB (no transfers for ${Math.ceil(CAPTURE_QUIET_MS / 60000)} min)`);
    }
  }).catch(() => {});
};

// Best-effort copy of a delivered payload into DEBUG_CAPTURE_DIR. Fire-and-forget:
// a capture failure logs and continues, never delaying or failing the answer.
// Filenames are built only from validated params (item IDRE, file INO, numeric
// range/speed, CT's fmt keys, cover width), so no request value can carry a
// path here; a re-fetch overwrites its file, but a new transfer adds new
// files, so over time the directory mirrors every transfer in full.
const capture = (name, buf) => {
  if (!CAPTURE) { return; }
  // Validation bounds a name's characters but not always its length (the range
  // digits aren't length-capped): past the filesystem's 255-byte name limit
  // the write could only fail on ENAMETOOLONG, so skip and keep the log line
  // bounded (same cap as logField).
  if (name.length > 255) { console.error('capture failed (name too long):', name.slice(0, ID_MAX) + '...'); return; }
  clearTimeout(captureSizeTimer);
  captureSizeTimer = setTimeout(captureDirSize, CAPTURE_QUIET_MS);
  writeFile(join(CAPTURE, name), buf).catch((e) => console.error(`capture failed (${name}):`, e.message));
};

// The /files answer goes through the same capture as the binary payloads, with
// the same naming rules (validated item id, re-fetch overwrites). Its payload
// includes the requesting user's progress - noted in the docs. Other JSON
// routes and the /login answer (the sid is a live credential) stay out of the
// capture dir.
const reply = (res, name, obj) => {
  const body = JSON.stringify(obj);
  capture(`${name}.json`, body);
  res.writeHead(200, jsonHead).end(body);
};

// One line per progress-carrying request: what the watch was told, or sent.
// `log.pos` is null when ABS has no position, unset when the request failed.
function logProgress(res, name, item) {
  const receivedAt = Date.now();
  const log = { item };
  res.once('close', () => {
    const p = log.pos;
    const said = p === undefined ? ''
      : p === null ? ' pos=-'
      : ` pos=${p.currentTime} lastUpdate=${p.lastUpdate} finished=${p.isFinished}`;
    console.log(`${name} status=${res.headersSent ? res.statusCode : '-'} ms=${Date.now() - receivedAt} item=${logField(log.item, IDRE)}${said}`);
  });
  return log;
}

async function transcode(req, res, u) {
  const receivedAt = Date.now();
  let queuedMs = 0;
  const item = u.searchParams.get('item'), file = u.searchParams.get('file');
  const fmt = (u.searchParams.get('fmt') || 'mp3').toLowerCase();
  const start = u.searchParams.get('start'), end = u.searchParams.get('end');
  const speedRaw = u.searchParams.get('speed') || '100';
  const speed = NUM.test(speedRaw) ? Number(speedRaw) : NaN;
  const token = u.searchParams.get('token');
  // Status is '-' when the client left before any answer was sent.
  res.once('close', () => {
    console.log(`transcode status=${res.headersSent ? res.statusCode : '-'} ms=${Date.now() - receivedAt} queuedMs=${queuedMs}`
      + ` item=${logField(item, IDRE)} file=${logField(file, INO)} range=${logField(start, NUM)}-${logField(end, NUM)}`
      + ` clientGone=${!res.writableFinished}`);
  });
  // hasOwn, not CT[fmt]: a plain lookup also finds Object.prototype names
  // (fmt=constructor, fmt=__proto__), which are not formats.
  if (!item || !file || !token || !Object.hasOwn(CT, fmt) || !validId(item) || !INO.test(file) || !SPEEDS.has(speed)) { res.writeHead(400).end('bad params'); return; }
  if ((start != null && !NUM.test(start)) || (end != null && !NUM.test(end))) { res.writeHead(400).end('bad range'); return; }
  // Fresh token BEFORE ffmpeg fetches (ffmpeg's internal request can't refresh
  // itself; over a long download the accessToken would otherwise expire mid-book).
  const tok = await accessOrReply(token, replyText(res));
  if (!tok) { return; }
  // Composite podcast id: only the item half names the ABS resource - the
  // episode's audio is still fetched by file ino, same as a book's.
  const src = `${ABS}/api/items/${encodeURIComponent(splitId(item).item)}/file/${encodeURIComponent(file)}/download`;

  // m4a writes a REAL MP4 container to a temp file (the mp4 muxer needs
  // seekable output for the moov atom - see ffArgs), then serves the file
  // whole. mp3 still streams from ffmpeg's stdout. Both paths buffer the full
  // chunk before responding: the watch's audio downloader needs a real
  // Content-Length up front - a chunked, size-unknown response can leave the
  // OS with a file it can't validate/size correctly, which surfaces as a
  // native "Media Error Occurred" well after the download itself already
  // reported success to the app.
  if (fmt === 'm4a2' || fmt === 'm4a3') {
    if (res.destroyed) { return; }   // client left during the token refresh
    const out = join(tmpdir(), `watchshelf-${randomUUID()}.m4a`);
    const drop = () => unlink(out).catch(() => {});
    const answer = (code, message) => {
      if (!res.headersSent) { res.writeHead(code, { 'Content-Type': 'text/plain', 'Cache-Control': 'no-store' }).end(message); }
    };
    let ff = null;      // null until this request gets a slot
    let done = false;   // true once the outcome is decided
    // Answers straight away rather than on ffmpeg's exit, so a child that is slow
    // to die can't push the response past the proxy's limit. Its close handler
    // still removes the temp file and frees the slot.
    const timer = setTimeout(() => {
      if (done) { return; }
      done = true;
      if (ff) { ff.kill('SIGKILL'); answer(504, 'transcode timed out'); return; }
      leaveQueue();
      answer(503, 'transcode queue timed out');
    }, Math.max(0, receivedAt + TRANSCODE_TIMEOUT_MS - Date.now()));
    const leaveQueue = queueFfmpeg((release) => {
      queuedMs = Date.now() - receivedAt;
      try {
        ff = spawn('ffmpeg', ffArgs(src, tok, fmt, start, end, out, speed), { stdio: ['ignore', 'ignore', 'pipe'] });
      } catch (e) {
        // A throw here would otherwise surface in whichever request freed the slot.
        release();
        if (done) { return; }
        done = true;
        clearTimeout(timer);
        answer(502, 'ffmpeg error');
        return;
      }
      const ffmpegStderr = captureFfmpegStderr(ff);
      ff.on('error', () => {
        if (!ff.pid) { release(); }   // never started, so no exit to wait for
        drop();
        if (done) { return; }
        done = true;
        clearTimeout(timer);
        answer(502, 'ffmpeg error');
      });
      // Hold the slot and the final unlink for the child's actual exit: ffmpeg may
      // create the output just after an eager unlink raced with SIGKILL.
      ff.on('close', async (code) => {
        release();
        if (done) { drop(); return; }
        done = true;
        clearTimeout(timer);
        const stderr = ffmpegStderr();
        if (code !== 0 || sourceReadFailed(stderr)) { drop(); failTranscode(res, stderr); return; }
        try {
          const buf = await readFile(out);
          capture(`${item}_${file}_${start ?? 'x'}-${end ?? 'x'}_${speed}_${fmt}${EXT[fmt]}`, buf);
          res.writeHead(200, { 'Content-Type': CT[fmt], 'Content-Length': buf.length, 'Cache-Control': 'no-store' });
          res.end(buf);
        } catch (e) {
          if (!res.headersSent) { res.writeHead(502).end('transcode read failed'); }
        }
        drop();
      });
    });
    // IncomingMessage's `close` means the REQUEST stream finished/closed, not
    // necessarily that the client abandoned the RESPONSE. Reverse proxies
    // commonly close that read side as soon as the GET has been forwarded;
    // treating it as a disconnect killed ffmpeg before it could answer and
    // surfaced publicly as a proxy-generated 502. ServerResponse `close`
    // catches the event we actually care about: the response connection went
    // away before res.end(). A queued request just drops out of the queue.
    res.on('close', () => {
      clearTimeout(timer);
      if (done || res.writableEnded) { return; }
      done = true;
      leaveQueue();
      if (ff) { ff.kill('SIGKILL'); }
    });
    return;
  }

  const ff = spawn('ffmpeg', ffArgs(src, tok, fmt, start, end, null, speed), { stdio: ['ignore', 'pipe', 'pipe'] });
  const ffmpegStderr = captureFfmpegStderr(ff);
  const parts = [];
  let done = false;
  let cancelled = false;
  ff.stdout.on('data', (c) => parts.push(c));
  res.on('close', () => {
    if (!done && !res.writableEnded) { cancelled = true; ff.kill('SIGKILL'); }
  });
  ff.on('error', () => {
    if (done) { return; }
    done = true;
    if (!cancelled && !res.headersSent) { res.writeHead(502).end('ffmpeg error'); }
  });
  ff.on('close', (code) => {
    if (done) { return; }
    done = true;
    if (cancelled) { return; }
    if (code !== 0) { failTranscode(res, ffmpegStderr()); return; }
    const buf = Buffer.concat(parts);
    capture(`${item}_${file}_${start ?? 'x'}-${end ?? 'x'}_${speed}_${fmt}${EXT[fmt]}`, buf);
    res.writeHead(200, { 'Content-Type': CT[fmt], 'Content-Length': buf.length, 'Cache-Control': 'no-store' });
    res.end(buf);
  });
}

// Garmin's image service gets only a temporary handle to one resized JPEG.
// Prepare it under the caller's ABS permissions BEFORE issuing the handle.
// Allow image-service retries, but never retain the token or original cover.
const coverTickets = new Map();
const COVER_TTL = boundedIntEnv('COVER_TICKET_TTL_MS', 60000, 1000, 60000);
const COVER_PX = 80;

function rememberCover(item, jpeg) {
  if (coverTickets.size >= 128) {
    const oldest = coverTickets.keys().next().value;
    clearTimeout(coverTickets.get(oldest).timer);
    coverTickets.delete(oldest);
  }
  const ticket = randomUUID();
  const timer = setTimeout(() => coverTickets.delete(ticket), COVER_TTL).unref();
  coverTickets.set(ticket, { jpeg, item, timer, expires: Date.now() + COVER_TTL });
  return ticket;
}

function coverTicket(req, res) {
  readJson(req, async (body) => {
    const { item, token } = body || {};
    if (typeof item !== 'string' || !validId(item)) { fail(res, 400, 'bad item'); return; }
    const error = (code, msg) => fail(res, code, msg);
    const access = await accessOrReply(token, error);
    if (!access) { return; }
    resizeCover(item, access, COVER_PX, error, (jpeg) => {
      if (res.destroyed) { return; }
      const ticket = rememberCover(item, jpeg);
      res.writeHead(200, jsonHead).end(JSON.stringify({ ticket }));
    });
  });
}

function sendCover(res, item, w, jpeg) {
  capture(`cover_${item}_${w}.jpg`, jpeg);
  res.writeHead(200, { 'Content-Type': 'image/jpeg', 'Content-Length': jpeg.length, 'Cache-Control': 'no-store' });
  res.end(jpeg);
}

async function cover(req, res, u) {
  const params = u.searchParams;
  if (params.has('ticket')) {
    if ([...params].length !== 1) { replyText(res)(400, 'bad params'); return; }
    const entry = coverTickets.get(params.get('ticket'));
    if (!entry || Date.now() >= entry.expires) { replyText(res)(404, 'cover unavailable'); return; }
    sendCover(res, entry.item, COVER_PX, entry.jpeg);
    return;
  }
  // Preserve the old endpoint for installed clients. New watches never
  // fall back to this path, even if the sidecar lacks /cover-ticket.
  const item = params.get('item'), token = params.get('token');
  let w = Number(params.get('w') || '96');
  if (!validId(item) || !token) { res.writeHead(400).end('bad params'); return; }
  if (!Number.isFinite(w) || w < 16) { w = 96; }
  w = Math.min(256, Math.floor(w));
  const access = await accessOrReply(token, replyText(res));
  if (access) { resizeCover(item, access, w, replyText(res), (jpeg) => sendCover(res, item, w, jpeg)); }
}

async function resizeCover(item, access, w, error, success) {
  try {
    const r = await absFetch(`/api/items/${encodeURIComponent(splitId(item).item)}/cover?format=jpeg`, { headers: bearer(access) });
    if (!r.ok) {
      error([401, 403, 404].includes(r.status) ? r.status : 502, 'ABS ' + r.status);
      return;
    }
    const src = Buffer.from(await r.arrayBuffer());
    // Fit inside the requested box without cropping or stretching.
    const ff = spawn('ffmpeg', ['-hide_banner', '-loglevel', 'error', '-i', 'pipe:0',
      '-vf', `scale=${w}:${w}:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=bilinear`, '-frames:v', '1', '-f', 'mjpeg', '-q:v', '6', 'pipe:1'],
      { stdio: ['pipe', 'pipe', 'inherit'] });
    const parts = [];
    let done = false;
    ff.stdout.on('data', (c) => parts.push(c));
    ff.on('error', () => { if (!done) { done = true; error(502, 'resize error'); } });
    ff.on('close', (code) => {
      if (done) { return; }
      done = true;
      if (code !== 0 || parts.length === 0) { error(502, 'resize failed'); return; }
      success(Buffer.concat(parts));
    });
    ff.stdin.on('error', () => {});   // ignore EPIPE if ffmpeg bails early
    ff.stdin.end(src);
  } catch (e) { error(502, 'ABS unreachable'); }
}

const bookOf = (it) => ({
  id: it.id,
  title: ((it.media || {}).metadata || {}).title || '?',
  author: ((it.media || {}).metadata || {}).authorName || '',
});

// ---- Podcast support -------------------------------------------------------
// The watch only understands book libraries, so podcast libraries are DISGUISED
// as book libraries and the watch app stays UNCHANGED: /libraries reports them
// as mediaType 'book', each SHOW is listed as an "author" to drill into, and
// each EPISODE as a "book" whose id is 'itemId__episodeId'. ABS ids are
// underscore-free UUIDs, so '__' splits unambiguously and the composite still
// passes IDRE. /files, /cover, /transcode and /progress split the composite id
// and hit ABS's per-episode endpoints.
const SEP = '__';
const splitId = (id) => {
  const i = String(id).indexOf(SEP);
  return i < 0 ? { item: id, episode: null } : { item: id.slice(0, i), episode: id.slice(i + SEP.length) };
};
const libTypes = {};   // libId -> 'book' | 'podcast' (cached; libraries change rarely)
async function libType(lib, sid) {
  if (libTypes[lib]) { return libTypes[lib]; }
  const d = await absJson(`/api/libraries/${encodeURIComponent(lib)}`, sid);
  const t = (((d || {}).library || d || {}).mediaType === 'podcast') ? 'podcast' : 'book';
  libTypes[lib] = t;
  return t;
}
// One episode as a watch-visible "book". Callers handle newest-first order.
const epBook = (itemId, show, ep) => ({ id: `${itemId}${SEP}${ep.id}`, title: ep.title || '?', author: show || '' });
const byNewest = (a, b) => (b.publishedAt || 0) - (a.publishedAt || 0);
// A podcast episode's progress lives in the user's mediaProgress rows, not on
// item detail like a book's - but ABS exposes a row directly, so ask for the
// one row rather than pulling the user's ENTIRE mediaProgress array (this is
// on the hot path: every episode open and every progress read during a sync).
// A 404 here simply means nothing has been recorded for the episode yet.
async function episodeProgress(itemId, episode, sid) {
  try {
    const p = await absJson(`/api/me/progress/${encodeURIComponent(itemId)}/${encodeURIComponent(episode)}`, sid);
    return (p && p.libraryItemId) ? p : null;
  } catch (e) {
    if (e.status === 404) { return null; }
    throw e;
  }
}

// `sid` is the watch's session id. Resolve it to a fresh accessToken, and if
// ABS still 401s (token died early), refresh once and retry before giving up.
async function absJson(path, sid, budget = null, maxBytes = 1048576) {
  const access = await freshAccess(sid, budget);
  if (!access) { const e = new Error('unauthorized'); e.status = 401; throw e; }
  let r = await absFetch(path, { headers: bearer(access) }, budget);
  if (r.status === 401 && sessions[sid]) {
    await r.body?.cancel();
    if (await refreshSession(sid, budget)) {
      r = await absFetch(path, { headers: bearer(sessions[sid].access) }, budget);
    }
  }
  if (!r.ok) { await r.body?.cancel(); const e = new Error('ABS ' + r.status); e.status = r.status; throw e; }
  return absResponseJson(r, budget, maxBytes);
}

// Automatic discovery has a single budget across show/progress requests AND
// token refresh/retries. An ABS show has no paginated episode-detail endpoint:
// https://api.audiobookshelf.org/#get-a-library-item
// Read its documented expanded form with an actual streaming byte ceiling,
// rather than inventing a limit parameter ABS silently ignores. Very large
// shows and long runs of finished episodes fail closed; never label a partial
// scan as the latest-N set. Ordinary browsing remains unchanged.
const PODCAST_MAX_REQUESTS = 32, PODCAST_DEADLINE_MS = 12000;
const PODCAST_MAX_SHOW_BYTES = 1048576, PODCAST_MAX_TOTAL_BYTES = 2097152;
const PODCAST_MAX_EPISODES = 2000, PODCAST_MAX_RESPONSE_BYTES = 8192;
const PODCAST_MAX_SECONDS = 1000000000, PODCAST_MAX_EPOCH_SEC = 2147483647;
// ABS publication/progress timestamps are milliseconds. Preserve the final
// valid second's millisecond fraction, then floor when serializing for the
// watch's signed 32-bit Number. Reject bad upstream numbers before slimming.
const PODCAST_MAX_EPOCH_MS = PODCAST_MAX_EPOCH_SEC * 1000 + 999;
const podcastNumber = (value, maximum) => typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= maximum;
async function absFetch(path, options, budget) {
  let timeout = ABS_TIMEOUT_MS;
  if (budget) {
    timeout = Math.min(timeout, budget.deadline - Date.now());
    if (timeout <= 0) { throw new Error('podcast discovery timed out'); }
    if (++budget.requests > PODCAST_MAX_REQUESTS) { throw new Error('podcast discovery limit reached'); }
  }
  return fetch(`${ABS}${path}`, { ...options, signal: AbortSignal.timeout(timeout),
    // Redirects could otherwise make uncounted upstream requests.
    ...(budget ? { redirect: 'error' } : {}) });
}
async function absResponseJson(response, budget, maxBytes) {
  if (!budget) { return response.json(); }
  const declared = Number(response.headers.get('content-length'));
  if (declared > maxBytes || declared > budget.bytesLeft) {
    await response.body?.cancel();
    throw new Error('podcast discovery response too large');
  }
  const chunks = [];
  let size = 0;
  for await (const chunk of response.body) {
    size += chunk.byteLength;
    budget.bytesLeft -= chunk.byteLength;
    if (size > maxBytes || budget.bytesLeft < 0) { throw new Error('podcast discovery response too large'); }
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks, size).toString('utf8')); }
  catch { throw new Error('malformed podcast discovery response'); }
}
const podcastId = (id) => typeof id === 'string' && id.length <= 128 && IDRE.test(id) && !id.includes(SEP);
function podcastText(value, fallback) {
  if (value == null || value === '') { return fallback; }
  if (typeof value !== 'string') { throw new Error('malformed podcast metadata'); }
  // UTF-8 bytes, not JS string length, bound non-Latin titles too. Strip
  // controls so JSON escaping cannot inflate a small title six-fold.
  let result = '', bytes = 0;
  for (const char of value) {
    const clean = /[\u0000-\u001f\u007f]/.test(char) ? ' ' : char;
    bytes += Buffer.byteLength(clean);
    if (bytes > 160) { break; }
    result += clean;
  }
  return result;
}
function podcastProgress(row, show, episode) {
  if (!row || row.libraryItemId !== show || row.episodeId !== episode ||
      typeof row.isFinished !== 'boolean' ||
      !podcastNumber(row.currentTime, PODCAST_MAX_SECONDS) || !podcastNumber(row.duration, PODCAST_MAX_SECONDS) ||
      !podcastNumber(row.lastUpdate, PODCAST_MAX_EPOCH_MS)) {
    throw new Error('malformed podcast progress');
  }
  return slimProgress(row);
}
async function podcastCandidates(req, res, u) {
  const show = u.searchParams.get('show'), token = u.searchParams.get('token');
  const limitText = u.searchParams.get('limit'), order = u.searchParams.get('order');
  if (!podcastId(show) || !token || !/^[1-5]$/.test(limitText || '') || !['newest', 'oldest'].includes(order)) {
    fail(res, 400, 'bad params'); return;
  }
  const budget = { requests: 0, deadline: Date.now() + PODCAST_DEADLINE_MS, bytesLeft: PODCAST_MAX_TOTAL_BYTES };
  try {
    // This authenticated item lookup enforces ABS's per-user library/item
    // access before exposing any episode data or fetching progress.
    const d = await absJson(`/api/items/${encodeURIComponent(show)}?expanded=1`, token, budget, PODCAST_MAX_SHOW_BYTES);
    if (!d || d.id !== show || !d.media) { throw new Error('malformed podcast show'); }
    if (d.mediaType !== 'podcast') { fail(res, 400, 'item is not a podcast'); return; }
    if (!Array.isArray(d.media.episodes)) { throw new Error('malformed podcast show'); }
    if (d.media.episodes.length > PODCAST_MAX_EPISODES) { throw new Error('podcast show too large'); }
    const title = podcastText(d.media.metadata?.title, 'Podcast');
    const seen = new Set();
    const available = [];
    for (const ep of d.media.episodes) {
      if (!ep || !podcastId(ep.id) || seen.has(ep.id) ||
          (ep.publishedAt != null && !podcastNumber(ep.publishedAt, PODCAST_MAX_EPOCH_MS))) {
        throw new Error('malformed podcast episode');
      }
      seen.add(ep.id);
      const audio = ep.audioFile;
      if (audio?.duration > PODCAST_MAX_SECONDS) { throw new Error('malformed podcast episode duration'); }
      if (d.isMissing || d.isInvalid || !audio || audio.exclude || audio.error ||
          !INO.test(String(audio.ino ?? '')) || !Number.isFinite(audio.duration) || audio.duration <= 0) { continue; }
      available.push(ep);
    }
    available.sort((a, b) => byNewest(a, b) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
    const episodes = [];
    for (const ep of available) {
      let progress = null;
      try {
        const row = await absJson(`/api/me/progress/${encodeURIComponent(show)}/${encodeURIComponent(ep.id)}`, token, budget, 4096);
        progress = podcastProgress(row, show, ep.id);
      } catch (e) { if (e.status !== 404) { throw e; } }
      if (progress?.isFinished) { continue; }
      episodes.push({ id: `${show}${SEP}${ep.id}`, title: podcastText(ep.title, 'Episode'), author: title,
        // The watch's Number is 32-bit, so all epoch values use seconds.
        publishedAt: Math.floor((ep.publishedAt || 0) / 1000), progress });
      if (episodes.length === Number(limitText)) { break; }
    }
    if (order === 'oldest') { episodes.reverse(); }
    const checkedAtSec = Math.floor(Date.now() / 1000);
    if (!podcastNumber(checkedAtSec, PODCAST_MAX_EPOCH_SEC)) { throw new Error('podcast clock out of range'); }
    const body = JSON.stringify({ version: 1, checkedAtSec, show: { id: show, title }, episodes });
    if (Buffer.byteLength(body) > PODCAST_MAX_RESPONSE_BYTES) { throw new Error('podcast discovery response too large'); }
    res.writeHead(200, jsonHead).end(body);
  } catch (e) {
    // Upstream 404 is a missing/inaccessible show, not an old sidecar missing
    // this route. Reserve route-level 404 for the watch's update-sidecar hint.
    fail(res, [401, 403].includes(e.status) ? e.status : 502,
      e.name === 'TimeoutError' || e.name === 'AbortError' ? 'podcast discovery timed out' : String(e.message || 'ABS'));
  }
}

async function list(req, res, u) {
  const lib = u.searchParams.get('lib'), token = u.searchParams.get('token');
  const author = u.searchParams.get('author'), series = u.searchParams.get('series'), collection = u.searchParams.get('collection');
  if (!lib || !token || !IDRE.test(lib)) { fail(res, 400, 'bad params'); return; }
  try {
    let books;
    if ((await libType(lib, token)) === 'podcast') {
      if (author && IDRE.test(author)) {
        // One show (its item id rides in the 'author' param): episodes, newest first.
        const d = await absJson(`/api/items/${encodeURIComponent(author)}?expanded=1`, token);
        const show = (((d.media || {}).metadata) || {}).title || '';
        books = (((d.media || {}).episodes) || []).slice().sort(byNewest).map((ep) => epBook(d.id, show, ep));
      } else if (series || collection) {
        books = [];   // podcasts have no series/collections
      } else {
        // "All": latest episodes across the whole library.
        const d = await absJson(`/api/libraries/${encodeURIComponent(lib)}/recent-episodes?limit=200`, token);
        books = (d.episodes || []).map((ep) => epBook(ep.libraryItemId, (((ep.podcast || {}).metadata) || {}).title || '', ep));
      }
    } else if (collection && IDRE.test(collection)) {
      books = ((await absJson(`/api/collections/${encodeURIComponent(collection)}`, token)).books || []).map(bookOf);
    } else {
      let filter = '';
      if (author && IDRE.test(author)) { filter = `&filter=authors.${b64(author)}`; }
      else if (series && IDRE.test(series)) { filter = `&filter=series.${b64(series)}`; }
      books = ((await absJson(`/api/libraries/${encodeURIComponent(lib)}/items?minified=1&limit=1000&sort=media.metadata.title${filter}`, token)).results || []).map(bookOf);
    }
    res.writeHead(200, jsonHead).end(JSON.stringify({ books }));
  } catch (e) { fail(res, e.status === 401 ? 401 : 502, String(e.message || 'ABS')); }
}

// GET /continue?lib&token -> the current user's started, unfinished books in
// this library. ABS returns minified items globally; filter before slimming so
// the watch receives only a small book list for the library it is browsing.
async function continueListening(req, res, u) {
  const lib = u.searchParams.get('lib'), token = u.searchParams.get('token');
  if (!lib || !token || !IDRE.test(lib)) { fail(res, 400, 'bad params'); return; }
  try {
    const d = await absJson('/api/me/items-in-progress?limit=1000', token);
    // For podcast items ABS attaches the in-progress episode as recentEpisode;
    // shim it into the same episode-as-book shape the rest of the routes use.
    const books = (d.libraryItems || [])
      .filter((it) => it.libraryId === lib && ((it.mediaType === 'podcast' && it.recentEpisode)
        // items-in-progress also includes ebook-only progress. Garmin can only
        // consume audio, so require a positive audio duration before offering a
        // row that would inevitably fail at /files.
        || (it.mediaType === 'book' && Number((it.media || {}).duration) > 0)))
      .map((it) => (it.mediaType === 'podcast')
        ? epBook(it.id, (((it.media || {}).metadata) || {}).title || '', it.recentEpisode)
        : bookOf(it));
    res.writeHead(200, jsonHead).end(JSON.stringify({ books }));
  } catch (e) { fail(res, e.status === 401 ? 401 : 502, String(e.message || 'ABS')); }
}

async function groups(req, res, u, path, map) {
  const lib = u.searchParams.get('lib'), token = u.searchParams.get('token');
  if (!lib || !token || !IDRE.test(lib)) { fail(res, 400, 'bad params'); return; }
  try {
    const d = await absJson(`/api/libraries/${encodeURIComponent(lib)}/${path}`, token);
    res.writeHead(200, jsonHead).end(JSON.stringify(map(d)));
  } catch (e) { fail(res, e.status === 401 ? 401 : 502, String(e.message || 'ABS')); }
}
// For a podcast library, answer with `pod` (shows-as-authors, or empty lists)
// instead of the book-library ABS call. Any libType error falls through to
// groups(), which surfaces the same ABS error properly.
async function groupsOrPod(q, s, u, path, map, pod) {
  const lib = u.searchParams.get('lib'), token = u.searchParams.get('token');
  if (lib && token && IDRE.test(lib)) {
    try {
      if ((await libType(lib, token)) === 'podcast') {
        s.writeHead(200, jsonHead).end(JSON.stringify(await pod(lib, token)));
        return;
      }
    } catch (e) { /* fall through - groups() reports the error */ }
  }
  return groups(q, s, u, path, map);
}
const authors     = (q, s, u) => groupsOrPod(q, s, u, 'authors', (d) => ({ authors: (d.authors || []).map((a) => ({ id: a.id, name: a.name, count: a.numBooks })).sort((x, y) => String(x.name).localeCompare(String(y.name))) }),
  // Each SHOW as an "author" the watch can drill into (id = the show's item id).
  async (lib, token) => {
    const d = await absJson(`/api/libraries/${encodeURIComponent(lib)}/items?minified=1&limit=1000&sort=media.metadata.title`, token);
    return { authors: (d.results || []).map((it) => ({ id: it.id, name: (((it.media || {}).metadata) || {}).title || '?', count: (it.media || {}).numEpisodes || 0, podcast: true })) };
  });
const series      = (q, s, u) => groupsOrPod(q, s, u, 'series?limit=1000', (d) => ({ series: (d.results || []).map((x) => ({ id: x.id, name: x.name, count: (x.books || []).length })) }), async () => ({ series: [] }));
const collections = (q, s, u) => groupsOrPod(q, s, u, 'collections', (d) => ({ collections: (d.results || []).map((c) => ({ id: c.id, name: c.name })) }), async () => ({ collections: [] }));

async function files(req, res, u) {
  const item = u.searchParams.get('item'), token = u.searchParams.get('token');
  const log = logProgress(res, 'files', item);
  if (!item || !token || !validId(item)) { fail(res, 400, 'bad params'); return; }
  try {
    const { item: itemId, episode } = splitId(item);
    const d = await absJson(`/api/items/${encodeURIComponent(itemId)}?expanded=1&include=progress`, token);
    const m = d.media || {};
    const meta = m.metadata || {};
    if (episode) {
      // A podcast episode is a one-file "book": title = episode, author = show.
      const ep = (m.episodes || []).find((x) => x.id === episode);
      if (!ep || !ep.audioFile) { fail(res, 404, 'episode not found'); return; }
      const p = await episodeProgress(itemId, episode, token);
      log.pos = p ? slimProgress(p) : null;
      reply(res, `files_${item}`, { title: ep.title || 'Episode', author: meta.title || '', files: [{ ino: ep.audioFile.ino, duration: ep.audioFile.duration }], progress: log.pos });
      return;
    }
    const all = m.audioFiles || [];
    const progress = d.userMediaProgress ? slimProgress(d.userMediaProgress) : null;
    log.pos = progress;
    // Ship ONLY the two fields the watch actually uses: ino + duration (it
    // derives chunk boundaries itself). The old response also carried size +
    // codec - dead weight the watch ignored, but for a heavily chapterized book
    // (hundreds of audio files) that bloat roughly doubled the JSON, and the
    // watch's makeWebRequest OOM'd its 512KB heap while parsing it - surfacing
    // on-device as "Media Error Occurred" the moment the book was selected. A
    // book with more files than the watch can hold gets NO file list at all
    // (just the count + a flag) so the watch rejects it cleanly instead of
    // being handed a huge array to parse to death.
    const MAX_FILES = 600;
    const out = (all.length > MAX_FILES)
      ? { title: meta.title || 'Book', author: meta.authorName || '', files: [], fileCount: all.length, tooManyFiles: true, progress }
      // kbps lets the watch estimate a book's size against its music storage
      // limit before downloading (issue #101).
      : { title: meta.title || 'Book', author: meta.authorName || '', files: all.map((a) => ({ ino: a.ino, duration: a.duration })), progress, kbps: TRANSCODE_AUDIO_BITRATE_KBPS };
    reply(res, `files_${item}`, out);
  } catch (e) { fail(res, e.status === 401 ? 401 : 502, String(e.message || 'ABS')); }
}

function readJson(req, cb) {
  let b = '', over = false;
  req.on('data', (c) => { b += c; if (b.length > 8192) { over = true; req.destroy(); } });
  req.on('end', () => { if (over) { return cb(null); } try { cb(JSON.parse(b || '{}')); } catch (e) { cb(null); } });
  req.on('error', () => cb(null));
}

// Slim a full ABS userMediaProgress down to what the watch needs, converting
// lastUpdate from epoch MILLISECONDS to epoch SECONDS - the watch stores time in
// a 32-bit Number, which an ms value overflows (and JSON-decodes lossily).
function slimProgress(p) {
  return {
    currentTime: p.currentTime || 0,
    duration: p.duration || 0,
    lastUpdate: Math.floor((p.lastUpdate || 0) / 1000),
    isFinished: !!p.isFinished,
  };
}

// POST /progress?token
// {itemId,currentTime,duration,lastUpdateSec,isFinished} -> PATCH ABS.
// lastUpdateSec (epoch seconds, the watch's listen time) becomes ABS's
// lastUpdate (ms). ABS honors a client-supplied lastUpdate ("for local sync"),
// so an offline listen flushed later still orders correctly against other
// devices instead of looking like it happened at flush time.
function progress(req, res, u) {
  const token = u.searchParams.get('token');
  const log = logProgress(res, 'progress-write', null);
  if (!token) { fail(res, 400, 'bad params'); return; }
  readJson(req, async (body) => {
    if (!body || typeof body.itemId !== 'string' || !IDRE.test(body.itemId) || typeof body.currentTime !== 'number') { fail(res, 400, 'bad body'); return; }
    log.item = body.itemId;
    log.pos = { currentTime: body.currentTime, lastUpdate: typeof body.lastUpdateSec === 'number' ? body.lastUpdateSec : '-', isFinished: body.isFinished === true };
    const access = await accessOrReply(token, (code, msg) => fail(res, code, msg));
    if (!access) { return; }
    const payload = { currentTime: body.currentTime };
    if (typeof body.duration === 'number' && body.duration > 0) { payload.duration = body.duration; payload.progress = Math.min(1, body.currentTime / body.duration); }
    if (typeof body.lastUpdateSec === 'number' && body.lastUpdateSec > 0) { payload.lastUpdate = Math.round(body.lastUpdateSec * 1000); }
    // Only an authoritative final-part COMPLETE may set this flag. ABS already
    // reopens a completed item when currentTime moves below its finish
    // threshold. Explicit false is deliberately ignored because ABS resets
    // currentTime to zero and discards the position in that same update.
    if (body.isFinished === true) {
      payload.isFinished = true;
      payload.progress = 1;
    }
    try {
      // Composite podcast id -> ABS's per-episode progress endpoint.
      const { item: pItem, episode: pEp } = splitId(body.itemId);
      const r = await fetch(`${ABS}/api/me/progress/${encodeURIComponent(pItem)}${pEp ? `/${encodeURIComponent(pEp)}` : ''}`,
        { method: 'PATCH', headers: { ...bearer(access), 'Content-Type': 'application/json' }, body: JSON.stringify(payload), signal: AbortSignal.timeout(ABS_TIMEOUT_MS) });
      if (r.ok) { res.writeHead(200, jsonHead).end(JSON.stringify({ ok: true })); } else { fail(res, 502, 'ABS ' + r.status); }
    } catch (e) { fail(res, 502, 'ABS unreachable'); }
  });
}

// GET /progress?item&token -> the item's saved position for cross-device resume,
// as {currentTime,duration,lastUpdate,isFinished} (seconds), or {} if ABS has
// none. ABS only attaches userMediaProgress to item detail when expanded=1 AND
// include contains 'progress'.
async function progressRead(req, res, u) {
  const item = u.searchParams.get('item'), token = u.searchParams.get('token');
  const log = logProgress(res, 'progress-read', item);
  if (!item || !token || !validId(item)) { fail(res, 400, 'bad params'); return; }
  try {
    const { item: itemId, episode } = splitId(item);
    const p = episode
      ? await episodeProgress(itemId, episode, token)
      : (await absJson(`/api/items/${encodeURIComponent(itemId)}?expanded=1&include=progress`, token)).userMediaProgress;
    log.pos = p ? slimProgress(p) : null;
    res.writeHead(200, jsonHead).end(JSON.stringify(log.pos || {}));
  } catch (e) { fail(res, e.status === 401 ? 401 : 502, String(e.message || 'ABS')); }
}

// POST /login {username,password} -> proxy to ABS /login, return a slim {user:{token}}.
// Lets the watch talk to ONLY the sidecar; ABS can stay fully internal.
function login(req, res) {
  readJson(req, async (body) => {
    if (!body || typeof body.username !== 'string' || typeof body.password !== 'string') { fail(res, 400, 'bad body'); return; }
    try {
      // x-return-tokens: true makes ABS put the refreshToken in the JSON body
      // (for browsers it's an httpOnly cookie); we need it in the body to keep
      // it here and refresh silently.
      const r = await fetch(`${ABS}/login`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'User-Agent': UA, 'x-return-tokens': 'true' },
        body: JSON.stringify({ username: body.username, password: body.password }),
        signal: AbortSignal.timeout(ABS_TIMEOUT_MS),
      });
      if (!r.ok) { fail(res, r.status === 401 ? 401 : 502, 'login ' + r.status); return; }
      const u = (((await r.json()) || {}).user || {});
      // Prefer the JWT accessToken (legacy user.token is rejected for API calls
      // on ABS >= 2.26). Store the refreshToken so we can renew it silently.
      const access = u.accessToken || u.token;
      if (!access) { fail(res, 502, 'no token'); return; }
      // The watch stores this opaque sessionId, NOT an ABS token - so its token
      // can never "expire" from the watch's point of view, and each user's real
      // tokens live here, per-session. If ABS returned no refreshToken (older
      // server), the accessToken will still expire and the old re-login
      // behaviour applies for that user only.
      const sid = randomUUID();
      sessions[sid] = { access, refresh: u.refreshToken || null, user: u.username || u.id || '' };
      saveSessions();
      // Not captured: the answer carries the sid, a live credential the watch stores.
      res.writeHead(200, jsonHead).end(JSON.stringify({ user: { token: sid } }));
    } catch (e) { fail(res, 502, 'ABS unreachable'); }
  });
}

// GET /libraries?token -> slim {libraries:[{id,name,mediaType}]} (proxied from
// ABS /api/libraries). The watch skips anything that isn't mediaType 'book',
// so podcast libraries are REPORTED AS 'book' - the podcast shim (see splitId)
// makes every other route book-shaped for them. The real type is cached here
// so list/authors/etc. know which libraries to shim.
async function libraries(req, res, u) {
  const token = u.searchParams.get('token');
  if (!token) { fail(res, 400, 'bad params'); return; }
  try {
    const d = await absJson('/api/libraries', token);
    res.writeHead(200, jsonHead).end(JSON.stringify({ libraries: (d.libraries || []).map((l) => {
      libTypes[l.id] = (l.mediaType === 'podcast') ? 'podcast' : 'book';
      return { id: l.id, name: l.name, mediaType: 'book', sourceMediaType: libTypes[l.id] };
    }) }));
  } catch (e) { fail(res, e.status === 401 ? 401 : 502, String(e.message || 'ABS')); }
}

const server = http.createServer((req, res) => {
  const u = new URL(req.url, 'http://x');
  let p = u.pathname;
  if (BASE_PATH && p.startsWith(BASE_PATH)) { p = p.slice(BASE_PATH.length) || '/'; }
  const g = req.method === 'GET';
  // CONTRACT: the watch's login preflight requires status 200, Content-Type
  // text/plain, and a body of EXACTLY "ok" (no newline) - it is how the app
  // distinguishes a WatchShelf sidecar from anything else (e.g. the ABS
  // server itself) before sending credentials anywhere. Don't change any of
  // the three without updating Login.mc.
  if (p === '/health') { res.writeHead(200, { 'Content-Type': 'text/plain' }).end('ok'); return; }
  if (p === '/login'       && req.method === 'POST') { login(req, res); return; }
  if (p === '/libraries'   && g) { libraries(req, res, u); return; }
  if (p === '/list'        && g) { list(req, res, u); return; }
  if (p === '/continue'    && g) { continueListening(req, res, u); return; }
  if (p === '/authors'     && g) { authors(req, res, u); return; }
  if (p === '/series'      && g) { series(req, res, u); return; }
  if (p === '/collections' && g) { collections(req, res, u); return; }
  if (p === '/files'       && g) { files(req, res, u); return; }
  if (p === '/podcasts/candidates' && g) { podcastCandidates(req, res, u); return; }
  if (p === '/transcode'   && g) { transcode(req, res, u); return; }
  if (p === '/cover-ticket' && req.method === 'POST') { coverTicket(req, res); return; }
  if (p === '/cover'       && g) { cover(req, res, u); return; }
  if (p === '/progress'    && g) { progressRead(req, res, u); return; }
  if (p === '/progress'    && req.method === 'POST') { progress(req, res, u); return; }
  res.writeHead(404).end();
});
// Sweep temp files stranded by a previous process death (docker restart,
// OOM-kill): the per-request cleanup handlers can't run when the whole
// process dies, ffmpeg finishes into the temp file anyway, and container
// /tmp is never auto-cleaned - they'd accumulate across restarts forever.
readdir(tmpdir()).then((names) => {
  for (const n of names) {
    if (n.startsWith('watchshelf-') && n.endsWith('.m4a')) { unlink(join(tmpdir(), n)).catch(() => {}); }
  }
}).catch(() => {});
if (CAPTURE) { mkdir(CAPTURE, { recursive: true }).catch((e) => console.error('capture dir unusable:', e.message)); }

const BIND = process.env.BIND || '127.0.0.1';
server.listen(PORT, BIND, () => {
  console.log(`WatchShelf sidecar ${BIND}:${PORT} -> ${ABS}`
    + ` (audio ${TRANSCODE_AUDIO_BITRATE_KBPS} kbps, ${TRANSCODE_AUDIO_CHANNELS} channel${TRANSCODE_AUDIO_CHANNELS === 1 ? '' : 's'},`
    + ` ${TRANSCODE_AUDIO_SAMPLE_RATE} Hz, aac_coder ${TRANSCODE_AAC_CODER})`);
  if (CAPTURE) {
    console.log(`Capture is ON: copying everything served to the watch into ${CAPTURE}. Turn it off when done`);
  }
});
