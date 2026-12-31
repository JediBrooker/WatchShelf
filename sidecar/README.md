# WatchShelf sidecar

Your Audiobookshelf library is mostly **single files of 200 MB – 1 GB** (a 25-hour
audiobook is one 1 GB file). A Garmin watch cannot download a file that big in one
request, and it can't accept an ABS "item detail" response big enough to *list* a
many-file book. So this tiny Node + ffmpeg service sits in front of ABS, and **the
watch talks to only the sidecar** — ABS itself never has to be exposed to the
internet:

- **`/login`** — proxies to ABS `/login`, returns just `{user:{token}}`.
- **`/libraries`, `/continue`, `/list`, `/authors`, `/series`, `/collections`,
  `/files`** — lean JSON (a few KB) so listings never overflow the watch.
  `/continue` returns the user's started, unfinished books; `/files` also includes
  the saved position used to skip already-listened chunks.
- **`/transcode`** — cuts a small on-demand AAC chunk at the selected speed (real
  M4A/MP4 container, so
  the watch's native player knows the exact duration and can show a position bar)
  out of any file using an HTTP Range request (it never downloads the whole
  gigabyte — a 3-min chunk is ~2 MB).
- **`POST /cover-ticket` and `GET /cover?ticket=…`** — b49 sends the item ID
  and credential in a JSON POST. After ABS authorizes the cover, the sidecar
  fits it into an 80×80 JPEG and returns a random ticket. Garmin's image
  service can fetch only that JPEG for up to 60 seconds. Keep the ticket
  private during that window. Up to 128 prepared covers live in memory, so
  both requests must reach the same sidecar instance. Restarting invalidates
  all tickets. The legacy cover route remains available for older clients.
  The watch skips new artwork on older sidecars, without a connected phone
  or when a custom proxy header is configured.
- **`/progress`** — forwards the watch's position and final `isFinished` state as a
  real `PATCH` to ABS (Monkey C has no PATCH method).

**Podcasts** work too. The watch app only understands book libraries, so the
sidecar presents a podcast library as one: each **show** appears where authors
normally would, and each **episode** as a book. Progress syncs per-episode in
both directions. Episodes must already be downloaded in ABS (or auto-download
enabled for the show) before the watch can fetch them.

It auths with the **watch's own ABS token** (obtained via `/login`, then passed
per-request), so there is no separate secret to configure. The only required setting
is `ABS_URL` — Audiobookshelf's address *as seen from this container/host* (an
internal address is fine and preferred, since the sidecar is now the only thing that
needs to be public).

## Deploy — prebuilt image

Published to GitHub Container Registry on every change to `sidecar/`, for
**linux/amd64 and linux/arm64** (so a Raspberry Pi or ARM NAS works):

```
ghcr.io/jedibrooker/watchshelf:latest
```

| Tag | Points at |
|---|---|
| `:latest`, `:main` | current `main` |
| `:X.Y.Z`, `:X.Y` | a published release |
| `:sha-abc1234` | one exact commit |

Drop it into an existing stack, or use the ready-made compose file — no source
checkout, no build:

```
docker compose -f docker-compose.ghcr.yml up -d
```

Update with `docker compose -f docker-compose.ghcr.yml pull && docker compose -f docker-compose.ghcr.yml up -d`.

> **Maintainer note:** check the package is **public** before pointing anyone at
> it — a private package fails `docker pull` for everyone else with `denied`.
> The badge on the package page says which it is; to change it, use the gear
> icon → Package settings → Danger Zone → Change visibility. Note that GitHub
> documents public → private as not reversible, so verify before publishing a
> link.

## Deploy — one command

```
bash -c "$(curl -fsSL https://raw.githubusercontent.com/JediBrooker/WatchShelf/main/sidecar/install.sh)"
```

This clones the repo, asks where Audiobookshelf runs, starts the sidecar with
Docker, and then walks you through exposing it over HTTPS with whichever reverse
proxy you already use (Cloudflare Tunnel / nginx / Apache / Caddy / Traefik) —
for nginx/Apache/Caddy it creates a **new, separate** config file and always
asks before touching anything; your existing Audiobookshelf config is never
edited. Safe to re-run.

Prefer to do it by hand, or want to understand each step first? See
[GETTING_STARTED.md](GETTING_STARTED.md) — the same steps, explained.

## Deploy — by hand (Docker, ~2 min)

1. In `docker-compose.yml`, set `ABS_URL` to ABS's address as seen from this
   container (`http://host.docker.internal:13378` if ABS runs on the host, or the
   compose service name if it's a sibling container — see the comments in the file).
2. `docker compose up -d --build`
3. Expose the sidecar over HTTPS with **whatever reverse proxy you already run** —
   see [GETTING_STARTED.md](GETTING_STARTED.md) for a plain step-by-step guide, one
   for each of Cloudflare Tunnel, nginx, Apache, Caddy, and Traefik.
4. Verify: `curl https://<whatever you exposed>/health` → `ok`.
5. Open **Browse library** on the watch. Follow the [phone or watch setup steps](GETTING_STARTED.md#step-3--log-into-the-watch) using the sidecar URL.

That's it — browse and download a book.

## Or bare Node

`ABS_URL=http://127.0.0.1:13378 node server.js` (needs Node 18+ and `ffmpeg` on
PATH), then expose it the same way (step 3 above).

## Tuning

- **Chunk length** is ~3 min, set in the watch app (`source/Chunks.mc`, `LEN`).
  Smaller → more, smaller downloads; larger → fewer, bigger.
- **Audio quality** defaults to 96 kbps mono AAC in an M4A container (the real
  container is what gives the player a duration). Set
  `TRANSCODE_AUDIO_BITRATE_KBPS` (32–320, default `96`) and
  `TRANSCODE_AUDIO_CHANNELS` (`1` mono or `2` stereo, default `1`) in the
  sidecar's `.env` file. For example, `192` and `2` gives 192 kbps stereo.
  Invalid values log a warning and fall back to their defaults. Higher bitrates
  create larger chunks and use more watch storage and download time. Recreate the
  sidecar after changing these settings with `docker compose up -d`.
- **Slow hosts** (a Raspberry Pi, for example): the watch drops a chunk request
  after about 30 s. That limit is the watch's own, and neither the sidecar nor
  the app can raise it, so each chunk has to finish encoding sooner. If the
  log shows `status=- ms=30…` with `clientGone=true`, set
  `TRANSCODE_AAC_CODER=fast` (about 2.5x faster than the default `twoloop`, at
  nearly the same size), `TRANSCODE_AUDIO_SAMPLE_RATE=22050` (fine for
  narration; default `44100`; also `16000`, `24000`, `32000` or `48000`), or
  both. Raising `TRANSCODE_TIMEOUT_MS` doesn't help here.
- **Playback speed** supports 1.0x, 1.25x, 1.5x, 1.75x, and 2.0x via ffmpeg
  `atempo`; progress remains on the original timeline.
- **Transcode limits** are set with `TRANSCODE_TIMEOUT_MS` (default 90000, queue
  wait included, kept under Cloudflare's 100 s), `FFMPEG_RW_TIMEOUT_MS` (default
  20000) and `TRANSCODE_CONCURRENCY` (default 3, extra requests queue). A chunk
  that hits the limit gets a 5xx, which the watch retries.
- **Capturing what the sidecar serves**: set `DEBUG_CAPTURE_DIR` (in Docker, use a
  path under `/data`, e.g. `/data/capture` — anything else is invisible on the host
  and vanishes with the container) and every audio chunk and
  cover served to the watch is copied there byte-for-byte for review, named after the
  request (`<item>_<file>_<start>-<end>_<speed>_<fmt>`, `cover_<item>_<width>.jpg`)
  and overwritten on re-fetch. What's copied is what the sidecar sent, so a
  transfer the watch abandons midway still leaves a complete file, never a
  partial one. The `/files` answer is copied as `files_<item>.json`
  too — note it includes the requesting user's progress. Capture excludes the
  `/login` and `/cover-ticket` replies because they grant access. Capture mirrors every sidecar
  user's transfers, not only yours, so the directory grows with every download —
  turn it off when done. Unset = off.
- **Progress in the log**: `files`, `progress-read` and `progress-write` lines show
  the position (`pos`, seconds) and its time (`lastUpdate`, epoch seconds) the
  watch was told or sent, per book. `pos=-` means Audiobookshelf has none.
- **Logs** have one `transcode status=… ms=… queuedMs=… item=… file=… range=…
  clientGone=…` line per chunk request. `status=504` means ffmpeg ran out of time,
  `503` that the request never left the queue, `502` that ffmpeg failed (a stalled
  ABS included), and `status=-` that the client left before an answer was sent.
